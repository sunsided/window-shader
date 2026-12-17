//! The cubemap atlas of [`Interior::Atlas`](crate::settings::Interior::Atlas): a texture of
//! prebaked rooms, six cube faces each, bound at group 1 for the building shader, and the
//! pass that bakes it with `fs_bake`.

use game_toolkit::prelude::wgpu;

/// Texel format of the atlas: 8-bit sRGB, holding linear colour divided by the shader's
/// `ATLAS_SCALE`.
pub const FORMAT: wgpu::TextureFormat = wgpu::TextureFormat::Rgba8UnormSrgb;

/// Rooms in the atlas, one per row; must match `ATLAS_ROOMS` in `scene.wgsl`.
const ROOMS: u32 = 16;

/// Side of one cube-face tile in texels; must match `ATLAS_TILE` in `scene.wgsl`.
const TILE: u32 = 128;

/// The atlas texture and its group 1 binding.
pub struct Atlas {
    /// The whole atlas, drawn into by the bake pass.
    view: wgpu::TextureView,
    /// Layout of [`Self::bind_group`]: the texture at binding 0, a sampler at binding 1.
    pub layout: wgpu::BindGroupLayout,
    /// Binds the atlas for sampling in the building shader.
    pub bind_group: wgpu::BindGroup,
}

impl Atlas {
    /// Allocate the atlas (768 x 2048 texels) and its bind group on `device`.
    #[must_use]
    pub fn new(device: &wgpu::Device) -> Self {
        let texture = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("window-shader.atlas"),
            size: wgpu::Extent3d {
                width: 6 * TILE,
                height: ROOMS * TILE,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: FORMAT,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::TEXTURE_BINDING,
            view_formats: &[],
        });
        let view = texture.create_view(&wgpu::TextureViewDescriptor::default());
        let sampler = device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some("window-shader.atlas"),
            mag_filter: wgpu::FilterMode::Linear,
            min_filter: wgpu::FilterMode::Linear,
            ..wgpu::SamplerDescriptor::default()
        });
        let layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("window-shader.atlas"),
            entries: &[
                wgpu::BindGroupLayoutEntry {
                    binding: 0,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Texture {
                        sample_type: wgpu::TextureSampleType::Float { filterable: true },
                        view_dimension: wgpu::TextureViewDimension::D2,
                        multisampled: false,
                    },
                    count: None,
                },
                wgpu::BindGroupLayoutEntry {
                    binding: 1,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                    count: None,
                },
            ],
        });
        let bind_group = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("window-shader.atlas"),
            layout: &layout,
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: wgpu::BindingResource::TextureView(&view),
                },
                wgpu::BindGroupEntry {
                    binding: 1,
                    resource: wgpu::BindingResource::Sampler(&sampler),
                },
            ],
        });

        Self {
            view,
            layout,
            bind_group,
        }
    }

    /// Record the bake: `pipeline` (built by [`bake_pipeline`]) over every texel, with the
    /// globals bound at group 0 by `globals`.
    pub fn bake(
        &self,
        encoder: &mut wgpu::CommandEncoder,
        pipeline: &wgpu::RenderPipeline,
        globals: &wgpu::BindGroup,
    ) {
        let mut rp = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("window-shader.bake"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: &self.view,
                depth_slice: None,
                resolve_target: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Clear(wgpu::Color::BLACK),
                    store: wgpu::StoreOp::Store,
                },
            })],
            depth_stencil_attachment: None,
            occlusion_query_set: None,
            timestamp_writes: None,
            multiview_mask: None,
        });
        rp.set_bind_group(0, globals, &[]);
        rp.set_pipeline(pipeline);
        rp.draw(0..3, 0..1);
    }
}

/// The bake pipeline: `vs_sky`'s fullscreen triangle and `fs_bake` into an atlas-format
/// target, no depth, no multisampling. `layout` binds the globals only.
#[must_use]
pub fn bake_pipeline(
    device: &wgpu::Device,
    layout: &wgpu::PipelineLayout,
    module: &wgpu::ShaderModule,
) -> wgpu::RenderPipeline {
    device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some("fs_bake"),
        layout: Some(layout),
        vertex: wgpu::VertexState {
            module,
            entry_point: Some("vs_sky"),
            compilation_options: wgpu::PipelineCompilationOptions::default(),
            buffers: &[],
        },
        fragment: Some(wgpu::FragmentState {
            module,
            entry_point: Some("fs_bake"),
            compilation_options: wgpu::PipelineCompilationOptions::default(),
            targets: &[Some(FORMAT.into())],
        }),
        primitive: wgpu::PrimitiveState::default(),
        depth_stencil: None,
        multisample: wgpu::MultisampleState::default(),
        multiview_mask: None,
        cache: None,
    })
}
