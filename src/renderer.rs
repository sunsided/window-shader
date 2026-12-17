//! GPU side: one uniform buffer and two pipelines from `scene.wgsl`, drawn in a toolkit
//! custom pass.
//!
//! ```mermaid
//! flowchart LR
//!     S[Settings + OrbitCamera + city layout] --> G[Globals uniform]
//!     G --> Sky[sky pass: fullscreen triangle]
//!     G --> B[building pass: 5 flat quads per building, instanced]
//!     Sky --> T[frame target]
//!     B --> T
//! ```

mod brick;
mod textures;

use game_toolkit::prelude::{CustomPass, wgpu};

use crate::city::MAX_BUILDINGS;

use self::textures::Textures;

/// The shader for both passes.
pub const SHADER: &str = include_str!("scene.wgsl");

/// Vertices of the building pass: five quads (four facades and the roof), six vertices each.
const BUILDING_VERTICES: u32 = 30;

/// Vertices of the balcony pass per building: four facades of 16 x 30 cells, nine quads per
/// cell (slab box and three railings), six vertices each. Cells without a balcony collapse.
const BALCONY_VERTICES: u32 = 4 * 16 * 30 * 9 * 6;

/// The shader's `Globals` uniform, laid out to match WGSL (only 16-byte vectors, so no
/// padding surprises). See `scene.wgsl` for what each component means.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, bytemuck::Pod, bytemuck::Zeroable)]
pub struct Globals {
    /// Column-major view-projection matrix of the building pass.
    pub view_proj: [[f32; 4]; 4],
    /// Eye position; w: seconds since start.
    pub eye: [f32; 4],
    /// Camera right; w: `tan(fov_y / 2) * aspect`.
    pub cam_right: [f32; 4],
    /// Camera up; w: `tan(fov_y / 2)`.
    pub cam_up: [f32; 4],
    /// Camera forward; w: exposure.
    pub cam_fwd: [f32; 4],
    /// Direction to the sun; w: daylight in `[0, 1]`.
    pub sun: [f32; 4],
    /// Cell width, upper storey height, time of day in `[0, 1)`, fraction of occupied rooms.
    pub cell: [f32; 4],
    /// Reflectivity, furniture, curtains, wireframe (flags as 0 or 1).
    pub look: [f32; 4],
    /// Interior mode (0 flat, 1 traced, 2 atlas), fraction of interior walls with doors,
    /// number of buildings, lights follow the clock (0 or 1).
    pub mode: [f32; 4],
    /// People on (0 or 1); yzw unused.
    pub extra: [f32; 4],
    /// The buildings; the first `mode.z` are drawn.
    pub buildings: [BuildingGpu; MAX_BUILDINGS],
}

/// One building as the shader's `Building` struct sees it.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, bytemuck::Pod, bytemuck::Zeroable)]
pub struct BuildingGpu {
    /// Footprint centre x and z, half width and half depth, in metres.
    pub place: [f32; 4],
    /// Height in metres, seed, window style index, open-plan fraction.
    pub shape: [f32; 4],
    /// Ground storey height in metres, shops (0 or 1), balcony fraction; w unused.
    pub floors: [f32; 4],
}

/// The pipelines, built for one target configuration.
struct Pipelines {
    /// Colour format they were built for.
    format: wgpu::TextureFormat,
    /// MSAA sample count they were built for.
    samples: u32,
    /// Sky and ground, a fullscreen triangle.
    sky: wgpu::RenderPipeline,
    /// The buildings' flat quads with interior mapping.
    building: wgpu::RenderPipeline,
    /// Balcony slabs and railings, real geometry in front of the facades.
    balcony: wgpu::RenderPipeline,
    /// Bakes the cubemap atlas.
    bake: wgpu::RenderPipeline,
}

/// What [`Renderer::draw`] draws besides sky and ground.
#[derive(Clone, Copy, Debug)]
pub struct Scene {
    /// How many of the [`Globals::buildings`] to draw.
    pub buildings: u32,
    /// Draw the balconies.
    pub balconies: bool,
    /// Rebake the cubemap atlas first (interior mode 2 samples it).
    pub bake_atlas: bool,
}

/// Draws the scene. Create once, then [`Renderer::draw`] each frame.
pub struct Renderer {
    /// Holds one [`Globals`].
    uniforms: wgpu::Buffer,
    /// Layout of [`Self::bind_group`].
    layout: wgpu::BindGroupLayout,
    /// Binds [`Self::uniforms`] at group 0, binding 0.
    bind_group: wgpu::BindGroup,
    /// Baked rooms for the atlas interior mode and the brick material, bound at group 1.
    textures: Textures,
    /// Built on the first draw, when the target's format is known; rebuilt if it changes.
    pipelines: Option<Pipelines>,
}

impl Renderer {
    /// Allocate the uniform buffer, the textures and their bind groups on `device`, uploading
    /// through `queue`.
    #[must_use]
    pub fn new(device: &wgpu::Device, queue: &wgpu::Queue) -> Self {
        let uniforms = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("window-shader.globals"),
            size: std::mem::size_of::<Globals>() as u64,
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        let layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("window-shader.globals"),
            entries: &[wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::VERTEX_FRAGMENT,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Uniform,
                    has_dynamic_offset: false,
                    min_binding_size: None,
                },
                count: None,
            }],
        });
        let bind_group = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("window-shader.globals"),
            layout: &layout,
            entries: &[wgpu::BindGroupEntry {
                binding: 0,
                resource: uniforms.as_entire_binding(),
            }],
        });

        Self {
            uniforms,
            layout,
            bind_group,
            textures: Textures::new(device, queue),
            pipelines: None,
        }
    }

    /// Upload `globals` and draw sky, ground and `scene` over the whole target.
    pub fn draw(&mut self, pass: &mut CustomPass<'_>, globals: &Globals, scene: Scene) {
        pass.queue
            .write_buffer(&self.uniforms, 0, bytemuck::bytes_of(globals));
        self.ensure_pipelines(pass);
        let Some(pipelines) = &self.pipelines else {
            return;
        };

        if scene.bake_atlas {
            self.textures
                .bake(pass.encoder, &pipelines.bake, &self.bind_group);
        }

        let mut rp = pass.begin_render_pass("window-shader.scene");
        rp.set_bind_group(0, &self.bind_group, &[]);
        rp.set_bind_group(1, &self.textures.bind_group, &[]);
        rp.set_pipeline(&pipelines.sky);
        rp.draw(0..3, 0..1);
        rp.set_pipeline(&pipelines.building);
        rp.draw(0..BUILDING_VERTICES, 0..scene.buildings);
        if scene.balconies {
            rp.set_pipeline(&pipelines.balcony);
            rp.draw(0..BALCONY_VERTICES, 0..scene.buildings);
        }
    }

    /// Build the pipelines for the pass's target unless they already match it.
    fn ensure_pipelines(&mut self, pass: &CustomPass<'_>) {
        let samples = pass.multisample().count;
        let current = self
            .pipelines
            .as_ref()
            .is_some_and(|p| p.format == pass.format() && p.samples == samples);
        if current {
            return;
        }

        let module = pass
            .device
            .create_shader_module(wgpu::ShaderModuleDescriptor {
                label: Some("window-shader.scene"),
                source: wgpu::ShaderSource::Wgsl(SHADER.into()),
            });
        let layout = pass
            .device
            .create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
                label: Some("window-shader.scene"),
                bind_group_layouts: &[Some(&self.layout), Some(&self.textures.layout)],
                immediate_size: 0,
            });
        let bake_layout = pass
            .device
            .create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
                label: Some("window-shader.bake"),
                bind_group_layouts: &[Some(&self.layout)],
                immediate_size: 0,
            });
        let build = |vs: &str, fs: &str, cull, depth| {
            pipeline(pass, &layout, &module, [vs, fs], cull, depth)
        };

        self.pipelines = Some(Pipelines {
            format: pass.format(),
            samples,
            sky: build("vs_sky", "fs_sky", None, pass.depth_stencil()),
            building: build(
                "vs_building",
                "fs_building",
                Some(wgpu::Face::Back),
                depth_test(pass),
            ),
            balcony: build("vs_balcony", "fs_balcony", None, depth_test(pass)),
            bake: textures::bake_pipeline(pass.device, &bake_layout, &module),
        });
    }
}

/// The pass's depth attachment with testing and writing on, so nearer buildings hide
/// farther ones. `None` when the target has no depth.
fn depth_test(pass: &CustomPass<'_>) -> Option<wgpu::DepthStencilState> {
    pass.depth_stencil().map(|mut d| {
        d.depth_write_enabled = Some(true);
        d.depth_compare = Some(if pass.reversed_z() {
            wgpu::CompareFunction::Greater
        } else {
            wgpu::CompareFunction::Less
        });
        d
    })
}

/// One render pipeline of `module` matching the pass's target, with the vertex and fragment
/// entry points `[vs, fs]`: no blending, counter-clockwise front faces, culling `cull`, and
/// the given depth state. Culling in hardware rather than discarding in the shader keeps
/// early depth rejection on, so hidden facades cost nothing.
fn pipeline(
    pass: &CustomPass<'_>,
    layout: &wgpu::PipelineLayout,
    module: &wgpu::ShaderModule,
    [vs, fs]: [&str; 2],
    cull: Option<wgpu::Face>,
    depth_stencil: Option<wgpu::DepthStencilState>,
) -> wgpu::RenderPipeline {
    pass.device
        .create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: Some(fs),
            layout: Some(layout),
            vertex: wgpu::VertexState {
                module,
                entry_point: Some(vs),
                compilation_options: wgpu::PipelineCompilationOptions::default(),
                buffers: &[],
            },
            fragment: Some(wgpu::FragmentState {
                module,
                entry_point: Some(fs),
                compilation_options: wgpu::PipelineCompilationOptions::default(),
                targets: &[Some(pass.format().into())],
            }),
            primitive: wgpu::PrimitiveState {
                cull_mode: cull,
                ..wgpu::PrimitiveState::default()
            },
            depth_stencil,
            multisample: pass.multisample(),
            multiview_mask: None,
            cache: None,
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The shader parses and validates with naga, the same front end wgpu uses, without a GPU.
    #[test]
    fn shader_validates() {
        use wgpu::naga;

        let module = naga::front::wgsl::parse_str(SHADER).unwrap_or_else(|e| {
            panic!("{}", e.emit_to_string(SHADER));
        });
        naga::valid::Validator::new(
            naga::valid::ValidationFlags::all(),
            naga::valid::Capabilities::empty(),
        )
        .validate(&module)
        .unwrap_or_else(|e| panic!("{}", e.emit_to_string(SHADER)));
    }

    /// The Rust struct is exactly as large as the WGSL one, as naga lays it out.
    #[test]
    fn globals_match_wgsl_size() {
        use wgpu::naga;

        let module = naga::front::wgsl::parse_str(SHADER).expect("shader parses");
        let mut layouter = naga::proc::Layouter::default();
        layouter.update(module.to_ctx()).expect("types lay out");
        let (globals, _) = module
            .types
            .iter()
            .find(|(_, ty)| ty.name.as_deref() == Some("Globals"))
            .expect("the shader declares Globals");

        assert_eq!(
            layouter[globals].size as usize,
            std::mem::size_of::<Globals>()
        );
    }
}
