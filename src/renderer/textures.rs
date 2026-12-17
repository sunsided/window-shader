//! The building shader's textures, bound at group 1: the cubemap atlas of
//! [`Interior::Atlas`](crate::settings::Interior::Atlas) (prebaked rooms, six cube faces
//! each) with the pass that bakes it through `fs_bake`, and the brick facade material.

use game_toolkit::prelude::wgpu;

use super::brick;

/// Texel format of the atlas: 8-bit sRGB, holding linear colour divided by the shader's
/// `ATLAS_SCALE`.
pub const FORMAT: wgpu::TextureFormat = wgpu::TextureFormat::Rgba8UnormSrgb;

/// Rooms in the atlas, one per row; must match `ATLAS_ROOMS` in `scene.wgsl`.
const ROOMS: u32 = 16;

/// Side of one cube-face tile in texels; must match `ATLAS_TILE` in `scene.wgsl`.
const TILE: u32 = 128;

/// The textures and their group 1 binding.
pub struct Textures {
    /// The whole atlas, drawn into by the bake pass.
    view: wgpu::TextureView,
    /// Layout of [`Self::bind_group`]: the atlas at binding 0 with its clamping sampler at
    /// binding 1, the brick texture at binding 2 with its repeating sampler at binding 3.
    pub layout: wgpu::BindGroupLayout,
    /// Binds the textures for sampling in the building and balcony shaders.
    pub bind_group: wgpu::BindGroup,
}

impl Textures {
    /// Allocate the atlas (768 x 2048 texels), upload the brick texture through `queue`, and
    /// bind both on `device`.
    #[must_use]
    pub fn new(device: &wgpu::Device, queue: &wgpu::Queue) -> Self {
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
        let bricks = brick_texture(device, queue);
        let repeat = device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some("window-shader.brick"),
            address_mode_u: wgpu::AddressMode::Repeat,
            address_mode_v: wgpu::AddressMode::Repeat,
            mag_filter: wgpu::FilterMode::Linear,
            min_filter: wgpu::FilterMode::Linear,
            mipmap_filter: wgpu::MipmapFilterMode::Linear,
            anisotropy_clamp: 8,
            ..wgpu::SamplerDescriptor::default()
        });
        let texture_entry = |binding| wgpu::BindGroupLayoutEntry {
            binding,
            visibility: wgpu::ShaderStages::FRAGMENT,
            ty: wgpu::BindingType::Texture {
                sample_type: wgpu::TextureSampleType::Float { filterable: true },
                view_dimension: wgpu::TextureViewDimension::D2,
                multisampled: false,
            },
            count: None,
        };
        let sampler_entry = |binding| wgpu::BindGroupLayoutEntry {
            binding,
            visibility: wgpu::ShaderStages::FRAGMENT,
            ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
            count: None,
        };
        let layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("window-shader.textures"),
            entries: &[
                texture_entry(0),
                sampler_entry(1),
                texture_entry(2),
                sampler_entry(3),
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
                wgpu::BindGroupEntry {
                    binding: 2,
                    resource: wgpu::BindingResource::TextureView(&bricks),
                },
                wgpu::BindGroupEntry {
                    binding: 3,
                    resource: wgpu::BindingResource::Sampler(&repeat),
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

/// Create the brick texture with its full mip chain and upload it through `queue`.
fn brick_texture(device: &wgpu::Device, queue: &wgpu::Queue) -> wgpu::TextureView {
    let levels = brick::SIZE.ilog2() + 1;
    let texture = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("window-shader.brick"),
        size: wgpu::Extent3d {
            width: brick::SIZE,
            height: brick::SIZE,
            depth_or_array_layers: 1,
        },
        mip_level_count: levels,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba8UnormSrgb,
        usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
        view_formats: &[],
    });

    let mut level = brick::texels();
    let mut size = brick::SIZE;
    for mip in 0..levels {
        queue.write_texture(
            wgpu::TexelCopyTextureInfo {
                texture: &texture,
                mip_level: mip,
                origin: wgpu::Origin3d::ZERO,
                aspect: wgpu::TextureAspect::All,
            },
            bytemuck::cast_slice(&level),
            wgpu::TexelCopyBufferLayout {
                offset: 0,
                bytes_per_row: Some(size * 4),
                rows_per_image: Some(size),
            },
            wgpu::Extent3d {
                width: size,
                height: size,
                depth_or_array_layers: 1,
            },
        );
        if size > 1 {
            level = brick::downsample(&level, size);
            size /= 2;
        }
    }

    texture.create_view(&wgpu::TextureViewDescriptor::default())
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
