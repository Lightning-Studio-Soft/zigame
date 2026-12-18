/// Render pipeline creation and management.
const std = @import("std");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");

pub const RenderPipeline = struct {
    handle: wgpu.WGPURenderPipeline,
    bind_group_layout: wgpu.WGPUBindGroupLayout,

    /// Create a render pipeline from WGSL shader source.
    pub fn init(
        device: wgpu.WGPUDevice,
        shader_source: []const u8,
        vertex_layouts: []const wgpu.WGPUVertexBufferLayout,
        bind_group_layout_entries: []const wgpu.WGPUBindGroupLayoutEntry,
        color_format: wgpu.WGPUTextureFormat,
        depth_format: wgpu.WGPUTextureFormat,
    ) RenderPipeline {
        // Shader module
        var wgsl = wgpu.WGPUShaderSourceWGSL{
            .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
            .code = wgpu.WGPUStringView{ .data = shader_source.ptr, .length = shader_source.len },
        };
        const shader_desc = wgpu.WGPUShaderModuleDescriptor{
            .nextInChain = @ptrCast(&wgsl),
            .label = wgpu.WGPUStringView{ .data = "shader", .length = 6 },
        };
        const shader = pipeline_share.shaderModule(device, &shader_desc);

        // Bind group layout
        const bgl_desc = wgpu.WGPUBindGroupLayoutDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "bgl", .length = 3 },
            .entryCount = bind_group_layout_entries.len,
            .entries = bind_group_layout_entries.ptr,
        };
        const bind_group_layout = pipeline_share.bindGroupLayout(device, &bgl_desc);

        // Pipeline layout
        const pl_desc = wgpu.WGPUPipelineLayoutDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "layout", .length = 6 },
            .bindGroupLayoutCount = 1,
            .bindGroupLayouts = &bind_group_layout,
        };
        const pipeline_layout = pipeline_share.pipelineLayout(device, &pl_desc);

        // Depth stencil state
        var depth_stencil: wgpu.WGPUDepthStencilState = undefined;
        const has_depth = depth_format != wgpu.WGPUTextureFormat_Undefined;
        if (has_depth) {
            depth_stencil = std.mem.zeroes(wgpu.WGPUDepthStencilState);
            depth_stencil.format = depth_format;
            depth_stencil.depthWriteEnabled = @intFromBool(true);
            depth_stencil.depthCompare = wgpu.WGPUCompareFunction_Less;
        }

        // Color target
        const color_target = wgpu.WGPUColorTargetState{
            .nextInChain = null,
            .format = color_format,
            .blend = &wgpu.WGPUBlendState{
                .color = .{
                    .srcFactor = wgpu.WGPUBlendFactor_SrcAlpha,
                    .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha,
                    .operation = wgpu.WGPUBlendOperation_Add,
                },
                .alpha = .{
                    .srcFactor = wgpu.WGPUBlendFactor_One,
                    .dstFactor = wgpu.WGPUBlendFactor_Zero,
                    .operation = wgpu.WGPUBlendOperation_Add,
                },
            },
            .writeMask = wgpu.WGPUColorWriteMask_All,
        };

        const pipeline_desc = wgpu.WGPURenderPipelineDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "pipeline", .length = 8 },
            .layout = pipeline_layout,
            .vertex = .{
                .nextInChain = null,
                .module = shader,
                .entryPoint = wgpu.WGPUStringView{ .data = "vs_main", .length = 7 },
                .constantCount = 0,
                .constants = null,
                .bufferCount = vertex_layouts.len,
                .buffers = vertex_layouts.ptr,
            },
            .primitive = .{
                .nextInChain = null,
                .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
                .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
                .frontFace = wgpu.WGPUFrontFace_CCW,
                .cullMode = wgpu.WGPUCullMode_Back,
                .unclippedDepth = @intFromBool(false),
            },
            .depthStencil = if (has_depth) &depth_stencil else null,
            .multisample = .{
                .nextInChain = null,
                .count = 1,
                .mask = 0xFFFFFFFF,
                .alphaToCoverageEnabled = @intFromBool(false),
            },
            .fragment = &wgpu.WGPUFragmentState{
                .nextInChain = null,
                .module = shader,
                .entryPoint = wgpu.WGPUStringView{ .data = "fs_main", .length = 7 },
                .constantCount = 0,
                .constants = null,
                .targetCount = 1,
                .targets = &color_target,
            },
        };

        const handle = pipeline_share.renderPipeline(device, &pipeline_desc);

        pipeline_share.releaseShaderModule(shader);
        pipeline_share.releasePipelineLayout(pipeline_layout);

        return .{
            .handle = handle,
            .bind_group_layout = bind_group_layout,
        };
    }

    pub fn deinit(self: *RenderPipeline) void {
        pipeline_share.releaseRenderPipeline(self.handle);
        pipeline_share.releaseBindGroupLayout(self.bind_group_layout);
    }
};
