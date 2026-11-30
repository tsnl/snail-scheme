//! The `Gpu` capability's host on Node, over wgpu, a Node addon the
//! builder compiles for its machine and ships in a program's package
//! (src/snail/shell/project/build.sld, "Node packages"). It answers the
//! same imports
//! host/browser/gpu.mjs answers, (snail runtime gpu)'s, with the same
//! meaning: each object is an I32 id this host gives it when it makes it,
//! a descriptor arrives as the staged words and texts (snail shell gpu)'s
//! "Descriptors as fields" writes, and a render pass arrives as calls, an
//! attachment at a time. host/native/gpu.mjs turns the program's staged
//! Bytes into views of its memory and polls this host's waits in the
//! program's tasks ("Waiting" below); everything else is here.
//!
//! wgpu is the WebGPU implementation Firefox and Deno use, in Rust: wgpu
//! for the API, Naga for WGSL, and a backend per native API (Vulkan,
//! Metal, D3D12). It runs in the program's process and is called
//! directly. It offers f16 in shaders on a Vulkan device without 16-bit
//! stage inputs and outputs, as NVIDIA's are, where Chromium's Dawn
//! offers none, and cooperative matrices (doc/book/graphics/plan.md,
//! "WebGPU on Node").

use std::collections::HashMap;
use std::num::NonZeroU64;
use std::sync::Arc;
use std::sync::atomic::{AtomicU8, Ordering};

use napi::bindgen_prelude::{AsyncTask, Buffer, Env, Error, Result, Task, Uint8Array};
use napi_derive::napi;

// ---- Objects ----

/// An object the program keeps until it destroys it.
enum Resource {
    Buffer(wgpu::Buffer),
    Texture(wgpu::Texture),
    View(wgpu::TextureView),
    Sampler(wgpu::Sampler),
    Module(wgpu::ShaderModule),
    RenderPipeline(wgpu::RenderPipeline),
    ComputePipeline(wgpu::ComputePipeline),
    BindGroup(wgpu::BindGroup),
    QuerySet(wgpu::QuerySet),
    PipelineLayout(wgpu::PipelineLayout),
}

/// An object used up once: an encoder at `finish`, a pass at its end, and
/// a command buffer when queued. Kept apart from resources so that a pass
/// is written while the resources it names are read.
enum Work {
    Encoder(wgpu::CommandEncoder),
    RenderPass(wgpu::RenderPass<'static>),
    ComputePass(wgpu::ComputePass<'static>),
    Commands(wgpu::CommandBuffer),
}

fn missing(id: i32, kind: &str) -> Error {
    Error::from_reason(format!("gpu object {id} is no {kind}"))
}

/// Each accessor answers the resource of its kind with that id.
macro_rules! accessor {
    ($name:ident, $case:ident, $type:ty) => {
        fn $name(&self, id: i32) -> Result<&$type> {
            match self.resources.get(&id) {
                Some(Resource::$case(value)) => Ok(value),
                _ => Err(missing(id, stringify!($name))),
            }
        }
    };
}

/// Each taker answers the work of its kind with that id, and forgets it.
macro_rules! taker {
    ($name:ident, $case:ident, $type:ty) => {
        fn $name(&mut self, id: i32) -> Result<$type> {
            match self.work.remove(&id) {
                Some(Work::$case(value)) => Ok(value),
                _ => Err(missing(id, stringify!($name))),
            }
        }
    };
}

// ---- The device ----

/// The features the graphics libraries need, and those they use when the
/// adapter has them, by WebGPU's names, as host/browser/gpu.mjs asks for
/// them. The last two are wgpu's own: a program sees them in
/// `device-features` and may write WGSL that enables them.
const REQUIRED: [(&str, wgpu::Features); 2] = [
    ("float32-filterable", wgpu::Features::FLOAT32_FILTERABLE),
    (
        "rg11b10ufloat-renderable",
        wgpu::Features::RG11B10UFLOAT_RENDERABLE,
    ),
];
const OPTIONAL: [(&str, wgpu::Features); 7] = [
    (
        "indirect-first-instance",
        wgpu::Features::INDIRECT_FIRST_INSTANCE,
    ),
    (
        "texture-compression-bc",
        wgpu::Features::TEXTURE_COMPRESSION_BC,
    ),
    ("shader-f16", wgpu::Features::SHADER_F16),
    ("timestamp-query", wgpu::Features::TIMESTAMP_QUERY),
    ("subgroups", wgpu::Features::SUBGROUP),
    (
        "wgpu-cooperative-matrix",
        wgpu::Features::EXPERIMENTAL_COOPERATIVE_MATRIX,
    ),
    ("wgpu-int16", wgpu::Features::SHADER_I16),
];

/// The device, its queue, the names of the optional features it has, and
/// whether its shaders run unchecked.
pub struct Opened {
    device: wgpu::Device,
    queue: wgpu::Queue,
    optional: Vec<&'static str>,
    adapter: wgpu::AdapterInfo,
    unchecked: bool,
}

/// The machine's adapter, preferring a discrete GPU, and a device with the
/// baseline features, the optional ones it has, and the limits
/// host/browser/gpu.mjs asks for: buffers and storage bindings up to
/// 2 GiB less a word, 16384-texel textures, 64 bytes of color attachments per sample
/// and 32 KiB of workgroup memory, or as much as the adapter has.
///
/// Timestamps resolve to nanoseconds, as WebGPU's do; wgpu otherwise
/// resolves the device's own ticks. An unchecked device, a release
/// build's, also leaves indirect calls' arguments unchecked.
fn open_device(unchecked: bool) -> std::result::Result<Opened, String> {
    let mut instance = wgpu::InstanceDescriptor::new_without_display_handle_from_env();
    instance.flags |= wgpu::InstanceFlags::AUTOMATIC_TIMESTAMP_NORMALIZATION;
    if unchecked {
        instance
            .flags
            .remove(wgpu::InstanceFlags::VALIDATION_INDIRECT_CALL);
    }
    let instance = wgpu::Instance::new(instance);
    let options = wgpu::RequestAdapterOptions {
        power_preference: wgpu::PowerPreference::HighPerformance,
        ..Default::default()
    };
    let adapter = pollster::block_on(instance.request_adapter(&options))
        .map_err(|error| error.to_string())?;
    let has = adapter.features();
    let lacking: Vec<&str> = REQUIRED
        .iter()
        .filter(|(_, f)| !has.contains(*f))
        .map(|(n, _)| *n)
        .collect();
    if !lacking.is_empty() {
        return Err(format!("this wgpu adapter lacks {}", lacking.join(", ")));
    }
    let optional: Vec<_> = OPTIONAL
        .iter()
        .filter(|(_, f)| has.contains(*f))
        .copied()
        .collect();
    let features = optional
        .iter()
        .fold(REQUIRED[0].1 | REQUIRED[1].1, |all, (_, f)| all | *f);
    let descriptor = wgpu::DeviceDescriptor {
        label: Some("snail"),
        required_features: features,
        required_limits: limits(&adapter.limits()),
        // Cooperative matrices are experimental in wgpu: asking for them
        // is this promise that a shader's misuse is the program's.
        experimental_features: unsafe { wgpu::ExperimentalFeatures::enabled() },
        ..Default::default()
    };
    let (device, queue) = pollster::block_on(adapter.request_device(&descriptor))
        .map_err(|error| error.to_string())?;
    report_errors(&device);
    let names = optional.iter().map(|(n, _)| *n).collect();
    Ok(Opened {
        device,
        queue,
        optional: names,
        adapter: adapter.get_info(),
        unchecked,
    })
}

/// The largest buffer or binding the program's 32-bit sizes hold, 2 GiB
/// less a word, as host/browser/gpu.mjs asks a page's device for.
const LARGEST: u64 = (1 << 31) - 4;

fn limits(adapter: &wgpu::Limits) -> wgpu::Limits {
    wgpu::Limits {
        max_buffer_size: adapter.max_buffer_size.min(LARGEST),
        max_storage_buffer_binding_size: adapter.max_storage_buffer_binding_size.min(LARGEST),
        max_texture_dimension_2d: adapter.max_texture_dimension_2d.min(16384),
        max_color_attachment_bytes_per_sample: adapter
            .max_color_attachment_bytes_per_sample
            .min(64),
        max_compute_workgroup_storage_size: adapter.max_compute_workgroup_storage_size.min(32768),
        ..wgpu::Limits::default()
    }
}

/// wgpu panics at an error nothing captures; a page logs it, and so does
/// this host, as `WebGPU:` lines that tests/gpu.mjs looks for.
fn report_errors(device: &wgpu::Device) {
    device.on_uncaptured_error(Arc::new(|error| eprintln!("WebGPU: {error}")));
    device.set_device_lost_callback(|reason, message| {
        eprintln!("WebGPU: device lost: {reason:?} {message}")
    });
}

/// Opening the device waits for the driver, so it runs on Node's thread
/// pool, and the program's other tasks go on.
pub struct Open {
    unchecked: bool,
}

impl Task for Open {
    type Output = Opened;
    type JsValue = Host;

    fn compute(&mut self) -> Result<Opened> {
        open_device(self.unchecked).map_err(Error::from_reason)
    }

    fn resolve(&mut self, _env: Env, opened: Opened) -> Result<Host> {
        Ok(Host::new(opened))
    }
}

/// The device, checked as WebGPU checks a page's, or, for a release
/// build, `unchecked`: its shaders then index memory without bounds
/// checks, loop without a bound wgpu adds, and find workgroup memory as
/// the device leaves it, not zeroed, and an indirect call's arguments go
/// to the device unchecked. A program whose shader reads past its memory,
/// or reads workgroup memory before writing it, then reads what is there.
/// wgpu checks every call the program makes either way.
#[napi]
pub fn open(unchecked: bool) -> AsyncTask<Open> {
    AsyncTask::new(Open { unchecked })
}

// ---- The host ----

/// The pending render pass: its attachments, as calls bring them, and the
/// timestamp writes of the next pass, render or compute.
#[derive(Default)]
struct Pending {
    colors: Vec<
        Option<(
            wgpu::TextureView,
            wgpu::Operations<wgpu::Color>,
            Option<wgpu::TextureView>,
        )>,
    >,
    depth: Option<(wgpu::TextureView, Option<wgpu::Operations<f32>>)>,
    depth_label: Option<String>,
    timestamps: Option<Writes>,
}

#[napi]
pub struct Host {
    device: wgpu::Device,
    queue: wgpu::Queue,
    optional: Vec<&'static str>,
    adapter: wgpu::AdapterInfo,
    unchecked: bool,
    resources: HashMap<i32, Resource>,
    /// Each texture's, view's and pipeline's label, which names a pass in
    /// the timeline.
    labels: HashMap<i32, String>,
    timeline: Option<Timeline>,
    work: HashMap<i32, Work>,
    next: i32,
    pending: Pending,
    queued: Vec<wgpu::CommandBuffer>,
    retired: Vec<i32>,
    waits: HashMap<i32, Waiting>,
}

impl Host {
    fn new(opened: Opened) -> Host {
        let Opened {
            device,
            queue,
            optional,
            adapter,
            unchecked,
        } = opened;
        Host {
            device,
            queue,
            optional,
            adapter,
            unchecked,
            resources: HashMap::new(),
            labels: HashMap::new(),
            timeline: None,
            work: HashMap::new(),
            next: 1,
            pending: Pending::default(),
            queued: Vec::new(),
            retired: Vec::new(),
            waits: HashMap::new(),
        }
    }

    fn keep(&mut self, resource: Resource) -> i32 {
        self.resources.insert(self.next, resource);
        self.next += 1;
        self.next - 1
    }

    fn keep_wait(&mut self, wait: Waiting) -> i32 {
        self.waits.insert(self.next, wait);
        self.next += 1;
        self.next - 1
    }

    fn keep_work(&mut self, work: Work) -> i32 {
        self.work.insert(self.next, work);
        self.next += 1;
        self.next - 1
    }

    accessor!(buffer, Buffer, wgpu::Buffer);
    accessor!(texture, Texture, wgpu::Texture);
    accessor!(view, View, wgpu::TextureView);
    accessor!(module, Module, wgpu::ShaderModule);
    accessor!(render_pipeline, RenderPipeline, wgpu::RenderPipeline);
    accessor!(compute_pipeline, ComputePipeline, wgpu::ComputePipeline);
    accessor!(bind_group, BindGroup, wgpu::BindGroup);
    accessor!(query_set, QuerySet, wgpu::QuerySet);
    accessor!(pipeline_layout, PipelineLayout, wgpu::PipelineLayout);
    taker!(take_encoder, Encoder, wgpu::CommandEncoder);
    taker!(take_commands, Commands, wgpu::CommandBuffer);

    fn open_encoder(&mut self, id: i32) -> Result<&mut wgpu::CommandEncoder> {
        match self.work.get_mut(&id) {
            Some(Work::Encoder(value)) => Ok(value),
            _ => Err(missing(id, "encoder")),
        }
    }

    fn render_pass(&mut self, id: i32) -> Result<&mut wgpu::RenderPass<'static>> {
        match self.work.get_mut(&id) {
            Some(Work::RenderPass(value)) => Ok(value),
            _ => Err(missing(id, "render pass")),
        }
    }

    fn compute_pass(&mut self, id: i32) -> Result<&mut wgpu::ComputePass<'static>> {
        match self.work.get_mut(&id) {
            Some(Work::ComputePass(value)) => Ok(value),
            _ => Err(missing(id, "compute pass")),
        }
    }

    fn copy_at(
        &self,
        texture: i32,
        mip: u32,
        x: u32,
        y: u32,
        layer: u32,
    ) -> Result<wgpu::TexelCopyTextureInfo<'_>> {
        Ok(wgpu::TexelCopyTextureInfo {
            texture: self.texture(texture)?,
            mip_level: mip,
            origin: wgpu::Origin3d { x, y, z: layer },
            aspect: wgpu::TextureAspect::All,
        })
    }
}

// ---- Descriptors ----

/// A reader over a descriptor's staged fields: words little-endian, and
/// texts as a byte length, UTF-8 and padding to a word.
struct Fields<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl<'a> Fields<'a> {
    fn word(&mut self) -> i32 {
        let word = i32::from_le_bytes(self.bytes[self.at..self.at + 4].try_into().unwrap());
        self.at += 4;
        word
    }

    fn unsigned(&mut self) -> u32 {
        self.word() as u32
    }

    fn text(&mut self) -> Result<&'a str> {
        let length = self.unsigned() as usize;
        let text = std::str::from_utf8(&self.bytes[self.at..self.at + length])
            .map_err(|error| Error::from_reason(error.to_string()))?;
        self.at += (length + 3) & !3;
        Ok(text)
    }

    fn flag(&mut self) -> bool {
        self.word() != 0
    }

    fn list<T>(&mut self, mut read: impl FnMut(&mut Self) -> Result<T>) -> Result<Vec<T>> {
        (0..self.word()).map(|_| read(self)).collect()
    }
}

/// Each kind's descriptor, in the order of the kinds `made` in
/// (snail shell gpu) numbers: its label, then its fields as the matching
/// `...-fields` writes them.
impl Host {
    fn made(&self, kind: i32, f: &mut Fields) -> Result<Resource> {
        let device = &self.device;
        Ok(match kind {
            0 => Resource::Buffer(device.create_buffer(&wgpu::BufferDescriptor {
                label: Some(f.text()?),
                size: f.unsigned() as u64,
                usage: wgpu::BufferUsages::from_bits_truncate(f.unsigned()),
                mapped_at_creation: false,
            })),
            1 => Resource::Texture(self.made_texture(f, 1)?),
            2 => Resource::Sampler(self.made_sampler(f)?),
            3 => Resource::Module(self.made_module(f.text()?, f.text()?)),
            4 => Resource::RenderPipeline(self.made_render_pipeline(f, None, 1)?),
            5 => Resource::BindGroup(self.made_bind_group(f)?),
            6 => Resource::ComputePipeline(self.made_compute_pipeline(f)?),
            7 => Resource::QuerySet(device.create_query_set(&wgpu::QuerySetDescriptor {
                label: Some(f.text()?),
                ty: wgpu::QueryType::Timestamp,
                count: f.unsigned(),
            })),
            // A multisampled texture's sample count, and an explicitly laid
            // out pipeline's layout and sample count, come before the label.
            8 => {
                let samples = f.unsigned();
                Resource::Texture(self.made_texture(f, samples)?)
            }
            9 => Resource::PipelineLayout(self.made_pipeline_layout(f)?),
            10 => {
                let layout = self.pipeline_layout(f.word())?;
                let samples = f.unsigned();
                Resource::RenderPipeline(self.made_render_pipeline(f, Some(layout), samples)?)
            }
            _ => return Err(Error::from_reason(format!("no gpu object kind {kind}"))),
        })
    }

    /// Width, height, layers, levels, format, usage.
    /// A module of WGSL, its shaders checked unless the device is not.
    fn made_module(&self, label: &str, code: &str) -> wgpu::ShaderModule {
        let descriptor = wgpu::ShaderModuleDescriptor {
            label: Some(label),
            source: wgpu::ShaderSource::Wgsl(for_naga(code).into()),
        };
        if !self.unchecked {
            return self.device.create_shader_module(descriptor);
        }
        // An unchecked device's promise, made by a release build: its
        // shaders stay within their memory and their loops end.
        unsafe {
            self.device
                .create_shader_module_trusted(descriptor, wgpu::ShaderRuntimeChecks::unchecked())
        }
    }

    fn compilation(&self) -> wgpu::PipelineCompilationOptions<'static> {
        wgpu::PipelineCompilationOptions {
            zero_initialize_workgroup_memory: !self.unchecked,
            ..Default::default()
        }
    }

    fn made_texture(&self, f: &mut Fields, samples: u32) -> Result<wgpu::Texture> {
        let label = f.text()?;
        let size = wgpu::Extent3d {
            width: f.unsigned(),
            height: f.unsigned(),
            depth_or_array_layers: f.unsigned(),
        };
        let mip_level_count = f.unsigned();
        let format = texture_format(f.text()?)?;
        Ok(self.device.create_texture(&wgpu::TextureDescriptor {
            label: Some(label),
            size,
            mip_level_count,
            sample_count: samples,
            dimension: wgpu::TextureDimension::D2,
            format,
            usage: wgpu::TextureUsages::from_bits_truncate(f.unsigned()),
            view_formats: &[],
        }))
    }

    fn made_sampler(&self, f: &mut Fields) -> Result<wgpu::Sampler> {
        let label = f.text()?;
        let (mag, min, mip) = (
            filter(f.text()?)?,
            filter(f.text()?)?,
            mipmap_filter(f.text()?)?,
        );
        let address = address_mode(f.text()?)?;
        Ok(self.device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some(label),
            address_mode_u: address,
            address_mode_v: address,
            mag_filter: mag,
            min_filter: min,
            mipmap_filter: mip,
            ..Default::default()
        }))
    }

    fn made_compute_pipeline(&self, f: &mut Fields) -> Result<wgpu::ComputePipeline> {
        let label = f.text()?;
        let module = self.module(f.word())?;
        Ok(self
            .device
            .create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
                label: Some(label),
                layout: None,
                module,
                entry_point: Some(f.text()?),
                compilation_options: self.compilation(),
                cache: None,
            }))
    }

    /// The pipeline whose layout the group takes, the group's index, and
    /// its entries: a binding, then 0 with a buffer, offset and size (0 for
    /// the rest), or 1 or 2 with a view or a sampler.
    fn made_bind_group(&self, f: &mut Fields) -> Result<wgpu::BindGroup> {
        let label = f.text()?;
        let pipeline = f.word();
        let index = f.unsigned();
        let layout = match self.resources.get(&pipeline) {
            Some(Resource::RenderPipeline(p)) => p.get_bind_group_layout(index),
            Some(Resource::ComputePipeline(p)) => p.get_bind_group_layout(index),
            _ => return Err(missing(pipeline, "pipeline")),
        };
        let entries = f.list(|f| {
            let binding = f.unsigned();
            let resource = match f.word() {
                0 => {
                    let buffer = self.buffer(f.word())?;
                    let offset = f.unsigned() as u64;
                    let size = NonZeroU64::new(f.unsigned() as u64);
                    wgpu::BindingResource::Buffer(wgpu::BufferBinding {
                        buffer,
                        offset,
                        size,
                    })
                }
                _ => match self.resources.get(&f.word()) {
                    Some(Resource::View(view)) => wgpu::BindingResource::TextureView(view),
                    Some(Resource::Sampler(sampler)) => wgpu::BindingResource::Sampler(sampler),
                    _ => {
                        return Err(Error::from_reason(
                            "a bind group entry is no view or sampler",
                        ));
                    }
                },
            };
            Ok(wgpu::BindGroupEntry { binding, resource })
        })?;
        Ok(self.device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some(label),
            layout: &layout,
            entries: &entries,
        }))
    }

    /// Each group's bindings in order, each by its kind: 0 a uniform
    /// buffer, 6 a read-only storage buffer, 1 a filtering sampler, and
    /// otherwise a texture (2 float, 3 a cube, 4 a depth array, 5
    /// unfilterable float).
    fn made_pipeline_layout(&self, f: &mut Fields) -> Result<wgpu::PipelineLayout> {
        let label = f.text()?;
        let groups = f.list(|f| {
            let entries = f.list(|f| Ok(layout_entry(f.word())))?;
            let entries: Vec<_> = entries
                .into_iter()
                .enumerate()
                .map(|(slot, mut entry)| {
                    entry.binding = slot as u32;
                    entry
                })
                .collect();
            Ok(self
                .device
                .create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
                    label: None,
                    entries: &entries,
                }))
        })?;
        let groups: Vec<Option<&wgpu::BindGroupLayout>> = groups.iter().map(Some).collect();
        Ok(self
            .device
            .create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
                label: Some(label),
                bind_group_layouts: &groups,
                immediate_size: 0,
            }))
    }

    /// The label, the module, the vertex entry and buffers, the fragment
    /// stage if any (entry, targets), topology, cull mode, and the depth
    /// state if any.
    fn made_render_pipeline(
        &self,
        f: &mut Fields,
        layout: Option<&wgpu::PipelineLayout>,
        samples: u32,
    ) -> Result<wgpu::RenderPipeline> {
        let label = f.text()?;
        let module = self.module(f.word())?;
        let vertex_entry = f.text()?;
        let buffers = f.list(|f| {
            let stride = f.unsigned() as u64;
            let step = match f.text()? {
                "instance" => wgpu::VertexStepMode::Instance,
                _ => wgpu::VertexStepMode::Vertex,
            };
            let attributes = f.list(|f| {
                let format = vertex_format(f.text()?)?;
                Ok(wgpu::VertexAttribute {
                    format,
                    offset: f.unsigned() as u64,
                    shader_location: f.unsigned(),
                })
            })?;
            Ok((stride, step, attributes))
        })?;
        let buffers: Vec<_> = buffers
            .iter()
            .map(|(stride, step, attributes)| {
                Some(wgpu::VertexBufferLayout {
                    array_stride: *stride,
                    step_mode: *step,
                    attributes,
                })
            })
            .collect();
        let fragment = if f.flag() {
            Some((f.text()?, f.list(color_target)?))
        } else {
            None
        };
        let topology = topology(f.text()?)?;
        let cull_mode = cull(f.text()?)?;
        let depth_stencil = if f.flag() {
            let format = texture_format(f.text()?)?;
            let write = f.flag();
            Some(wgpu::DepthStencilState {
                format,
                depth_write_enabled: Some(write),
                depth_compare: Some(compare(f.text()?)?),
                stencil: Default::default(),
                bias: Default::default(),
            })
        } else {
            None
        };
        Ok(self
            .device
            .create_render_pipeline(&wgpu::RenderPipelineDescriptor {
                label: Some(label),
                layout,
                vertex: wgpu::VertexState {
                    module,
                    entry_point: Some(vertex_entry),
                    compilation_options: self.compilation(),
                    buffers: &buffers,
                },
                fragment: fragment
                    .as_ref()
                    .map(|(entry, targets)| wgpu::FragmentState {
                        module,
                        entry_point: Some(entry),
                        compilation_options: self.compilation(),
                        targets,
                    }),
                primitive: wgpu::PrimitiveState {
                    topology,
                    cull_mode,
                    ..Default::default()
                },
                depth_stencil,
                multisample: wgpu::MultisampleState {
                    count: samples,
                    ..Default::default()
                },
                multiview_mask: None,
                cache: None,
            }))
    }
}

/// WGSL as Naga reads it. WebGPU requires `enable subgroups;` before a
/// subgroup builtin, and Naga 30 refuses the directive
/// (github.com/gfx-rs/wgpu/issues/5555): it compiles the builtins without
/// it, gated by the device's own `subgroups` feature, so a device without
/// them still refuses a shader that uses them. Naga has no `subgroupElect`
/// either (github.com/gfx-rs/wgpu/issues/6042): the invocation it elects,
/// the lowest active one, is the one with no active invocation below it.
fn for_naga(code: &str) -> String {
    let lines: Vec<String> = code.lines().filter_map(without_subgroups).collect();
    lines
        .join("\n")
        .replace("subgroupElect()", "(subgroupExclusiveAdd(1u) == 0u)")
}

/// A line as Naga reads it: an `enable` directive without `subgroups`, or
/// nothing when that was all it enabled; any other line as it is.
fn without_subgroups(line: &str) -> Option<String> {
    let directive = line.trim().strip_prefix("enable ");
    let Some(names) = directive.and_then(|rest| rest.strip_suffix(';')) else {
        return Some(line.to_owned());
    };
    let kept: Vec<&str> = names
        .split(',')
        .map(str::trim)
        .filter(|name| !name.is_empty() && *name != "subgroups")
        .collect();
    (!kept.is_empty()).then(|| format!("enable {};", kept.join(", ")))
}

/// A descriptor's label, its first text but for a multisampled texture's
/// and an explicitly laid out pipeline's, which words come before.
fn label_of(kind: i32, descriptor: &[u8]) -> Result<&str> {
    let words = match kind {
        8 => 1,
        10 => 2,
        _ => 0,
    };
    Fields {
        bytes: descriptor,
        at: 4 * words,
    }
    .text()
}

/// A target is a word, 1 when present, before its format and, after
/// another flag, its blend's color and alpha components.
fn color_target(f: &mut Fields) -> Result<Option<wgpu::ColorTargetState>> {
    if !f.flag() {
        return Ok(None);
    }
    let format = texture_format(f.text()?)?;
    let blend = if f.flag() {
        Some(wgpu::BlendState {
            color: component(f)?,
            alpha: component(f)?,
        })
    } else {
        None
    };
    Ok(Some(wgpu::ColorTargetState {
        format,
        blend,
        write_mask: wgpu::ColorWrites::ALL,
    }))
}

fn component(f: &mut Fields) -> Result<wgpu::BlendComponent> {
    let operation = blend_operation(f.text()?)?;
    Ok(wgpu::BlendComponent {
        operation,
        src_factor: blend_factor(f.text()?)?,
        dst_factor: blend_factor(f.text()?)?,
    })
}

fn layout_entry(kind: i32) -> wgpu::BindGroupLayoutEntry {
    let both = wgpu::ShaderStages::VERTEX | wgpu::ShaderStages::FRAGMENT;
    let buffer = |ty| wgpu::BindingType::Buffer {
        ty,
        has_dynamic_offset: false,
        min_binding_size: None,
    };
    let texture = |sample_type, view_dimension| wgpu::BindingType::Texture {
        sample_type,
        view_dimension,
        multisampled: false,
    };
    let (visibility, ty) = match kind {
        0 => (both, buffer(wgpu::BufferBindingType::Uniform)),
        6 => (
            both,
            buffer(wgpu::BufferBindingType::Storage { read_only: true }),
        ),
        1 => (
            wgpu::ShaderStages::FRAGMENT,
            wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
        ),
        3 => (
            wgpu::ShaderStages::FRAGMENT,
            texture(
                wgpu::TextureSampleType::Float { filterable: true },
                wgpu::TextureViewDimension::Cube,
            ),
        ),
        4 => (
            wgpu::ShaderStages::FRAGMENT,
            texture(
                wgpu::TextureSampleType::Depth,
                wgpu::TextureViewDimension::D2Array,
            ),
        ),
        5 => (
            wgpu::ShaderStages::FRAGMENT,
            texture(
                wgpu::TextureSampleType::Float { filterable: false },
                wgpu::TextureViewDimension::D2,
            ),
        ),
        _ => (
            wgpu::ShaderStages::FRAGMENT,
            texture(
                wgpu::TextureSampleType::Float { filterable: true },
                wgpu::TextureViewDimension::D2,
            ),
        ),
    };
    wgpu::BindGroupLayoutEntry {
        binding: 0,
        visibility,
        ty,
        count: None,
    }
}

// ---- Names ----

// WebGPU's names for the enum values (snail shell gpu) sends, as its
// `...-name` functions spell them.

fn unknown(what: &str, name: &str) -> Error {
    Error::from_reason(format!("wgpu host: no {what} named {name:?}"))
}

fn texture_format(name: &str) -> Result<wgpu::TextureFormat> {
    use wgpu::TextureFormat as T;
    Ok(match name {
        "r8unorm" => T::R8Unorm,
        "rg8unorm" => T::Rg8Unorm,
        "rgba8unorm" => T::Rgba8Unorm,
        "rgba8unorm-srgb" => T::Rgba8UnormSrgb,
        "bgra8unorm" => T::Bgra8Unorm,
        "bgra8unorm-srgb" => T::Bgra8UnormSrgb,
        "r32uint" => T::R32Uint,
        "rgba32uint" => T::Rgba32Uint,
        "rg16float" => T::Rg16Float,
        "r32float" => T::R32Float,
        "rg32uint" => T::Rg32Uint,
        "rgba16float" => T::Rgba16Float,
        "rgba32float" => T::Rgba32Float,
        "rg11b10ufloat" => T::Rg11b10Ufloat,
        "depth24plus" => T::Depth24Plus,
        "depth32float" => T::Depth32Float,
        _ => return Err(unknown("texture format", name)),
    })
}

fn vertex_format(name: &str) -> Result<wgpu::VertexFormat> {
    use wgpu::VertexFormat as V;
    Ok(match name {
        "float32" => V::Float32,
        "float32x2" => V::Float32x2,
        "float32x3" => V::Float32x3,
        "float32x4" => V::Float32x4,
        "uint32" => V::Uint32,
        "uint32x2" => V::Uint32x2,
        "uint32x3" => V::Uint32x3,
        "uint32x4" => V::Uint32x4,
        "sint32" => V::Sint32,
        "sint32x2" => V::Sint32x2,
        "sint32x4" => V::Sint32x4,
        "unorm8x4" => V::Unorm8x4,
        _ => return Err(unknown("vertex format", name)),
    })
}

fn filter(name: &str) -> Result<wgpu::FilterMode> {
    match name {
        "nearest" => Ok(wgpu::FilterMode::Nearest),
        "linear" => Ok(wgpu::FilterMode::Linear),
        _ => Err(unknown("filter", name)),
    }
}

fn mipmap_filter(name: &str) -> Result<wgpu::MipmapFilterMode> {
    match name {
        "nearest" => Ok(wgpu::MipmapFilterMode::Nearest),
        "linear" => Ok(wgpu::MipmapFilterMode::Linear),
        _ => Err(unknown("mipmap filter", name)),
    }
}

fn address_mode(name: &str) -> Result<wgpu::AddressMode> {
    match name {
        "clamp-to-edge" => Ok(wgpu::AddressMode::ClampToEdge),
        "repeat" => Ok(wgpu::AddressMode::Repeat),
        "mirror-repeat" => Ok(wgpu::AddressMode::MirrorRepeat),
        _ => Err(unknown("address mode", name)),
    }
}

fn blend_factor(name: &str) -> Result<wgpu::BlendFactor> {
    use wgpu::BlendFactor as B;
    Ok(match name {
        "zero" => B::Zero,
        "one" => B::One,
        "src" => B::Src,
        "one-minus-src" => B::OneMinusSrc,
        "src-alpha" => B::SrcAlpha,
        "one-minus-src-alpha" => B::OneMinusSrcAlpha,
        "dst" => B::Dst,
        "one-minus-dst" => B::OneMinusDst,
        "dst-alpha" => B::DstAlpha,
        "one-minus-dst-alpha" => B::OneMinusDstAlpha,
        _ => return Err(unknown("blend factor", name)),
    })
}

fn blend_operation(name: &str) -> Result<wgpu::BlendOperation> {
    use wgpu::BlendOperation as B;
    Ok(match name {
        "add" => B::Add,
        "subtract" => B::Subtract,
        "reverse-subtract" => B::ReverseSubtract,
        "min" => B::Min,
        "max" => B::Max,
        _ => return Err(unknown("blend operation", name)),
    })
}

fn topology(name: &str) -> Result<wgpu::PrimitiveTopology> {
    use wgpu::PrimitiveTopology as P;
    Ok(match name {
        "point-list" => P::PointList,
        "line-list" => P::LineList,
        "line-strip" => P::LineStrip,
        "triangle-list" => P::TriangleList,
        "triangle-strip" => P::TriangleStrip,
        _ => return Err(unknown("topology", name)),
    })
}

fn cull(name: &str) -> Result<Option<wgpu::Face>> {
    match name {
        "none" => Ok(None),
        "front" => Ok(Some(wgpu::Face::Front)),
        "back" => Ok(Some(wgpu::Face::Back)),
        _ => Err(unknown("cull mode", name)),
    }
}

fn compare(name: &str) -> Result<wgpu::CompareFunction> {
    use wgpu::CompareFunction as C;
    Ok(match name {
        "never" => C::Never,
        "less" => C::Less,
        "equal" => C::Equal,
        "less-equal" => C::LessEqual,
        "greater" => C::Greater,
        "not-equal" => C::NotEqual,
        "greater-equal" => C::GreaterEqual,
        "always" => C::Always,
        _ => return Err(unknown("compare function", name)),
    })
}

fn view_dimension(name: &str) -> Result<wgpu::TextureViewDimension> {
    match name {
        "2d" => Ok(wgpu::TextureViewDimension::D2),
        "2d-array" => Ok(wgpu::TextureViewDimension::D2Array),
        "cube" => Ok(wgpu::TextureViewDimension::Cube),
        _ => Err(unknown("view dimension", name)),
    }
}

// ---- Waiting ----

// A wait is a flag wgpu's callback sets once the device has done what
// it waits for: 1 when done, 2 when a mapping failed. wgpu runs
// callbacks only as the device is polled, and a callback that runs on
// another thread reaches Node's only through a wake-up of each thread,
// tens to hundreds of microseconds on an idle machine. So
// host/native/gpu.mjs polls on Node's own thread at each turn of its
// loop, and after a millisecond of that waits on a
// thread of Node's pool instead (`Waiter`'s `block`), which costs a
// wake-up but no longer a core.

type Flag = Arc<AtomicU8>;

enum Waiting {
    Done(Flag),
    Times(Vec<(Flag, Reading)>),
    Read {
        flag: Flag,
        buffer: wgpu::Buffer,
        range: std::ops::Range<u64>,
    },
}

fn raise(flag: &Flag, value: u8) {
    flag.store(value, Ordering::Release);
}

/// Waits on a thread of Node's pool until the device has done the work
/// submitted so far, running every callback that work settles.
pub struct Block {
    device: wgpu::Device,
}

#[napi]
pub struct Waiter {
    device: wgpu::Device,
}

#[napi]
impl Waiter {
    #[napi]
    pub fn block(&self) -> AsyncTask<Block> {
        AsyncTask::new(Block {
            device: self.device.clone(),
        })
    }
}

impl Task for Block {
    type Output = ();
    type JsValue = ();

    fn compute(&mut self) -> Result<()> {
        self.device
            .poll(wgpu::PollType::wait_indefinitely())
            .map_err(|error| Error::from_reason(error.to_string()))?;
        Ok(())
    }

    fn resolve(&mut self, _env: Env, _: ()) -> Result<()> {
        Ok(())
    }
}

// ---- The device's timeline ----

// While a run is traced (host/browser/trace.mjs), the host times every
// pass on a device with `timestamp-query`, so that a trace shows the
// device's work beside the program's, as host/browser/gpu.mjs does on a
// page. A pass the program times writes the program's queries, and any
// other two of the host's own, from sets of 64 its encoder's passes
// share. As an encoder finishes, the queries its passes wrote are
// resolved, a range of each set in turn, and copied into one buffer,
// which is read once the device has done that work. Each pass is then
// named for the first pipelines it set, and its times count in
// milliseconds from the first time read; host/native/gpu.mjs places them
// on the program's clock. WebGPU times passes, not dispatches, so a pass
// is the finest span.

/// A pass's timestamp writes: the query set, by its key, the program's id
/// for it or a negative number for one of the host's own, and the two
/// queries.
#[derive(Clone)]
struct Writes {
    key: i64,
    set: wgpu::QuerySet,
    beginning: u32,
    end: u32,
}

/// A timed pass: its writes, what kind of pass it is or its depth
/// attachment's label, and the pipelines it set.
struct Timed {
    writes: Writes,
    kind: String,
    pipelines: Vec<String>,
}

/// An encoder's timed passes, and the host's own sets they write.
#[derive(Default)]
struct Recorded {
    passes: Vec<Timed>,
    own: Vec<(i64, wgpu::QuerySet)>,
    used: u32,
}

/// A command buffer's times, resolved into `readback` after its
/// commands: each pass's name and the slots of its two times. The
/// buffers go once read; the query sets live as long as wgpu needs them.
struct Reading {
    readback: wgpu::Buffer,
    passes: Vec<(String, usize, usize)>,
    resolved: Vec<wgpu::Buffer>,
}

#[derive(Default)]
struct Timeline {
    encoders: HashMap<i32, Recorded>,
    passes: HashMap<i32, (i32, usize)>,
    finished: HashMap<i32, Reading>,
    queued: Vec<Reading>,
    keys: i64,
    origin: Option<u64>,
}

/// An adapter as a trace or a benchmark names it.
#[napi(object)]
pub struct Adapter {
    pub name: String,
    pub vendor: u32,
    pub device: u32,
    pub kind: String,
    pub driver: String,
    pub backend: String,
}

/// A pass on the device, in milliseconds from the first time read.
#[napi(object)]
pub struct PassTime {
    pub name: String,
    pub begin: f64,
    pub end: f64,
}

/// A pass is named for the first three pipelines it set, and how many
/// more: `splat/fit, scan/scan_tiles, scan/add_sums +2`.
fn pass_name(kind: &str, pipelines: &[String]) -> String {
    if pipelines.is_empty() || (kind != "render pass" && kind != "compute pass") {
        return kind.to_owned();
    }
    let named = pipelines[..pipelines.len().min(3)].join(", ");
    match pipelines.len() {
        more @ 4.. => format!("{named} +{}", more - 3),
        _ => named,
    }
}

impl Host {
    /// The writes a pass of `encoder` makes: the program's, or, while the
    /// timeline runs, two of the host's own; either is recorded.
    fn pass_writes(&mut self, encoder: i32, program: Option<Writes>, kind: &str) -> Option<Writes> {
        let Some(timeline) = self.timeline.as_mut() else {
            return program;
        };
        let record = timeline.encoders.entry(encoder).or_default();
        let writes = program.unwrap_or_else(|| {
            if record.own.is_empty() || record.used == 64 {
                let set = self.device.create_query_set(&wgpu::QuerySetDescriptor {
                    label: Some("trace"),
                    ty: wgpu::QueryType::Timestamp,
                    count: 64,
                });
                timeline.keys -= 1;
                record.own.push((timeline.keys, set));
                record.used = 0;
            }
            record.used += 2;
            let (key, set) = record.own.last().unwrap().clone();
            Writes {
                key,
                set,
                beginning: record.used - 2,
                end: record.used - 1,
            }
        });
        record.passes.push(Timed {
            writes: writes.clone(),
            kind: kind.to_owned(),
            pipelines: Vec::new(),
        });
        Some(writes)
    }

    fn note_pass(&mut self, pass: i32, encoder: i32) {
        if let Some(timeline) = self.timeline.as_mut() {
            let count = timeline
                .encoders
                .get(&encoder)
                .map_or(0, |record| record.passes.len());
            timeline
                .passes
                .insert(pass, (encoder, count.saturating_sub(1)));
        }
    }

    fn note_pipeline(&mut self, pass: i32, pipeline: i32) {
        let Some(timeline) = self.timeline.as_mut() else {
            return;
        };
        let (Some(&(encoder, index)), Some(label)) =
            (timeline.passes.get(&pass), self.labels.get(&pipeline))
        else {
            return;
        };
        let pipelines = &mut timeline.encoders.get_mut(&encoder).unwrap().passes[index].pipelines;
        if !pipelines.contains(label) {
            pipelines.push(label.clone());
        }
    }

    /// The times `encoder`'s passes wrote, resolved after its commands.
    fn resolve_times(&mut self, id: i32, encoder: &mut wgpu::CommandEncoder) -> Option<Reading> {
        let timeline = self.timeline.as_mut()?;
        let record = timeline.encoders.remove(&id)?;
        timeline.passes.retain(|_, (owner, _)| *owner != id);
        let mut ranges: Vec<(i64, wgpu::QuerySet, u32, u32)> = Vec::new();
        for Timed { writes: w, .. } in &record.passes {
            let (low, high) = (w.beginning.min(w.end), w.beginning.max(w.end));
            match ranges.iter_mut().find(|range| range.0 == w.key) {
                Some(range) => (range.2, range.3) = (range.2.min(low), range.3.max(high)),
                None => ranges.push((w.key, w.set.clone(), low, high)),
            }
        }
        let count = |low: u32, high: u32| (high - low + 1) as u64;
        let slots: u64 = ranges.iter().map(|range| count(range.2, range.3)).sum();
        let readback = self.device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("trace/times"),
            size: 8 * slots,
            usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
            mapped_at_creation: false,
        });
        let (mut first, mut resolved, mut at) = (HashMap::new(), Vec::new(), 0);
        for (key, set, low, high) in &ranges {
            let buffer = self.device.create_buffer(&wgpu::BufferDescriptor {
                label: Some("trace/resolved"),
                size: 8 * count(*low, *high),
                usage: wgpu::BufferUsages::QUERY_RESOLVE | wgpu::BufferUsages::COPY_SRC,
                mapped_at_creation: false,
            });
            encoder.resolve_query_set(set, *low..*high + 1, &buffer, 0);
            encoder.copy_buffer_to_buffer(&buffer, 0, &readback, 8 * at, 8 * count(*low, *high));
            first.insert(*key, at as i64 - *low as i64);
            at += count(*low, *high);
            resolved.push(buffer);
        }
        let slot = |w: &Writes, query: u32| (first[&w.key] + query as i64) as usize;
        let passes = record.passes.iter().map(|t| {
            (
                pass_name(&t.kind, &t.pipelines),
                slot(&t.writes, t.writes.beginning),
                slot(&t.writes, t.writes.end),
            )
        });
        Some(Reading {
            passes: passes.collect(),
            readback,
            resolved,
        })
    }

    /// A mapped reading's passes, each with times since the first time
    /// read.
    fn passes_read(&mut self, reading: &Reading) -> Result<Vec<PassTime>> {
        let mapped = reading
            .readback
            .slice(..)
            .get_mapped_range()
            .map_err(|error| Error::from_reason(error.to_string()))?;
        let times: Vec<u64> = mapped
            .chunks_exact(8)
            .map(|time| u64::from_le_bytes(time.try_into().unwrap()))
            .collect();
        drop(mapped);
        let timeline = self.timeline.as_mut().unwrap();
        let mut passes = Vec::new();
        for (name, beginning, end) in &reading.passes {
            let (begin, end) = (times[*beginning], times[*end]);
            if begin == 0 || end < begin {
                continue;
            }
            let origin = *timeline.origin.get_or_insert(begin) as i128;
            let ms = |time: u64| (time as i128 - origin) as f64 / 1e6;
            passes.push(PassTime {
                name: name.clone(),
                begin: ms(begin),
                end: ms(end),
            });
        }
        Ok(passes)
    }

    /// Maps the readbacks of the command buffers just submitted, as one
    /// wait; 0 when none was timed.
    fn read_times(&mut self) -> i32 {
        let Some(timeline) = self.timeline.as_mut() else {
            return 0;
        };
        if timeline.queued.is_empty() {
            return 0;
        }
        let reads = std::mem::take(&mut timeline.queued)
            .into_iter()
            .map(|reading| {
                let flag = Flag::default();
                let raised = flag.clone();
                reading
                    .readback
                    .slice(..)
                    .map_async(wgpu::MapMode::Read, move |result| {
                        raise(&raised, if result.is_ok() { 1 } else { 2 })
                    });
                (flag, reading)
            });
        let reads = reads.collect();
        self.keep_wait(Waiting::Times(reads))
    }
}

// ---- The program's calls ----

#[napi]
impl Host {
    /// The optional features the device has, by name, separated by spaces.
    #[napi]
    pub fn features(&self) -> String {
        self.optional.join(" ")
    }

    #[napi]
    pub fn storage_binding_size(&self) -> u32 {
        self.device
            .limits()
            .max_storage_buffer_binding_size
            .min(i32::MAX as u64) as u32
    }

    /// The adapter the device is on.
    #[napi]
    pub fn adapter(&self) -> Adapter {
        let info = &self.adapter;
        Adapter {
            name: info.name.clone(),
            vendor: info.vendor,
            device: info.device,
            kind: format!("{:?}", info.device_type),
            driver: format!("{} {}", info.driver, info.driver_info),
            backend: format!("{:?}", info.backend),
        }
    }

    /// Times every pass from now on, on a device with `timestamp-query`
    /// ("The device's timeline"); answers whether it does.
    #[napi]
    pub fn trace(&mut self) -> bool {
        if self
            .device
            .features()
            .contains(wgpu::Features::TIMESTAMP_QUERY)
        {
            self.timeline.get_or_insert_with(Timeline::default);
        }
        self.timeline.is_some()
    }

    #[napi]
    pub fn create(&mut self, kind: i32, descriptor: Uint8Array) -> Result<i32> {
        let made = self.made(
            kind,
            &mut Fields {
                bytes: &descriptor,
                at: 0,
            },
        )?;
        let labelled = matches!(
            made,
            Resource::Texture(_) | Resource::RenderPipeline(_) | Resource::ComputePipeline(_)
        );
        let id = self.keep(made);
        if labelled {
            self.labels
                .insert(id, label_of(kind, &descriptor)?.to_owned());
        }
        Ok(id)
    }

    /// A view's dimension, first level and count, and first layer and
    /// count, 0 meaning the rest.
    #[napi]
    pub fn create_view(&mut self, texture: i32, descriptor: Uint8Array) -> Result<i32> {
        let f = &mut Fields {
            bytes: &descriptor,
            at: 0,
        };
        let dimension = view_dimension(f.text()?)?;
        let (base_mip_level, mips, base_array_layer, layers) =
            (f.unsigned(), f.unsigned(), f.unsigned(), f.unsigned());
        let label = self.labels.get(&texture).cloned();
        let texture = self.texture(texture)?;
        let view = texture.create_view(&wgpu::TextureViewDescriptor {
            label: None,
            dimension: Some(dimension),
            base_mip_level,
            mip_level_count: (mips != 0).then_some(mips),
            base_array_layer,
            array_layer_count: (layers != 0).then_some(layers),
            ..Default::default()
        });
        let id = self.keep(Resource::View(view));
        if let Some(label) = label {
            self.labels.insert(id, label);
        }
        Ok(id)
    }

    /// A decoded image's texels, RGBA eight bits a channel, in a new
    /// texture of its size.
    #[napi]
    pub fn image_texture(
        &mut self,
        width: u32,
        height: u32,
        usage: u32,
        texels: Uint8Array,
    ) -> Result<i32> {
        let size = wgpu::Extent3d {
            width,
            height,
            depth_or_array_layers: 1,
        };
        let texture = self.device.create_texture(&wgpu::TextureDescriptor {
            label: Some("decoded"),
            size,
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba8Unorm,
            usage: wgpu::TextureUsages::from_bits_truncate(usage),
            view_formats: &[],
        });
        let layout = wgpu::TexelCopyBufferLayout {
            offset: 0,
            bytes_per_row: Some(4 * width),
            rows_per_image: Some(height),
        };
        self.queue
            .write_texture(texture.as_image_copy(), &texels, layout, size);
        let id = self.keep(Resource::Texture(texture));
        self.labels.insert(id, "decoded".to_owned());
        Ok(id)
    }

    /// At the next submit a buffer or texture frees its memory; any other
    /// object is forgotten.
    #[napi]
    pub fn destroy(&mut self, id: i32) {
        self.retired.push(id);
    }

    #[napi]
    pub fn write_buffer(&mut self, id: i32, offset: u32, bytes: Uint8Array) -> Result<()> {
        self.queue
            .write_buffer(self.buffer(id)?, offset as u64, &bytes);
        Ok(())
    }

    #[napi]
    pub fn write_texture(
        &mut self,
        id: i32,
        mip: u32,
        x: u32,
        y: u32,
        layer: u32,
        bytes_per_row: u32,
        width: u32,
        height: u32,
        bytes: Uint8Array,
    ) -> Result<()> {
        let layout = wgpu::TexelCopyBufferLayout {
            offset: 0,
            bytes_per_row: Some(bytes_per_row),
            rows_per_image: Some(height),
        };
        let size = wgpu::Extent3d {
            width,
            height,
            depth_or_array_layers: 1,
        };
        self.queue
            .write_texture(self.copy_at(id, mip, x, y, layer)?, &bytes, layout, size);
        Ok(())
    }

    /// A wait for the work submitted so far.
    #[napi]
    pub fn start_done(&mut self) -> i32 {
        let flag = Flag::default();
        let raised = flag.clone();
        self.queue.on_submitted_work_done(move || raise(&raised, 1));
        self.keep_wait(Waiting::Done(flag))
    }

    /// A wait for a range of a buffer made with `Map-Read` to be mapped.
    #[napi]
    pub fn start_read(&mut self, id: i32, offset: u32, size: u32) -> Result<i32> {
        let (flag, buffer) = (Flag::default(), self.buffer(id)?.clone());
        let range = offset as u64..offset as u64 + size as u64;
        let raised = flag.clone();
        buffer
            .slice(range.clone())
            .map_async(wgpu::MapMode::Read, move |result| {
                raise(&raised, if result.is_ok() { 1 } else { 2 })
            });
        Ok(self.keep_wait(Waiting::Read {
            flag,
            buffer,
            range,
        }))
    }

    /// Runs the callbacks of whatever the device has done, without waiting.
    #[napi]
    pub fn check(&self) -> Result<()> {
        self.device
            .poll(wgpu::PollType::Poll)
            .map_err(|error| Error::from_reason(error.to_string()))?;
        Ok(())
    }

    #[napi]
    pub fn settled(&self, wait: i32) -> bool {
        match self.waits.get(&wait) {
            Some(Waiting::Done(flag) | Waiting::Read { flag, .. }) => {
                flag.load(Ordering::Acquire) != 0
            }
            Some(Waiting::Times(reads)) => reads
                .iter()
                .all(|(flag, _)| flag.load(Ordering::Acquire) != 0),
            None => true,
        }
    }

    /// The device's waiter, kept apart from the host: napi-rs holds a
    /// method's borrow of its object until the task the method answers
    /// settles, and the program's other tasks write the host meanwhile.
    #[napi]
    pub fn waiter(&self) -> Waiter {
        Waiter {
            device: self.device.clone(),
        }
    }

    /// A settled wait's bytes, copied out of the mapping, which then ends;
    /// a wait for the device's work answers none.
    #[napi]
    pub fn take(&mut self, wait: i32) -> Result<Option<Buffer>> {
        match self.waits.remove(&wait) {
            Some(Waiting::Read {
                flag,
                buffer,
                range,
            }) => {
                if flag.load(Ordering::Acquire) != 1 {
                    return Err(Error::from_reason(
                        "a gpu buffer could not be mapped for reading",
                    ));
                }
                let bytes = buffer
                    .slice(range)
                    .get_mapped_range()
                    .map_err(|error| Error::from_reason(error.to_string()))?
                    .to_vec();
                buffer.unmap();
                Ok(Some(bytes.into()))
            }
            _ => Ok(None),
        }
    }

    /// A settled wait's passes and their times; a pass whose times did
    /// not come, as on a device that wrote none, is left out.
    #[napi]
    pub fn take_times(&mut self, wait: i32) -> Result<Vec<PassTime>> {
        let Some(Waiting::Times(reads)) = self.waits.remove(&wait) else {
            return Ok(Vec::new());
        };
        let mut passes = Vec::new();
        for (flag, reading) in reads {
            if flag.load(Ordering::Acquire) == 1 {
                passes.extend(self.passes_read(&reading)?);
                reading.readback.unmap();
            }
            reading.readback.destroy();
            reading.resolved.iter().for_each(wgpu::Buffer::destroy);
        }
        Ok(passes)
    }

    // ---- Encoders ----

    #[napi]
    pub fn encoder(&mut self) -> i32 {
        let encoder = self.device.create_command_encoder(&Default::default());
        self.keep_work(Work::Encoder(encoder))
    }

    #[napi]
    pub fn copy_buffer(
        &mut self,
        encoder: i32,
        source: i32,
        source_offset: u32,
        destination: i32,
        destination_offset: u32,
        size: u32,
    ) -> Result<()> {
        let (source, destination) = (
            self.buffer(source)?.clone(),
            self.buffer(destination)?.clone(),
        );
        self.open_encoder(encoder)?.copy_buffer_to_buffer(
            &source,
            source_offset as u64,
            &destination,
            destination_offset as u64,
            size as u64,
        );
        Ok(())
    }

    #[napi]
    pub fn copy_texture_to_buffer(
        &mut self,
        encoder: i32,
        texture: i32,
        mip: u32,
        x: u32,
        y: u32,
        layer: u32,
        buffer: i32,
        offset: u32,
        bytes_per_row: u32,
        width: u32,
        height: u32,
    ) -> Result<()> {
        let texture = self.texture(texture)?.clone();
        let buffer = self.buffer(buffer)?.clone();
        let source = wgpu::TexelCopyTextureInfo {
            texture: &texture,
            mip_level: mip,
            origin: wgpu::Origin3d { x, y, z: layer },
            aspect: wgpu::TextureAspect::All,
        };
        let layout = wgpu::TexelCopyBufferLayout {
            offset: offset as u64,
            bytes_per_row: Some(bytes_per_row),
            rows_per_image: Some(height),
        };
        let size = wgpu::Extent3d {
            width,
            height,
            depth_or_array_layers: 1,
        };
        self.open_encoder(encoder)?.copy_texture_to_buffer(
            source,
            wgpu::TexelCopyBufferInfo {
                buffer: &buffer,
                layout,
            },
            size,
        );
        Ok(())
    }

    #[napi]
    pub fn copy_texture(
        &mut self,
        encoder: i32,
        source: i32,
        source_mip: u32,
        sx: u32,
        sy: u32,
        source_layer: u32,
        destination: i32,
        mip: u32,
        x: u32,
        y: u32,
        layer: u32,
        width: u32,
        height: u32,
    ) -> Result<()> {
        let (from, to) = (
            self.texture(source)?.clone(),
            self.texture(destination)?.clone(),
        );
        let at = |texture, mip_level, x, y, z| wgpu::TexelCopyTextureInfo {
            texture,
            mip_level,
            origin: wgpu::Origin3d { x, y, z },
            aspect: wgpu::TextureAspect::All,
        };
        let size = wgpu::Extent3d {
            width,
            height,
            depth_or_array_layers: 1,
        };
        self.open_encoder(encoder)?.copy_texture_to_texture(
            at(&from, source_mip, sx, sy, source_layer),
            at(&to, mip, x, y, layer),
            size,
        );
        Ok(())
    }

    #[napi]
    pub fn resolve_queries(
        &mut self,
        encoder: i32,
        query_set: i32,
        first: u32,
        count: u32,
        buffer: i32,
        offset: u32,
    ) -> Result<()> {
        let (set, buffer) = (
            self.query_set(query_set)?.clone(),
            self.buffer(buffer)?.clone(),
        );
        self.open_encoder(encoder)?.resolve_query_set(
            &set,
            first..first + count,
            &buffer,
            offset as u64,
        );
        Ok(())
    }

    #[napi]
    pub fn finish(&mut self, encoder: i32) -> Result<i32> {
        let mut commands = self.take_encoder(encoder)?;
        let times = self.resolve_times(encoder, &mut commands);
        let id = self.keep_work(Work::Commands(commands.finish()));
        if let (Some(timeline), Some(times)) = (self.timeline.as_mut(), times) {
            timeline.finished.insert(id, times);
        }
        Ok(id)
    }

    #[napi]
    pub fn queue_buffer(&mut self, commands: i32) -> Result<()> {
        let buffer = self.take_commands(commands)?;
        self.queued.push(buffer);
        if let Some(timeline) = self.timeline.as_mut() {
            timeline.queued.extend(timeline.finished.remove(&commands));
        }
        Ok(())
    }

    /// Submits the queued command buffers, then lets go of each object
    /// destroyed since the last submit. While the timeline runs, answers
    /// the wait for the times of the passes submitted, or 0.
    #[napi]
    pub fn submit(&mut self) -> i32 {
        self.queue.submit(self.queued.drain(..));
        for id in std::mem::take(&mut self.retired) {
            self.labels.remove(&id);
            match self.resources.remove(&id) {
                Some(Resource::Buffer(buffer)) => buffer.destroy(),
                Some(Resource::Texture(texture)) => texture.destroy(),
                _ => {}
            }
        }
        self.read_times()
    }

    // ---- Render passes ----

    #[napi]
    pub fn pass_color(
        &mut self,
        view: i32,
        clear: i32,
        r: f64,
        g: f64,
        b: f64,
        a: f64,
        store: i32,
        resolve: i32,
    ) -> Result<()> {
        let load = if clear != 0 {
            wgpu::LoadOp::Clear(wgpu::Color { r, g, b, a })
        } else {
            wgpu::LoadOp::Load
        };
        let store = if store != 0 {
            wgpu::StoreOp::Store
        } else {
            wgpu::StoreOp::Discard
        };
        let resolve = if resolve != 0 {
            Some(self.view(resolve)?.clone())
        } else {
            None
        };
        let view = self.view(view)?.clone();
        self.pending
            .colors
            .push(Some((view, wgpu::Operations { load, store }, resolve)));
        Ok(())
    }

    #[napi]
    pub fn pass_no_color(&mut self) {
        self.pending.colors.push(None);
    }

    /// A depth attachment loads (0), clears (1), or is read-only (2).
    #[napi]
    pub fn pass_depth(&mut self, view: i32, load: i32, depth: f64, store: i32) -> Result<()> {
        self.pending.depth_label = self.labels.get(&view).cloned();
        let view = self.view(view)?.clone();
        let operations = (load != 2).then(|| wgpu::Operations {
            load: if load == 1 {
                wgpu::LoadOp::Clear(depth as f32)
            } else {
                wgpu::LoadOp::Load
            },
            store: if store != 0 {
                wgpu::StoreOp::Store
            } else {
                wgpu::StoreOp::Discard
            },
        });
        self.pending.depth = Some((view, operations));
        Ok(())
    }

    #[napi]
    pub fn pass_timestamps(&mut self, query_set: i32, beginning: u32, end: u32) -> Result<()> {
        let set = self.query_set(query_set)?.clone();
        self.pending.timestamps = Some(Writes {
            key: query_set as i64,
            set,
            beginning,
            end,
        });
        Ok(())
    }

    #[napi]
    pub fn begin_pass(&mut self, encoder: i32) -> Result<i32> {
        let Pending {
            colors,
            depth,
            depth_label,
            timestamps,
        } = std::mem::take(&mut self.pending);
        let label = depth_label.filter(|_| colors.is_empty());
        let timestamps = self.pass_writes(
            encoder,
            timestamps,
            label.as_deref().unwrap_or("render pass"),
        );
        let color_attachments: Vec<_> = colors
            .iter()
            .map(|color| {
                color
                    .as_ref()
                    .map(|(view, ops, resolve)| wgpu::RenderPassColorAttachment {
                        view,
                        depth_slice: None,
                        resolve_target: resolve.as_ref(),
                        ops: *ops,
                    })
            })
            .collect();
        let depth_stencil_attachment =
            depth
                .as_ref()
                .map(|(view, ops)| wgpu::RenderPassDepthStencilAttachment {
                    view,
                    depth_ops: *ops,
                    stencil_ops: None,
                });
        let timestamp_writes = timestamps
            .as_ref()
            .map(|writes| wgpu::RenderPassTimestampWrites {
                query_set: &writes.set,
                beginning_of_pass_write_index: Some(writes.beginning),
                end_of_pass_write_index: Some(writes.end),
            });
        let pass = self
            .open_encoder(encoder)?
            .begin_render_pass(&wgpu::RenderPassDescriptor {
                label: label.as_deref(),
                color_attachments: &color_attachments,
                depth_stencil_attachment,
                timestamp_writes,
                occlusion_query_set: None,
                multiview_mask: None,
            })
            .forget_lifetime();
        let id = self.keep_work(Work::RenderPass(pass));
        self.note_pass(id, encoder);
        Ok(id)
    }

    #[napi]
    pub fn set_pipeline(&mut self, pass: i32, pipeline: i32) -> Result<()> {
        self.note_pipeline(pass, pipeline);
        let pipeline = self.render_pipeline(pipeline)?.clone();
        self.render_pass(pass)?.set_pipeline(&pipeline);
        Ok(())
    }

    #[napi]
    pub fn set_bind_group(&mut self, pass: i32, index: u32, group: i32) -> Result<()> {
        let group = self.bind_group(group)?.clone();
        self.render_pass(pass)?.set_bind_group(index, &group, &[]);
        Ok(())
    }

    #[napi]
    pub fn set_vertex_buffer(
        &mut self,
        pass: i32,
        slot: u32,
        buffer: i32,
        offset: u32,
    ) -> Result<()> {
        let buffer = self.buffer(buffer)?.clone();
        self.render_pass(pass)?
            .set_vertex_buffer(slot, buffer.slice(offset as u64..));
        Ok(())
    }

    /// Format 1 is 32-bit indices, 0 16-bit.
    #[napi]
    pub fn set_index_buffer(
        &mut self,
        pass: i32,
        buffer: i32,
        format: i32,
        offset: u32,
    ) -> Result<()> {
        let buffer = self.buffer(buffer)?.clone();
        let format = if format != 0 {
            wgpu::IndexFormat::Uint32
        } else {
            wgpu::IndexFormat::Uint16
        };
        self.render_pass(pass)?
            .set_index_buffer(buffer.slice(offset as u64..), format);
        Ok(())
    }

    #[napi]
    pub fn set_scissor(
        &mut self,
        pass: i32,
        x: u32,
        y: u32,
        width: u32,
        height: u32,
    ) -> Result<()> {
        self.render_pass(pass)?
            .set_scissor_rect(x, y, width, height);
        Ok(())
    }

    #[napi]
    pub fn draw(
        &mut self,
        pass: i32,
        vertices: u32,
        instances: u32,
        first_vertex: u32,
        first_instance: u32,
    ) -> Result<()> {
        self.render_pass(pass)?.draw(
            first_vertex..first_vertex + vertices,
            first_instance..first_instance + instances,
        );
        Ok(())
    }

    #[napi]
    pub fn draw_indexed(
        &mut self,
        pass: i32,
        indices: u32,
        instances: u32,
        first_index: u32,
        base_vertex: i32,
        first_instance: u32,
    ) -> Result<()> {
        self.render_pass(pass)?.draw_indexed(
            first_index..first_index + indices,
            base_vertex,
            first_instance..first_instance + instances,
        );
        Ok(())
    }

    #[napi]
    pub fn draw_indexed_indirect(&mut self, pass: i32, buffer: i32, offset: u32) -> Result<()> {
        let buffer = self.buffer(buffer)?.clone();
        self.render_pass(pass)?
            .draw_indexed_indirect(&buffer, offset as u64);
        Ok(())
    }

    /// A pass ends as it is dropped.
    #[napi]
    pub fn end_pass(&mut self, pass: i32) {
        self.work.remove(&pass);
    }

    // ---- Compute passes ----

    #[napi]
    pub fn begin_compute(&mut self, encoder: i32) -> Result<i32> {
        let program = self.pending.timestamps.take();
        let timestamps = self.pass_writes(encoder, program, "compute pass");
        let timestamp_writes = timestamps
            .as_ref()
            .map(|writes| wgpu::ComputePassTimestampWrites {
                query_set: &writes.set,
                beginning_of_pass_write_index: Some(writes.beginning),
                end_of_pass_write_index: Some(writes.end),
            });
        let pass = self
            .open_encoder(encoder)?
            .begin_compute_pass(&wgpu::ComputePassDescriptor {
                label: None,
                timestamp_writes,
            })
            .forget_lifetime();
        let id = self.keep_work(Work::ComputePass(pass));
        self.note_pass(id, encoder);
        Ok(id)
    }

    #[napi]
    pub fn set_compute_pipeline(&mut self, pass: i32, pipeline: i32) -> Result<()> {
        self.note_pipeline(pass, pipeline);
        let pipeline = self.compute_pipeline(pipeline)?.clone();
        self.compute_pass(pass)?.set_pipeline(&pipeline);
        Ok(())
    }

    #[napi]
    pub fn set_compute_bind_group(&mut self, pass: i32, index: u32, group: i32) -> Result<()> {
        let group = self.bind_group(group)?.clone();
        self.compute_pass(pass)?.set_bind_group(index, &group, &[]);
        Ok(())
    }

    #[napi]
    pub fn dispatch(&mut self, pass: i32, x: u32, y: u32, z: u32) -> Result<()> {
        self.compute_pass(pass)?.dispatch_workgroups(x, y, z);
        Ok(())
    }

    #[napi]
    pub fn dispatch_indirect(&mut self, pass: i32, buffer: i32, offset: u32) -> Result<()> {
        let buffer = self.buffer(buffer)?.clone();
        self.compute_pass(pass)?
            .dispatch_workgroups_indirect(&buffer, offset as u64);
        Ok(())
    }

    #[napi]
    pub fn end_compute(&mut self, pass: i32) {
        self.work.remove(&pass);
    }
}

// ---- Tests ----

#[cfg(test)]
mod tests {
    use super::for_naga;

    #[test]
    fn naga_reads_subgroups_without_their_directive() {
        assert_eq!(for_naga("enable subgroups;\nfn f() {}"), "fn f() {}");
        assert_eq!(for_naga("enable f16, subgroups;"), "enable f16;");
        assert_eq!(for_naga("  enable subgroups , f16;"), "enable f16;");
        assert_eq!(for_naga("enable f16;\nfn f() {}"), "enable f16;\nfn f() {}");
    }

    #[test]
    fn naga_elects_the_lowest_active_invocation() {
        assert_eq!(
            for_naga("if subgroupElect() { x = 1; }"),
            "if (subgroupExclusiveAdd(1u) == 0u) { x = 1; }"
        );
    }
}
