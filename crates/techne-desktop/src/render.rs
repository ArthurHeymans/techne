//! Render the same ordered surface trees whether or not a readback was requested.
use crate::{
    control::Pixels,
    scene::{Bounds, Extent, Scene},
};
use anyhow::{Context, Result};
use smithay::{
    backend::{
        allocator::Fourcc,
        egl::{EGLContext, EGLDisplay, native::EGLSurfacelessDisplay},
        renderer::{
            Bind, Color32F, ExportMem, Frame, Offscreen, Renderer,
            element::{
                AsRenderElements,
                surface::WaylandSurfaceRenderElement,
                utils::{CropRenderElement, RescaleRenderElement},
            },
            gles::{GlesRenderer, GlesTarget, GlesTexture},
            utils::draw_render_elements,
        },
    },
    utils::{Rectangle, Transform},
};

use smithay::backend::winit::WinitGraphicsBackend;

pub enum Backend {
    #[cfg(feature = "kms")]
    Console(Box<crate::kms::Console>),
    Headless {
        renderer: Box<GlesRenderer>,
        texture: Option<(Extent, GlesTexture)>,
    },
    Nested {
        host: Box<WinitGraphicsBackend<GlesRenderer>>,
        preview: Option<GlesTexture>,
    },
}
impl Backend {
    pub fn ready(&self, s: &Scene) -> bool {
        match self {
            #[cfg(feature = "kms")]
            Self::Console(console) => console.ready(),
            Self::Headless { .. } => true,
            Self::Nested { host, .. } => {
                let size = host.window_size();
                size == s.size || (s.outputs.len() > 1 && crate::scene::size(size.w, size.h).is_ok())
            }
        }
    }
    pub fn headless() -> Result<Self> {
        // SAFETY: no native display pointers. The context is new, owned only
        // by this renderer and used exclusively on the dispatch thread.
        let renderer = unsafe {
            let display = EGLDisplay::new(EGLSurfacelessDisplay)?;
            GlesRenderer::new(EGLContext::new(&display)?)?
        };
        Ok(Self::Headless { renderer: Box::new(renderer), texture: None })
    }
    /// A window observation never copies a rectangle from the output. Draw
    /// just the target surface tree, including its own subsurfaces.
    pub fn isolate(&mut self, s: &Scene, id: u64) -> Result<Pixels> {
        let w = s.windows.iter().find(|w| w.id == id && w.visible()).context("window not visible")?;
        let size = w.rect.size;
        let renderer = match self {
            #[cfg(feature = "kms")]
            Self::Console(_) => anyhow::bail!("private captures require a private display"),
            Self::Headless { renderer, .. } => renderer.as_mut(),
            Self::Nested { host, .. } => host.renderer(),
        };
        let mut texture: GlesTexture = renderer.create_buffer(Fourcc::Abgr8888, (size.w, size.h).into())?;
        let mut target = renderer.bind(&mut texture)?;
        let mapping = paint(s, renderer, &mut target, Transform::Normal, true, Some(id))?.context("no readback")?;
        readback(renderer, mapping, size, false)
    }
    pub fn draw(&mut self, s: &mut Scene, read: bool) -> Result<Option<Pixels>> {
        s.update_surfaces();
        let size = s.size;
        let (renderer, mapping, flip) = match self {
            #[cfg(feature = "kms")]
            Self::Console(console) => {
                console.draw(s)?;
                (&mut console.renderer, None, false)
            }
            Self::Headless { renderer, texture } => {
                if texture.as_ref().map(|t| t.0) != Some(size) {
                    *texture = Some((size, renderer.create_buffer(Fourcc::Abgr8888, (size.w, size.h).into())?));
                }
                let mut target = renderer.bind(&mut texture.as_mut().unwrap().1)?;
                let mapping = paint(s, renderer, &mut target, Transform::Normal, read, None)?;
                (renderer.as_mut(), mapping, false)
            }
            Self::Nested { host, preview } => {
                let actual = host.window_size();
                let (pixels, flip) = if size == actual {
                    let (renderer, mut target) = host.bind().context("bind host output")?;
                    (paint(s, renderer, &mut target, Transform::Flipped180, read, None)?, true)
                } else {
                    // A fixed layout can be larger than the host window.
                    // Keep the clients and captures at native resolution.
                    let renderer = host.renderer();
                    if preview.is_none() {
                        *preview = Some(renderer.create_buffer(Fourcc::Abgr8888, (size.w, size.h).into())?);
                    }
                    let texture = preview.as_mut().unwrap();
                    let mut target = renderer.bind(texture)?;
                    let pixels = paint(s, renderer, &mut target, Transform::Normal, read, None)?;
                    drop(target);
                    let (renderer, mut target) = host.bind().context("bind host preview")?;
                    let mut frame = renderer.render(&mut target, actual, Transform::Flipped180)?;
                    let view = s.preview(actual);
                    frame.clear(Color32F::BLACK, &[Bounds::from_size(actual)])?;
                    frame.render_texture_at(
                        texture,
                        view.rect.loc,
                        1,
                        view.scale,
                        Transform::Normal,
                        &[Bounds::from_size(view.rect.size)],
                        &[],
                        1.,
                    )?;
                    let _ = frame.finish()?;
                    (pixels, false)
                };
                host.submit(None).context("submit host frame")?;
                (host.renderer(), pixels, flip)
            }
        };
        s.dirty = false;
        s.frame += 1;
        s.note("frame", s.frame);
        for window in &mut s.windows {
            if window.visible() {
                window.drawn = window.commit;
                let (output, _) = s.outputs.iter().find(|(_, bounds)| bounds.overlaps(window.rect)).unwrap_or(&s.outputs[s.active]);
                window.tree.send_frame(output, s.start.elapsed(), None, |_, _| Some(output.clone()));
            }
        }
        mapping.map(|mapping| readback(renderer, mapping, size, flip)).transpose()
    }
}

fn paint(
    s: &Scene,
    r: &mut GlesRenderer,
    target: &mut GlesTarget<'_>,
    transform: Transform,
    read: bool,
    only: Option<u64>,
) -> Result<Option<<GlesRenderer as ExportMem>::TextureMapping>> {
    let size = s.windows.iter().find(|w| Some(w.id) == only).map_or(s.size, |w| w.rect.size);
    let _ = compose(s, r, target, transform, Bounds::from_size(size), only, false)?;
    if !read {
        return Ok(None);
    }
    let mapping = r.copy_framebuffer(target, Rectangle::from_size((size.w, size.h).into()), Fourcc::Abgr8888)?;
    Ok(Some(mapping))
}

pub fn compose(
    s: &Scene,
    r: &mut GlesRenderer,
    target: &mut GlesTarget<'_>,
    transform: Transform,
    output: Bounds,
    only: Option<u64>,
    pointer: bool,
) -> Result<smithay::backend::renderer::sync::SyncPoint> {
    let mut elements = Vec::new();
    let size = output.size;
    for w in s.windows.iter().rev().filter(|w| w.visible() && only.is_none_or(|id| id == w.id)) {
        for view in w.views() {
            let rect = if only.is_some() {
                Bounds::from_size(size)
            } else {
                if !view.rect.overlaps(output) {
                    continue;
                }
                Bounds::new(view.rect.loc - output.loc, view.rect.size)
            };
            let tree: Vec<WaylandSurfaceRenderElement<GlesRenderer>> = w.tree.render_elements(r, w.origin(rect).into(), 1.0.into(), 1.0);
            elements.extend(tree.into_iter().filter_map(|e| {
                let scaled = RescaleRenderElement::from_element(e, rect.loc, view.scale);
                CropRenderElement::from_element(scaled, 1., rect)
            }));
            // A targeted readback returns the unscaled client once.
            if only.is_some() {
                break;
            }
        }
    }
    let damage = [Bounds::from_size(size)];
    let mut frame = r.render(target, size, transform)?;
    frame.clear(Color32F::new(0.06, 0.07, 0.09, 1.), &damage)?;
    draw_render_elements(&mut frame, 1., &elements, &damage)?;
    if pointer {
        let x = s.pointer_location.x as i32 - output.loc.x;
        let y = s.pointer_location.y as i32 - output.loc.y;
        for (inset, color) in [(0, Color32F::BLACK), (1, Color32F::new(1., 1., 1., 1.))] {
            for row in inset..20 - inset {
                let width = if row < 14 { row + 1 } else { 6 - (row - 14) };
                let left = if row < 14 { 0 } else { row - 14 };
                if width > 2 * inset {
                    let line = Bounds::new((x + left + inset, y + row).into(), (width - 2 * inset, 1).into());
                    if let Some(clip) = line.intersection(damage[0]) {
                        frame.clear(color, &[clip])?;
                    }
                }
            }
        }
    }
    Ok(frame.finish()?)
}

// Mapping makes a surfaceless EGL context current. Submit the host frame first.
fn readback(r: &mut GlesRenderer, mapping: <GlesRenderer as ExportMem>::TextureMapping, size: Extent, flip: bool) -> Result<Pixels> {
    let (w, h) = (size.w, size.h);
    let bytes = r.map_texture(&mapping)?;
    // The EGL window framebuffer, unlike our offscreen texture, has its
    // origin at the bottom of the displayed image.
    let rgba = if flip { bytes.chunks_exact(4 * w as usize).rev().flatten().copied().collect() } else { bytes.to_vec() };
    Ok(Pixels { width: w as u32, height: h as u32, rgba })
}
