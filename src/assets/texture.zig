//! Material textures on the GPU: an RGBA8 texture plus its view, uploaded from
//! a mip chain the CPU built (`assets/mip_chain.zig`, from a PNG decoded by
//! `assets/decode.zig` — on the background loader's thread or inline) or a
//! solid colour. Creation failures surface through wgpu's device error
//! callback like every other pipeline resource.
//!
//! **Colour space is a property of the slot, not of the file.** Base colour and
//! emissive are authored in sRGB and uploaded as `RGBA8UnormSrgb`, so the
//! hardware decodes them to linear on sample; metallic-roughness, normal and
//! occlusion maps hold *numbers*, not colours, and must be uploaded as plain `RGBA8Unorm` or
//! every value comes back through a gamma curve. The same PNG used in two slots
//! is therefore two GPU textures (`assets/cache.zig` keeps one map per space).
//!
//! A draw binds **one** bind group (group 1) holding every map and the
//! shared sampler; `createMaterialBindGroup` builds it and any slot left null
//! falls back to a 1×1 the pipeline owns (white, or flat (0,0,1) for the normal
//! map).
const std = @import("std");
const wgpu = @import("wgpu");
const mip_chain = @import("mip_chain.zig");
const small_picture = @import("small_picture.zig");
const gltf_material = @import("gltf_material.zig");
const texture_stream = @import("../gpu/texture_stream.zig");

/// How the hardware reads a texture's bytes.
pub const ColorSpace = enum {
    /// Authored colour: decoded to linear on sample (base colour, emissive).
    srgb,
    /// Raw numbers: sampled exactly as stored (metallic-roughness, normals).
    linear,

    pub fn format(self: ColorSpace) wgpu.WGPUTextureFormat {
        return switch (self) {
            .srgb => wgpu.WGPUTextureFormat_RGBA8UnormSrgb,
            .linear => wgpu.WGPUTextureFormat_RGBA8Unorm,
        };
    }

    /// How a mip chain for this space is averaged.
    pub fn encoding(self: ColorSpace) mip_chain.Encoding {
        return switch (self) {
            .srgb => .srgb,
            .linear => .linear,
        };
    }

    /// The space a chain decoded with `value` is uploaded in.
    pub fn fromEncoding(value: mip_chain.Encoding) ColorSpace {
        return switch (value) {
            .srgb => .srgb,
            .linear => .linear,
        };
    }
};

/// Bytes of the 1×1 flat tangent-space normal (+Z), uploaded linearly.
pub const flat_normal_pixel = [4]u8{ 128, 128, 255, 255 };

/// How a material's textures are sampled. Every mesh/particle draw uses
/// `linear`; `Sprite`/`Tilemap` (`docs/RENDERING.md` → "Sprites and
/// tilemaps") can ask for `nearest` to keep pixel art crisp at any scale. The
/// marks an effect leaves lie on floors that are seen almost edge on, where
/// `linear` smears them sideways: `lying` reads such a picture along the slant.
pub const Filter = enum(u8) {
    linear = 0,
    nearest = 1,
    lying = 2,
};

/// How many mip levels a `width` x `height` texture has when the chain is
/// built: down to 1x1 (`assets/mip_chain.zig`).
pub const mipLevelCount = mip_chain.levelCount;

/// The 2x2 box filter a chain is built with, averaged in linear light for
/// colour (`assets/mip_chain.zig`).
pub const downsample = mip_chain.downsample;

pub const Texture = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    /// The picture's size, whichever of its levels are here.
    width: u32,
    height: u32,
    space: ColorSpace,
    /// The picture's levels (1 when no chain was built).
    mip_levels: u32 = 1,
    coding: mip_chain.Coding = .rgba8,
    /// Pictures in it (`fromChains`).
    layers: u32 = 1,
    /// The first level that is here: the larger ones are left out.
    top: u8 = 0,
    /// Where it gets those from, when it can.
    stream: ?*texture_stream.Streamed = null,
    /// `mip_chain.Chain.whole`: the picture's own size, when it is more than a texture's.
    whole: ?[2]u32 = null,
    /// What is in it, for the CPU, where somebody may ask (`AssetCache`). It lets go of it.
    small: ?*small_picture.SmallPicture = null,

    /// The size of the picture itself, which whoever counts its pixels (a tile
    /// of a sheet) goes by. The texture's own, but for one too big to be a texture.
    pub fn pictureSize(self: *const Texture) [2]u32 {
        return self.whole orelse .{ self.width, self.height };
    }

    /// Upload tightly packed RGBA8 pixels (rows top to bottom, `width * height * 4`
    /// bytes) in `space`, level 0 only.
    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, width: u32, height: u32, rgba: []const u8, space: ColorSpace) Texture {
        std.debug.assert(rgba.len == @as(usize, width) * height * 4);
        const texture = createTexture(device, width, height, 1, space, .rgba8);
        writeLevel(queue, texture, 0, width, height, rgba, .rgba8);
        const view = wgpu.wgpuTextureCreateView(texture, null);
        return .{ .texture = texture, .view = view, .width = width, .height = height, .space = space, .mip_levels = 1 };
    }

    /// Upload a chain the CPU already built (`assets/mip_chain.zig` — on the
    /// background loader's thread, or inline for a synchronous load). The
    /// texture is created with `chain.wanted` levels and every built level is
    /// written; a chain cut short by memory leaves the rest zero, exactly as
    /// the chain built here level by level used to.
    pub fn fromChain(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, chain: *const mip_chain.Chain, space: ColorSpace) Texture {
        const texture = createTexture(device, chain.width(), chain.height(), chain.wanted, space, chain.coding);
        for (chain.levels(), 0..) |level, index| writeLevel(queue, texture, @intCast(index), level.width, level.height, level.rgba, chain.coding);
        const view = wgpu.wgpuTextureCreateView(texture, null);
        const largest = chain.largest();
        return .{ .texture = texture, .view = view, .width = largest.width, .height = largest.height, .space = space, .mip_levels = chain.built + chain.skipped, .coding = chain.coding, .top = chain.skipped, .whole = chain.whole };
    }

    /// The larger side of the first level that is here.
    pub fn side(self: *const Texture) u32 {
        return @max(self.width, self.height) >> @intCast(self.top);
    }

    /// What it holds on the GPU, every level.
    pub fn byteCount(self: *const Texture) u64 {
        var total: u64 = 0;
        var width = self.width;
        var height = self.height;
        for (0..self.mip_levels) |level| {
            if (level >= self.top) total += self.coding.bytesFor(width, height);
            width = mip_chain.halved(width);
            height = mip_chain.halved(height);
        }
        return total * self.layers;
    }

    /// The chains as the layers of one array texture (`texture_2d_array`):
    /// all of one size and coding, at least one.
    pub fn fromChains(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, chains: []const mip_chain.Chain, space: ColorSpace) Texture {
        const first = &chains[0];
        const texture = createArray(device, first.width(), first.height(), @intCast(chains.len), first.wanted, space, first.coding);
        for (chains, 0..) |*chain, layer| {
            for (chain.levels(), 0..) |level, index| writeLayer(queue, texture, @intCast(layer), @intCast(index), level.width, level.height, level.rgba, chain.coding);
        }
        return .{ .texture = texture, .view = arrayView(texture, space, first.coding, first.wanted, @intCast(chains.len)), .width = first.width(), .height = first.height(), .space = space, .mip_levels = first.built, .coding = first.coding, .layers = @intCast(chains.len) };
    }

    /// An array of one 1x1 layer of one colour.
    pub fn solidArray(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, rgba: [4]u8, space: ColorSpace) Texture {
        const texture = createArray(device, 1, 1, 1, 1, space, .rgba8);
        writeLayer(queue, texture, 0, 0, 1, 1, &rgba, .rgba8);
        return .{ .texture = texture, .view = arrayView(texture, space, .rgba8, 1, 1), .width = 1, .height = 1, .space = space, .mip_levels = 1 };
    }

    /// A 1x1 texture of one colour.
    pub fn solid(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, rgba: [4]u8, space: ColorSpace) Texture {
        return init(device, queue, 1, 1, &rgba, space);
    }

    pub fn deinit(self: *Texture) void {
        if (self.stream) |streamed| streamed.forget();
        if (self.small) |small| small.release();
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureRelease(self.texture);
        self.* = undefined;
    }
};

/// An empty texture of one layer; `fromChain` and the stream fill it.
pub fn createTexture(device: wgpu.WGPUDevice, width: u32, height: u32, levels: u32, space: ColorSpace, coding: mip_chain.Coding) wgpu.WGPUTexture {
    return createArray(device, width, height, 1, levels, space, coding);
}

fn formatOf(space: ColorSpace, coding: mip_chain.Coding) wgpu.WGPUTextureFormat {
    return switch (coding) {
        .rgba8 => space.format(),
        .bc7 => if (space == .srgb) wgpu.WGPUTextureFormat_BC7RGBAUnormSrgb else wgpu.WGPUTextureFormat_BC7RGBAUnorm,
        .bc5 => wgpu.WGPUTextureFormat_BC5RGUnorm,
        .bc4 => wgpu.WGPUTextureFormat_BC4RUnorm,
    };
}

/// A player photo is one upload, sampled two ways. Materials work in
/// linear light. A screen draws the display bytes exactly as saved.
pub const Photo = struct {
    material: Texture,
    view: wgpu.WGPUTextureView,
    width: u32,
    height: u32,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, frame: @import("../runtime/photo_album.zig").Image) Photo {
        var desc = arrayDescriptor(frame.width, frame.height, 1, 1, .srgb, .rgba8);
        const formats = [_]wgpu.WGPUTextureFormat{wgpu.WGPUTextureFormat_RGBA8Unorm};
        desc.viewFormatCount = formats.len;
        desc.viewFormats = &formats;
        const texture = wgpu.wgpuDeviceCreateTexture(device, &desc);
        writeLevel(queue, texture, 0, frame.width, frame.height, frame.pixels, .rgba8);
        const view = wgpu.wgpuTextureCreateView(texture, &.{
            .nextInChain = null,
            .label = .{ .data = "photo", .length = 5 },
            .format = formats[0],
            .dimension = wgpu.WGPUTextureViewDimension_2D,
            .baseMipLevel = 0,
            .mipLevelCount = 1,
            .baseArrayLayer = 0,
            .arrayLayerCount = 1,
            .aspect = wgpu.WGPUTextureAspect_All,
        });
        return .{
            .material = .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, null), .width = frame.width, .height = frame.height, .space = .srgb },
            .view = view,
            .width = frame.width,
            .height = frame.height,
        };
    }

    pub fn deinit(self: *Photo) void {
        wgpu.wgpuTextureViewRelease(self.view);
        self.material.deinit();
    }
};

/// A view of every layer as an array, which the default view of a one-layer
/// texture is not.
fn arrayView(texture: wgpu.WGPUTexture, space: ColorSpace, coding: mip_chain.Coding, levels: u32, layers: u32) wgpu.WGPUTextureView {
    return wgpu.wgpuTextureCreateView(texture, &.{
        .nextInChain = null,
        .label = .{ .data = "material_layers", .length = 15 },
        .format = formatOf(space, coding),
        .dimension = wgpu.WGPUTextureViewDimension_2DArray,
        .baseMipLevel = 0,
        .mipLevelCount = levels,
        .baseArrayLayer = 0,
        .arrayLayerCount = layers,
        .aspect = wgpu.WGPUTextureAspect_All,
    });
}

fn createArray(device: wgpu.WGPUDevice, width: u32, height: u32, layers: u32, levels: u32, space: ColorSpace, coding: mip_chain.Coding) wgpu.WGPUTexture {
    const desc = arrayDescriptor(width, height, layers, levels, space, coding);
    return wgpu.wgpuDeviceCreateTexture(device, &desc);
}

fn arrayDescriptor(width: u32, height: u32, layers: u32, levels: u32, space: ColorSpace, coding: mip_chain.Coding) wgpu.WGPUTextureDescriptor {
    return .{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "material_map", .length = 12 },
        // A streamed one's levels are copied to the texture that follows it.
        .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopyDst | wgpu.WGPUTextureUsage_CopySrc,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = width, .height = height, .depthOrArrayLayers = layers },
        .format = formatOf(space, coding),
        .mipLevelCount = levels,
        .sampleCount = 1,
        .viewFormatCount = 0,
        .viewFormats = null,
    };
}

fn writeLevel(queue: wgpu.WGPUQueue, texture: wgpu.WGPUTexture, level: u32, width: u32, height: u32, bytes: []const u8, coding: mip_chain.Coding) void {
    writeLayer(queue, texture, 0, level, width, height, bytes, coding);
}

fn writeLayer(queue: wgpu.WGPUQueue, texture: wgpu.WGPUTexture, layer: u32, level: u32, width: u32, height: u32, bytes: []const u8, coding: mip_chain.Coding) void {
    writeRows(queue, texture, layer, level, width, 0, coding.rows(height), bytes, coding);
}

/// Rows `first` up to `end` (of pixels, or of blocks) of one level, whose
/// `bytes` are all of it.
pub fn writeRows(queue: wgpu.WGPUQueue, texture: wgpu.WGPUTexture, layer: u32, level: u32, width: u32, first: usize, end: usize, bytes: []const u8, coding: mip_chain.Coding) void {
    // Blocks are written whole, past the edge of a small level.
    const block: u32 = if (coding.isBlocks()) 4 else 1;
    const row_bytes = coding.rowBytes(width);
    const destination = wgpu.WGPUTexelCopyTextureInfo{
        .texture = texture,
        .mipLevel = level,
        .origin = .{ .x = 0, .y = @intCast(first * block), .z = layer },
        .aspect = wgpu.WGPUTextureAspect_All,
    };
    const layout_info = wgpu.WGPUTexelCopyBufferLayout{ .offset = 0, .bytesPerRow = @intCast(row_bytes), .rowsPerImage = @intCast(end - first) };
    const extent = wgpu.WGPUExtent3D{ .width = std.mem.alignForward(u32, width, block), .height = @intCast((end - first) * block), .depthOrArrayLayers = 1 };
    const part = bytes[first * row_bytes .. end * row_bytes];
    wgpu.wgpuQueueWriteTexture(queue, &destination, part.ptr, part.len, &layout_info, &extent);
}

/// Copy a whole level from one texture to another of the same format.
pub fn copyLevel(encoder: wgpu.WGPUCommandEncoder, from: wgpu.WGPUTexture, from_level: u32, to: wgpu.WGPUTexture, to_level: u32, width: u32, height: u32, coding: mip_chain.Coding) void {
    const block: u32 = if (coding.isBlocks()) 4 else 1;
    const origin = wgpu.WGPUOrigin3D{ .x = 0, .y = 0, .z = 0 };
    const source = wgpu.WGPUTexelCopyTextureInfo{ .texture = from, .mipLevel = from_level, .origin = origin, .aspect = wgpu.WGPUTextureAspect_All };
    const destination = wgpu.WGPUTexelCopyTextureInfo{ .texture = to, .mipLevel = to_level, .origin = origin, .aspect = wgpu.WGPUTextureAspect_All };
    const extent = wgpu.WGPUExtent3D{ .width = std.mem.alignForward(u32, width, block), .height = std.mem.alignForward(u32, height, block), .depthOrArrayLayers = 1 };
    wgpu.wgpuCommandEncoderCopyTextureToTexture(encoder, &source, &destination, &extent);
}

/// The four maps of one material; a null slot binds the matching fallback.
pub const MaterialMaps = struct {
    /// sRGB; multiplied into the instance's base colour.
    base_color: ?*const Texture = null,
    /// Linear, glTF packing: G = roughness, B = metallic.
    metallic_roughness: ?*const Texture = null,
    /// Linear tangent-space normals.
    normal: ?*const Texture = null,
    /// sRGB; multiplied into the instance's emissive radiance.
    emissive: ?*const Texture = null,
    /// sRGB; a toon material's ramp, sampled across `u` by the light value
    /// (docs/RENDERING.md → "Toon shading"). Null: the band function.
    ramp: ?*const Texture = null,
    /// Linear; a face's SDF shadow map (docs/RENDERING.md → "Anime face
    /// shading"). Null: N·L.
    face_shadow: ?*const Texture = null,
    /// Linear; red = how much of the light from around reaches the surface. A
    /// draw whose occlusion is the red channel of `metallic_roughness` leaves
    /// it null (`separateOcclusion`).
    occlusion: ?*const Texture = null,
    /// The maps read by the mesh's second UV layout (docs/ASSETS.md → "glTF
    /// materials").
    second_uv: gltf_material.MapSet = .empty,

    /// How many texture slots the material group has.
    pub const slot_count = 7;

    /// Every map, set or not.
    pub fn slots(self: *const MaterialMaps) [slot_count]?*const Texture {
        return .{ self.base_color, self.metallic_roughness, self.normal, self.emissive, self.ramp, self.face_shadow, self.occlusion };
    }

    /// Whether the occlusion needs its own read. When it is the picture the
    /// metal and roughness are in, read at the same place, it does not, and
    /// the map is dropped.
    pub fn separateOcclusion(self: *MaterialMaps) bool {
        if (self.occlusion == null) return false;
        if (self.occlusion != self.metallic_roughness or self.second_uv.contains(.occlusion) != self.second_uv.contains(.metallic_roughness)) return true;
        self.occlusion = null;
        self.second_uv.remove(.occlusion);
        return false;
    }

    /// `second_uv` as `pbr.wgsl`'s `UV1_*` bits, of the maps there are.
    pub fn secondUvBits(self: *const MaterialMaps) u4 {
        var bits: u4 = 0;
        if (self.metallic_roughness != null and self.second_uv.contains(.metallic_roughness)) bits |= 1;
        if (self.normal != null and self.second_uv.contains(.normal)) bits |= 2;
        if (self.emissive != null and self.second_uv.contains(.emissive)) bits |= 4;
        if (self.occlusion != null and self.second_uv.contains(.occlusion)) bits |= 8;
        return bits;
    }

    /// The views a bind group is built from, fallbacks substituted. The
    /// handles double as the cache key in `assets/cache.zig`, which is why this
    /// is one place and not six call sites.
    pub fn views(self: MaterialMaps, context: MaterialContext) [slot_count]wgpu.WGPUTextureView {
        return .{
            if (self.base_color) |map| map.view else context.white,
            if (self.metallic_roughness) |map| map.view else context.white,
            if (self.normal) |map| map.view else context.flat_normal,
            if (self.emissive) |map| map.view else context.white,
            if (self.ramp) |map| map.view else context.white,
            if (self.face_shadow) |map| map.view else context.white,
            if (self.occlusion) |map| map.view else context.white,
        };
    }
};

/// What every material bind group needs from the pipeline: the group-1 layout,
/// the samplers and the two fallback views.
pub const MaterialContext = struct {
    layout: wgpu.WGPUBindGroupLayout,
    /// Bound when `Filter.linear` is requested (every mesh/particle draw).
    sampler: wgpu.WGPUSampler,
    /// Bound when `Filter.nearest` is requested (pixel-art sprites/tilemaps).
    sampler_nearest: wgpu.WGPUSampler = null,
    /// Bound when `Filter.lying` is requested (the marks effects leave).
    sampler_lying: wgpu.WGPUSampler = null,
    /// 1×1 white — the neutral base colour, metallic-roughness and emissive map.
    white: wgpu.WGPUTextureView,
    /// 1×1 (0, 0, 1) — the neutral tangent-space normal.
    flat_normal: wgpu.WGPUTextureView,

    /// The sampler `filter` selects.
    pub fn samplerFor(self: MaterialContext, filter: Filter) wgpu.WGPUSampler {
        return switch (filter) {
            .linear => self.sampler,
            .nearest => self.sampler_nearest,
            .lying => self.sampler_lying,
        };
    }
};

/// Bindings of the material group, mirrored by `shaders/pbr.wgsl`.
pub const binding_base_color: u32 = 0;
pub const binding_sampler: u32 = 1;
pub const binding_metallic_roughness: u32 = 2;
pub const binding_normal: u32 = 3;
pub const binding_emissive: u32 = 4;
/// A toon material's ramp (Phase 22).
pub const binding_ramp: u32 = 5;
/// A face's SDF shadow map (Phase 22).
pub const binding_face_shadow: u32 = 6;
/// An occlusion map of its own.
pub const binding_occlusion: u32 = 7;

/// Build the group-1 bind group for `views` (in `MaterialMaps.views` order),
/// sampled through `filter`. The caller owns the result and must release it.
pub fn createMaterialBindGroup(device: wgpu.WGPUDevice, context: MaterialContext, views: [MaterialMaps.slot_count]wgpu.WGPUTextureView, filter: Filter) wgpu.WGPUBindGroup {
    const entries = [_]wgpu.WGPUBindGroupEntry{
        textureEntry(binding_base_color, views[0]),
        .{ .nextInChain = null, .binding = binding_sampler, .buffer = null, .offset = 0, .size = 0, .sampler = context.samplerFor(filter), .textureView = null },
        textureEntry(binding_metallic_roughness, views[1]),
        textureEntry(binding_normal, views[2]),
        textureEntry(binding_emissive, views[3]),
        textureEntry(binding_ramp, views[4]),
        textureEntry(binding_face_shadow, views[5]),
        textureEntry(binding_occlusion, views[6]),
    };
    const desc = wgpu.WGPUBindGroupDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "material_bg", .length = 11 },
        .layout = context.layout,
        .entryCount = entries.len,
        .entries = &entries,
    };
    return wgpu.wgpuDeviceCreateBindGroup(device, &desc);
}

fn textureEntry(binding: u32, view: wgpu.WGPUTextureView) wgpu.WGPUBindGroupEntry {
    return .{ .nextInChain = null, .binding = binding, .buffer = null, .offset = 0, .size = 0, .sampler = null, .textureView = view };
}

/// A sampler every material map can be read through: repeat, `filter`
/// (`nearest` for crisp pixel art), and trilinear filtering across whatever mip
/// chain the texture was built with. A texture with one level is unaffected.
pub fn createSampler(device: wgpu.WGPUDevice, filter: Filter) wgpu.WGPUSampler {
    // `WGPUFilterMode_*` are typed `c_int`; the descriptor's fields are the
    // enum's real (`c_uint`) type, and a runtime `switch` result is no longer
    // comptime-known enough for the implicit narrowing that a direct literal
    // gets away with, so cast explicitly (each branch's value is comptime-known
    // and always in range: 1 or 2).
    const mode: c_uint = switch (filter) {
        .linear, .lying => @intCast(wgpu.WGPUFilterMode_Linear),
        .nearest => @intCast(wgpu.WGPUFilterMode_Nearest),
    };
    const label = switch (filter) {
        .linear => "material_sampler",
        .nearest => "material_sampler_nearest",
        .lying => "material_sampler_lying",
    };
    const desc = wgpu.WGPUSamplerDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        .addressModeU = wgpu.WGPUAddressMode_Repeat,
        .addressModeV = wgpu.WGPUAddressMode_Repeat,
        .addressModeW = wgpu.WGPUAddressMode_Repeat,
        .magFilter = mode,
        .minFilter = mode,
        // Trilinear for the smooth sampler: without it a mipped texture pops
        // between levels. Pixel art keeps its hard edges between levels too.
        .mipmapFilter = switch (filter) {
            .linear, .lying => @as(c_uint, @intCast(wgpu.WGPUMipmapFilterMode_Linear)),
            .nearest => @as(c_uint, @intCast(wgpu.WGPUMipmapFilterMode_Nearest)),
        },
        .lodMinClamp = 0.0,
        .lodMaxClamp = 32.0,
        .compare = wgpu.WGPUCompareFunction_Undefined,
        .maxAnisotropy = if (filter == .lying) 8 else 1,
    };
    return wgpu.wgpuDeviceCreateSampler(device, &desc);
}

test {
    _ = @import("texture_tests.zig");
}
