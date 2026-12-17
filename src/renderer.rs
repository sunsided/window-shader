//! GPU side: one uniform buffer and two pipelines from `scene.wgsl`, drawn in a toolkit
//! custom pass.
//!
//! ```mermaid
//! flowchart LR
//!     S[Settings + OrbitCamera] --> G[Globals uniform]
//!     G --> Sky[sky pass: fullscreen triangle]
//!     G --> B[building pass: 5 flat quads]
//!     Sky --> T[frame target]
//!     B --> T
//! ```

use game_toolkit::prelude::{CustomPass, wgpu};

/// The shader for both passes.
pub const SHADER: &str = include_str!("scene.wgsl");

/// Vertices of the building pass: five quads (four facades and the roof), six vertices each.
const BUILDING_VERTICES: u32 = 30;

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
    /// Half width, half depth, height of the tower (metres), and the open-plan fraction.
    pub building: [f32; 4],
    /// Cell width, storey height, seed, fraction of lit rooms.
    pub cell: [f32; 4],
    /// Reflectivity, furniture, curtains, wireframe (flags as 0 or 1).
    pub look: [f32; 4],
    /// Interior mapping on (0 or 1), fraction of interior walls with doors, window style
    /// index; w unused.
    pub mode: [f32; 4],
}

/// The pipelines, built for one target configuration.
struct Pipelines {
    /// Colour format they were built for.
    format: wgpu::TextureFormat,
    /// MSAA sample count they were built for.
    samples: u32,
    /// Sky and ground, a fullscreen triangle.
    sky: wgpu::RenderPipeline,
    /// The tower's flat quads with interior mapping.
    building: wgpu::RenderPipeline,
}

/// Draws the scene. Create once, then [`Renderer::draw`] each frame.
pub struct Renderer {
    /// Holds one [`Globals`].
    uniforms: wgpu::Buffer,
    /// Layout of [`Self::bind_group`].
    layout: wgpu::BindGroupLayout,
    /// Binds [`Self::uniforms`] at group 0, binding 0.
    bind_group: wgpu::BindGroup,
    /// Built on the first draw, when the target's format is known; rebuilt if it changes.
    pipelines: Option<Pipelines>,
}

impl Renderer {
    /// Allocate the uniform buffer and its bind group on `device`.
    #[must_use]
    pub fn new(device: &wgpu::Device) -> Self {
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
            pipelines: None,
        }
    }

    /// Upload `globals` and draw sky, ground and tower over the whole target.
    pub fn draw(&mut self, pass: &mut CustomPass<'_>, globals: &Globals) {
        pass.queue
            .write_buffer(&self.uniforms, 0, bytemuck::bytes_of(globals));
        self.ensure_pipelines(pass);
        let Some(pipelines) = &self.pipelines else {
            return;
        };

        let mut rp = pass.begin_render_pass("window-shader.scene");
        rp.set_bind_group(0, &self.bind_group, &[]);
        rp.set_pipeline(&pipelines.sky);
        rp.draw(0..3, 0..1);
        rp.set_pipeline(&pipelines.building);
        rp.draw(0..BUILDING_VERTICES, 0..1);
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
                bind_group_layouts: &[Some(&self.layout)],
                immediate_size: 0,
            });
        let build = |vs: &str, fs: &str| pipeline(pass, &layout, &module, vs, fs);

        self.pipelines = Some(Pipelines {
            format: pass.format(),
            samples,
            sky: build("vs_sky", "fs_sky"),
            building: build("vs_building", "fs_building"),
        });
    }
}

/// One render pipeline of `module` matching the pass's target: no blending, no culling (the
/// building shader discards back faces itself), depth attached but untouched.
fn pipeline(
    pass: &CustomPass<'_>,
    layout: &wgpu::PipelineLayout,
    module: &wgpu::ShaderModule,
    vs: &str,
    fs: &str,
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
            primitive: wgpu::PrimitiveState::default(),
            depth_stencil: pass.depth_stencil(),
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

    /// The Rust struct is exactly as large as the WGSL one (a 4x4 matrix and nine vec4s).
    #[test]
    fn globals_match_wgsl_size() {
        assert_eq!(std::mem::size_of::<Globals>(), 64 + 9 * 16);
    }
}
