//! Render the same ordered surface trees whether or not a readback was requested.
use crate::{
    control::Pixels,
    scene::{Bounds, Extent, Scene},
};
use anyhow::Result;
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

pub struct Backend {
    renderer: GlesRenderer,
    texture: Option<(Extent, GlesTexture)>,
}
impl Backend {
    pub fn headless() -> Result<Self> {
        // SAFETY: no native display pointers. The context is new, owned only
        // by this renderer and used exclusively on the dispatch thread.
        let renderer = unsafe {
            let display = EGLDisplay::new(EGLSurfacelessDisplay)?;
            GlesRenderer::new(EGLContext::new(&display)?)?
        };
        Ok(Self { renderer, texture: None })
    }
    pub fn draw(&mut self, s: &mut Scene, read: bool) -> Result<Option<Pixels>> {
        let size = s.size;
        if self.texture.as_ref().map(|t| t.0) != Some(size) {
            self.texture = Some((size, self.renderer.create_buffer(Fourcc::Abgr8888, (size.w, size.h).into())?));
        }
        let mut target = self.renderer.bind(&mut self.texture.as_mut().unwrap().1)?;
        let pixels = paint(s, &mut self.renderer, &mut target, Transform::Normal, read)?;
        s.dirty = false;
        s.frame += 1;
        s.note("frame", s.frame);
        for window in &mut s.windows {
            if window.mapped {
                window.drawn = window.commit;
                send_frames_surface_tree(window.surface(), &s.output, s.start.elapsed(), None, |_, _| Some(s.output.clone()));
            }
        }
        Ok(pixels)
    }
}

fn paint(s: &Scene, r: &mut GlesRenderer, target: &mut GlesTarget<'_>, transform: Transform, read: bool) -> Result<Option<Pixels>> {
    let mut elements = Vec::new();
    for w in s.windows.iter().rev().filter(|w| w.mapped) {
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
    let rgba = r.map_texture(&mapping)?.to_vec();
    Ok(Some(Pixels { width: w as u32, height: h as u32, rgba }))
}
