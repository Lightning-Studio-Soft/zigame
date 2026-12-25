//! **The pictures effects are drawn with** (docs/EFFECTS.md -> "Built-in
//! pictures"), all of them in two texture arrays, so one draw can hold sparks,
//! smoke and a project's own leaves: small ones of 256 pixels a side, and
//! large ones of 1024 for sheets of frames. A picture is painted, unpacked or
//! read when an effect first asks for it, and stays.
const std = @import("std");
const wgpu = @import("wgpu");
const buffers = @import("effects_buffers.zig");
const effects_draw = @import("effects_draw.zig");
const submit = @import("submit.zig");
const asset_cache = @import("../assets/cache.zig");
const asset_path = @import("../assets/asset_path.zig");
const mip_chain = @import("../assets/mip_chain.zig");
const detail = @import("../effects/detail.zig");
const Texture = @import("../assets/texture.zig").Texture;
const picture_files = @import("../effects/picture_files.zig");
const resample = @import("../image/resample.zig");
const sprites = @import("../effects/sprites.zig");
const sprite_paint = @import("../effects/sprite_paint.zig");
const definition_mod = @import("../effects/definition.zig");
const six_file = @import("../effects/six_file.zig");
const sheets = @import("../effects/sheets.zig");
const log = @import("../util/log.zig").scoped(.effects);

const Allocator = std.mem.Allocator;

/// `PICTURE_*` of effects_common.wgsl, and where the bits of `Drawn.picture`
/// lie.
pub const large: u32 = 1 << 16;
pub const six: u32 = 2 << 16;
pub const hot: u32 = 4 << 16;
pub const shown: u32 = 8 << 16;
pub const with_normal: u32 = 16 << 16;
pub const plain_heat: u32 = 32 << 16;
pub const fine: u32 = 64 << 16;
pub const coarse: u32 = 128 << 16;
/// What it is on does not face the camera: it is read along its slant, as
/// `texture_mod.Filter.lying` reads a mark.
pub const slanted: u32 = 1 << 11;
/// Where how far the frames of a sheet reach into each other lies (`Cut.reach`).
const reach_shift = 8;

const small_side = sprite_paint.side;
const large_side = picture_files.shown_side;
const file_limit = picture_files.most_bytes;
/// Layers a texture array may have everywhere.
const most_layers = 256;

/// How many frames lie side by side and below each other in a file.
const Cut = struct {
    columns: u32 = 1,
    rows: u32 = 1,

    /// Whether each frame takes whole pixels of the file and of its layer.
    fn isEven(self: Cut, width: u32, height: u32, side: u32) bool {
        return width % self.columns == 0 and height % self.rows == 0 and side % self.columns == 0 and side % self.rows == 0;
    }

    /// The file as large as a layer, whatever its shape. Each frame by itself:
    /// stretched together they would flow into each other at their edges.
    fn stretched(self: Cut, allocator: Allocator, rgba: []const u8, width: u32, height: u32, side: u32, output: resample.Alpha) ![]u8 {
        const alone = self.columns * self.rows == 1 or (width == side and height == side) or !self.isEven(width, height, side);
        if (alone or rgba.len < @as(usize, width) * height * 4) return resample.stretch(allocator, rgba, width, height, side, side, output);
        const from_wide = width / self.columns;
        const from_high = height / self.rows;
        const wide = side / self.columns;
        const high = side / self.rows;
        const out = try allocator.alloc(u8, @as(usize, side) * side * 4);
        errdefer allocator.free(out);
        const frame = try allocator.alloc(u8, @as(usize, from_wide) * from_high * 4);
        defer allocator.free(frame);
        for (0..self.rows) |down| for (0..self.columns) |across| {
            for (0..from_high) |row| {
                const from = ((down * from_high + row) * width + across * from_wide) * 4;
                @memcpy(frame[row * from_wide * 4 ..][0 .. from_wide * 4], rgba[from..][0 .. from_wide * 4]);
            }
            const large_frame = try resample.stretch(allocator, frame, from_wide, from_high, wide, high, output);
            defer allocator.free(large_frame);
            for (0..high) |row| {
                const to = ((down * high + row) * side + across * wide) * 4;
                @memcpy(out[to..][0 .. wide * 4], large_frame[row * wide * 4 ..][0 .. wide * 4]);
            }
        };
        return out;
    }

    /// How many pixels of the layer a frame shines into the next one: 0 where
    /// each ends with a pixel of its own, else a power of two not less than
    /// that, plus one, as the bits of `Drawn.picture`.
    fn reach(self: Cut, width: u32, height: u32, side: u32) u32 {
        if (self.isEven(width, height, side)) return 0;
        const least = @max(@min(width, height), 1);
        var twice: u32 = 0;
        while (least << @intCast(twice) < side and twice < 6) twice += 1;
        return (twice + 1) << reach_shift;
    }
};

/// One texture array that grows.
const Array = struct {
    label: []const u8,
    side: u32,
    levels: u32,
    texture: wgpu.WGPUTexture = null,
    view: wgpu.WGPUTextureView = null,
    layers: u32 = 0,
    used: u32 = 0,
    /// By layer: how many times its picture may be halved and still show all
    /// there is in it.
    spare: [most_layers]u3 = @splat(0),

    fn deinit(self: *Array) void {
        if (self.view) |view| wgpu.wgpuTextureViewRelease(view);
        if (self.texture) |texture| wgpu.wgpuTextureRelease(texture);
        self.view = null;
        self.texture = null;
        self.layers = 0;
    }

    /// Room for `count` layers more; false when there is none to be had.
    fn reserve(self: *Array, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, count: u32) bool {
        if (self.used + count <= self.layers) return true;
        var layers = @max(self.layers, 2);
        while (layers < self.used + count) layers *= 2;
        if (layers > most_layers) return false;
        const made = wgpu.wgpuDeviceCreateTexture(device, &.{
            .nextInChain = null,
            .label = buffers.view(self.label),
            .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopyDst | wgpu.WGPUTextureUsage_CopySrc,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = self.side, .height = self.side, .depthOrArrayLayers = layers },
            .format = wgpu.WGPUTextureFormat_RGBA8Unorm,
            .mipLevelCount = self.levels,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        });
        if (self.texture) |old| {
            const encoder = buffers.newEncoder(device, self.label);
            for (0..self.levels) |level| {
                const side = @max(self.side >> @intCast(level), 1);
                wgpu.wgpuCommandEncoderCopyTextureToTexture(encoder, &place(old, @intCast(level), 0), &place(made, @intCast(level), 0), &.{ .width = side, .height = side, .depthOrArrayLayers = self.used });
            }
            submit.submitEncoder(queue, encoder, self.label);
        }
        self.deinit();
        self.texture = made;
        self.layers = layers;
        self.view = wgpu.wgpuTextureCreateView(made, &.{
            .nextInChain = null,
            .label = buffers.view(self.label),
            .format = wgpu.WGPUTextureFormat_RGBA8Unorm,
            .dimension = wgpu.WGPUTextureViewDimension_2DArray,
            .baseMipLevel = 0,
            .mipLevelCount = self.levels,
            .baseArrayLayer = 0,
            .arrayLayerCount = layers,
            .aspect = wgpu.WGPUTextureAspect_All,
        });
        return true;
    }

    fn place(texture: wgpu.WGPUTexture, level: u32, layer: u32) wgpu.WGPUTexelCopyTextureInfo {
        return .{ .texture = texture, .mipLevel = level, .origin = .{ .x = 0, .y = 0, .z = layer }, .aspect = wgpu.WGPUTextureAspect_All };
    }

    /// Put `rgba` (side by side, four bytes a pixel) and its smaller copies in
    /// layer `layer`, and see how much there is in it. Takes the bytes.
    fn write(self: *Array, allocator: Allocator, queue: wgpu.WGPUQueue, layer: u32, rgba: []u8, encoding: mip_chain.Encoding, told_apart: f32) error{OutOfMemory}!void {
        var chain = try mip_chain.build(allocator, rgba, self.side, self.side, encoding, true);
        defer chain.deinit(allocator);
        self.spare[layer] = detail.spare(&chain, told_apart);
        for (chain.levels()[0..@min(chain.built, self.levels)], 0..) |*level, number| {
            wgpu.wgpuQueueWriteTexture(
                queue,
                &place(self.texture, @intCast(number), layer),
                level.rgba.ptr,
                level.rgba.len,
                &.{ .offset = 0, .bytesPerRow = level.width * 4, .rowsPerImage = level.height },
                &.{ .width = level.width, .height = level.height, .depthOrArrayLayers = 1 },
            );
        }
    }
};

pub const Pictures = struct {
    allocator: Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    small: Array = .{ .label = "effects small pictures", .side = small_side, .levels = 9 },
    // A frame of an eight by eight sheet is still eight pixels a side in the
    // fifth; smaller ones would run into each other.
    large: Array = .{ .label = "effects large pictures", .side = large_side, .levels = 5 },
    /// The first for what faces the camera, the second for what is `slanted`.
    samplers: [2]wgpu.WGPUSampler = @splat(null),
    /// By the picture's name (and its normal map's).
    known: std.StringHashMapUnmanaged(Known) = .empty,
    /// The project the files among them are of (a hash of its folder).
    project: u64 = 0,
    /// Whether the moving pictures are in this program, or in the game.
    carried: bool = sheets.carried,
    /// The built-in pictures a mark on the world is made with, each a texture
    /// of its own: the pass that lays marks reads one at a time.
    marks: [sprites.all.len]?Texture = @splat(null),

    const Known = struct {
        /// What `Drawn.picture` says of it, without its rows and columns.
        bits: u32,
        /// Its layers are its own: null for one that a soft dot stands in for.
        layers: ?Layers = null,
        /// Its file changed since.
        stale: bool = false,
    };

    /// Where a picture is: `count` layers from `first` on.
    const Layers = struct {
        large: bool,
        first: u32,
        count: u32,
    };

    pub fn init(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Pictures {
        return .{ .allocator = allocator, .device = device, .queue = queue };
    }

    /// Give back both arrays: a picture is painted or read again when an
    /// effect asks for it.
    pub fn letGo(self: *Pictures) void {
        self.forget();
        self.small.deinit();
        self.large.deinit();
    }

    pub fn deinit(self: *Pictures) void {
        self.letGo();
        self.known.deinit(self.allocator);
        for (&self.marks) |*mark| if (mark.*) |*texture| texture.deinit();
        for (self.samplers) |sampler| if (sampler != null) wgpu.wgpuSamplerRelease(sampler);
        self.* = undefined;
    }

    fn forget(self: *Pictures) void {
        var names = self.known.keyIterator();
        while (names.next()) |name| self.allocator.free(name.*);
        self.known.clearRetainingCapacity();
        self.small.used = 0;
        self.large.used = 0;
    }

    /// The pictures are those of the project at `root` from now on: another
    /// one's `assets/smoke.png` is another picture.
    pub fn ofProject(self: *Pictures, root: []const u8) void {
        const project = std.hash.Wyhash.hash(0, root);
        if (project == self.project) return;
        self.forget();
        self.project = project;
    }

    /// The file at `path` changed: what is drawn with it reads it again, into
    /// the same layers, so nothing that names them has to know.
    pub fn fileChanged(self: *Pictures, path: []const u8) void {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const key = asset_path.normalize(&buffer, path) orelse return;
        var each = self.known.iterator();
        while (each.next()) |entry| {
            var names = std.mem.splitScalar(u8, entry.key_ptr.*, '|');
            while (names.next()) |name| {
                var other: [asset_path.max_path_len]u8 = undefined;
                const own = asset_path.normalize(&other, name) orelse continue;
                if (std.mem.eql(u8, own, key)) entry.value_ptr.stale = true;
            }
        }
    }

    /// What the draw binds. There is always something in both arrays.
    pub fn views(self: *Pictures) effects_draw.PictureViews {
        _ = self.small.reserve(self.device, self.queue, 1);
        _ = self.large.reserve(self.device, self.queue, 1);
        if (self.samplers[0] == null) {
            var desc = std.mem.zeroes(wgpu.WGPUSamplerDescriptor);
            desc.label = buffers.view("effects pictures");
            desc.addressModeU = wgpu.WGPUAddressMode_ClampToEdge;
            desc.addressModeV = wgpu.WGPUAddressMode_ClampToEdge;
            desc.addressModeW = wgpu.WGPUAddressMode_ClampToEdge;
            desc.magFilter = wgpu.WGPUFilterMode_Linear;
            desc.minFilter = wgpu.WGPUFilterMode_Linear;
            desc.mipmapFilter = wgpu.WGPUMipmapFilterMode_Linear;
            desc.lodMaxClamp = 32;
            for (&self.samplers, [_]u16{ 1, 8 }) |*sampler, slant| {
                desc.maxAnisotropy = slant;
                sampler.* = wgpu.wgpuDeviceCreateSampler(self.device, &desc);
            }
        }
        return .{ .small = self.small.view, .large = self.large.view, .sampler = self.samplers[0], .slanted = self.samplers[1] };
    }

    /// The picture an emitter draws: `Drawn.picture`, rows and columns
    /// included. One that cannot be had is a soft dot, and all of it: it has no
    /// frames, however many the picture would have had.
    pub fn of(self: *Pictures, assets: ?*asset_cache.AssetCache, sprite: []const u8, normal: []const u8, columns: u32, rows: u32) u32 {
        const across, const down = sprites.cutOf(sprite, columns, rows);
        const cut: Cut = .{ .columns = std.math.clamp(across, 1, 16), .rows = std.math.clamp(down, 1, 16) };
        const found = self.find(assets, sprite, normal, if (sprites.isFile(sprite)) cut else .{});
        if (found.layers == null) return found.bits;
        return found.bits | (cut.columns - 1) << 24 | (cut.rows - 1) << 28;
    }

    /// Pixels a side that show all there is in one frame of `picture` (`of`).
    pub fn detailOf(self: *const Pictures, picture: u32) f32 {
        const array = if (picture & large != 0) &self.large else &self.small;
        const side: f32 = @floatFromInt(array.side >> array.spare[picture & (most_layers - 1)]);
        return side / @as(f32, @floatFromInt(@max((picture >> 24) & 15, picture >> 28) + 1));
    }

    /// The picture of a mark that lies on the world; null is a plain square.
    pub fn markOf(self: *Pictures, assets: *asset_cache.AssetCache, sprite: []const u8) ?*const Texture {
        if (sprites.isFile(sprite)) return assets.texture(sprite);
        const index = sprites.indexOf(sprite) orelse return null;
        if (self.marks[index] == null) {
            var painted = sprite_paint.paint(self.allocator, &sprites.all[index], .plain) catch return null;
            defer painted.deinit(self.allocator);
            const pixels = painted.layers[0].?;
            painted.layers[0] = null;
            var chain = mip_chain.build(self.allocator, pixels, painted.side, painted.side, .linear, true) catch return null;
            defer chain.deinit(self.allocator);
            self.marks[index] = .fromChain(self.device, self.queue, &chain, .linear);
        }
        return &self.marks[index].?;
    }

    /// (The same file cut in two ways is two pictures: `stretched`.)
    fn find(self: *Pictures, assets: ?*asset_cache.AssetCache, sprite: []const u8, normal: []const u8, cut: Cut) Known {
        var buffer: [2 * definition_mod.Path.max_len + 8]u8 = undefined;
        const key = std.fmt.bufPrint(&buffer, "{s}|{s}|{d}x{d}", .{ sprite, normal, cut.columns, cut.rows }) catch return .{ .bits = 0 };
        if (self.known.getPtr(key)) |known| {
            if (!known.stale) return known.*;
            known.stale = false;
            known.* = self.make(assets, sprite, normal, cut, known.layers) catch |err| {
                log.warn("the picture {s} changed, and cannot be read: {t}; it stays as it was", .{ sprite, err });
                return known.*;
            };
            return known.*;
        }
        const made: Known = self.make(assets, sprite, normal, cut, null) catch |err| made: {
            log.warn("the picture {s}: {t}; a soft dot stands in for it", .{ sprite, err });
            break :made .{ .bits = if (std.mem.eql(u8, sprite, "soft")) 0 else self.find(assets, "soft", "", .{}).bits };
        };
        const name = self.allocator.dupe(u8, key) catch return made;
        self.known.put(self.allocator, name, made) catch self.allocator.free(name);
        return made;
    }

    /// Read or paint a picture; `over` has its layers when it is there already.
    fn make(self: *Pictures, assets: ?*asset_cache.AssetCache, sprite: []const u8, normal: []const u8, cut: Cut, over: ?Layers) !Known {
        if (!sprites.isFile(sprite)) {
            const facts = sprites.factsOf(sprite) orelse return error.NoSuchPicture;
            if (sheets.indexOf(facts.name)) |index| {
                const sheet = &sheets.all[index];
                if (self.carried) return self.makeSix(sheet.file, .{}, over);
                const cache = assets orelse return error.NoProject;
                const file = cache.readText(self.allocator, sheet.place, file_limit) orelse return error.CannotRead;
                defer self.allocator.free(file);
                return self.makeSix(file, .{}, over);
            }
            var painted = try sprite_paint.paint(self.allocator, facts, .fine);
            defer painted.deinit(self.allocator);
            const array = if (painted.side == small_side) &self.small else &self.large;
            const sided = painted.layers[1] != null;
            return self.put(array, &painted.layers, .linear, (if (sided) six else fine) | if (facts.hot) hot else 0, over);
        }
        const cache = assets orelse return error.NoProject;
        const file = cache.readText(self.allocator, sprite, file_limit) orelse return error.CannotRead;
        defer self.allocator.free(file);
        if (six_file.isSheet(sprite)) return self.makeSix(file, cut, over);
        var image = try picture_files.open(self.allocator, file);
        defer image.deinit(self.allocator);
        const array = if (@max(image.width, image.height) > small_side) &self.large else &self.small;
        // As large as a layer, whatever its shape: its cells and its `aspect`
        // put it right again.
        var layers: [2]?[]u8 = .{ try cut.stretched(self.allocator, image.rgba, image.width, image.height, array.side, .straight), null };
        errdefer for (layers) |layer| if (layer) |bytes| self.allocator.free(bytes);
        if (normal.len > 0) {
            const map_file = cache.readText(self.allocator, normal, file_limit) orelse return error.CannotRead;
            defer self.allocator.free(map_file);
            var map = try picture_files.open(self.allocator, map_file);
            defer map.deinit(self.allocator);
            layers[1] = try cut.stretched(self.allocator, map.rgba, map.width, map.height, array.side, .straight);
        }
        return self.put(array, &layers, .srgb, shown | cut.reach(image.width, image.height, array.side) | if (layers[1] != null) with_normal else 0, over);
    }

    /// A baked sheet (`effects/six_file.zig`), the engine's or the project's.
    fn makeSix(self: *Pictures, file: []const u8, cut: Cut, over: ?Layers) !Known {
        var sheet = try picture_files.openSheet(self.allocator, file);
        defer sheet.deinit(self.allocator);
        const array = if (@max(sheet.width, sheet.height) > small_side) &self.large else &self.small;
        var layers: [2]?[]u8 = .{ null, null };
        errdefer for (layers) |layer| if (layer) |bytes| self.allocator.free(bytes);
        for (&layers, sheet.each) |*layer, part| layer.* = try cut.stretched(self.allocator, part, sheet.width, sheet.height, array.side, .apart);
        return self.put(array, &layers, .linear, six | cut.reach(sheet.width, sheet.height, array.side) | if (sheet.hot) hot else 0, over);
    }

    /// `layers` one after the other in `array`, in the place of `over` when
    /// they fit there. Takes the bytes, and leaves nulls.
    fn put(self: *Pictures, array: *Array, layers: *[2]?[]u8, encoding: mip_chain.Encoding, bits: u32, over: ?Layers) !Known {
        const count: u32 = if (layers[1] != null) 2 else 1;
        const is_large = array == &self.large;
        const place: Layers = if (over != null and over.?.large == is_large and over.?.count >= count) over.? else place: {
            if (!array.reserve(self.device, self.queue, count)) return error.TooManyPictures;
            defer array.used += count;
            break :place .{ .large = is_large, .first = array.used, .count = count };
        };
        for (layers, 0..) |*layer, index| {
            const bytes = layer.* orelse continue;
            layer.* = null;
            try array.write(self.allocator, self.queue, place.first + @as(u32, @intCast(index)), bytes, if (index == 0) encoding else .linear, if (bits & six != 0) detail.told_apart_in_smoke else detail.told_apart);
        }
        // Both layers are of one picture.
        const spare = array.spare[place.first..][0..count];
        spare[0] = std.mem.min(u3, spare);
        return .{ .bits = place.first | bits | if (is_large) large else 0, .layers = place };
    }
};

test {
    _ = @import("effects_pictures_tests.zig");
}
