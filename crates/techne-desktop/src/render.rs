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
                Kind,
                surface::{WaylandSurfaceRenderElement, render_elements_from_surface_tree},
                utils::CropRenderElement,
            },
            gles::{GlesRenderer, GlesTarget, GlesTexture},
            utils::draw_render_elements,
        },
    },
    desktop::utils::send_frames_surface_tree,
    utils::{Rectangle, Transform},
};

use smithay::backend::winit::WinitGraphicsBackend;

pub enum Backend {
    Headless { renderer: Box<GlesRenderer>, texture: Option<(Extent, GlesTexture)> },
    Nested(Box<WinitGraphicsBackend<GlesRenderer>>),
}
impl Backend {
    pub fn headless() -> Result<Self> {
        // SAFETY: no native display pointers. The context is new, owned only
        // by this renderer and used exclusively on the dispatch thread.
        let renderer = unsafe {
            let display = EGLDisplay::new(EGLSurfacelessDisplay)?;
            GlesRenderer::new(EGLContext::new(&display)?)?
        };
        Ok(Self::Headless { renderer: Box::new(renderer), texture: None })
    }
    pub fn draw(&mut self, s: &mut Scene, read: bool) -> Result<Option<Pixels>> {
        let size = s.size;
        let (renderer, mapping, flip) = match self {
            Self::Headless { renderer, texture } => {
                if texture.as_ref().map(|t| t.0) != Some(size) {
                    *texture = Some((size, renderer.create_buffer(Fourcc::Abgr8888, (size.w, size.h).into())?));
                }
                let mut target = renderer.bind(&mut texture.as_mut().unwrap().1)?;
                let mapping = paint(s, renderer, &mut target, Transform::Normal, read)?;
                (renderer.as_mut(), mapping, false)
            }
            Self::Nested(backend) => {
                let (renderer, mut target) = backend.bind().context("bind host output")?;
                let pixels = paint(s, renderer, &mut target, Transform::Flipped180, read)?;
                drop(target);
                backend.submit(None).context("submit host frame")?;
                (backend.renderer(), pixels, true)
            }
        };
        s.dirty = false;
        s.frame += 1;
        s.note("frame", s.frame);
        for window in &mut s.windows {
            if window.mapped && window.visible {
                window.drawn = window.commit;
                send_frames_surface_tree(window.surface(), &s.output, s.start.elapsed(), None, |_, _| Some(s.output.clone()));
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
) -> Result<Option<<GlesRenderer as ExportMem>::TextureMapping>> {
    let mut elements = Vec::new();
    for w in s.windows.iter().rev().filter(|w| w.mapped && w.visible) {
        let tree: Vec<WaylandSurfaceRenderElement<GlesRenderer>> =
            render_elements_from_surface_tree(r, w.surface(), w.rect.loc, 1., 1., Kind::Unspecified);
        elements.extend(tree.into_iter().filter_map(|e| CropRenderElement::from_element(e, 1., w.rect)));
    }
    let damage = [Bounds::from_size(s.size)];
    let mut frame = r.render(target, s.size, transform)?;
    frame.clear(Color32F::new(0.06, 0.07, 0.09, 1.), &damage)?;
    draw_render_elements(&mut frame, 1., &elements, &damage)?;
    let _ = frame.finish()?;
    if !read {
        return Ok(None);
    }
    let (w, h) = (s.size.w, s.size.h);
    let mapping = r.copy_framebuffer(target, Rectangle::from_size((w, h).into()), Fourcc::Abgr8888)?;
    Ok(Some(mapping))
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
