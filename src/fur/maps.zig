//! The authored pictures stay immutable. Only a tool needs CPU pixels.
const std = @import("std");
const edits = @import("edits.zig");
const Fur = @import("../components/fur.zig").Fur;
const math = @import("../math/vec.zig");
const png = @import("../image/png.zig");
const fur_map = @import("../assets/fur_map.zig");
const asset_path = @import("../assets/asset_path.zig");
const Pixel = edits.Pixel;
const Allocator = std.mem.Allocator;
const Vec = @Vector(4, f32);
pub const defaults = [3]Pixel{ .{ 128, 128, 128, 255 }, .{ 255, 255, 255, 255 }, .{ 0, 0, 0, 0 } };

fn file(alloc: Allocator, root: []const u8, name: []const u8) ![]u8 {
    if (!fur_map.validPath(name)) return error.InvalidPath;
    const path = (try asset_path.joinUnder(alloc, root, name)) orelse return error.InvalidPath;
    defer alloc.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(@import("../util/blocking_io.zig").io(), path, alloc, .limited(fur_map.max_bytes));
    return bytes;
}

pub fn read(alloc: Allocator, root: []const u8, name: []const u8, rgb: bool) !png.Image {
    const bytes = try file(alloc, root, name);
    defer alloc.free(bytes);
    return fur_map.decode(alloc, bytes, rgb);
}

/// The pictures strokes are made with. A brush asks for the same one in every
/// step, so a decoded picture stays until an asset changes or they are too many.
pub const Stencils = struct {
    kept: std.StringHashMapUnmanaged(png.Image) = .empty,
    bytes: usize = 0,
    const most = 64 * 1024 * 1024;

    pub fn get(self: *Stencils, alloc: Allocator, root: []const u8, name: []const u8) !png.Image {
        if (self.kept.get(name)) |image| return image;
        var image = try read(alloc, root, name, true);
        errdefer image.deinit(alloc);
        if (self.bytes + image.rgba.len > most) self.deinit(alloc);
        const key = try alloc.dupe(u8, name);
        errdefer alloc.free(key);
        try self.kept.put(alloc, key, image);
        self.bytes += image.rgba.len;
        return image;
    }

    pub fn deinit(self: *Stencils, alloc: Allocator) void {
        var entries = self.kept.iterator();
        while (entries.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            entry.value_ptr.deinit(alloc);
        }
        self.kept.deinit(alloc);
        self.* = .{};
    }
};

// Disk I/O stays on the thread that asks. Workers only decompress their own immutable
// inputs and never touch the world's allocator.
const Decode = struct {
    bytes: []const u8 = &.{},
    image: anyerror!png.Image = error.Unreadable,
    fn run(batch: *[4]Decode, _: u32, start: usize, end: usize) void {
        for (start..end) |idx| {
            const task = &batch[idx];
            if (task.bytes.len != 0) task.image = if (idx == 3) fur_map.decodeRegions(std.heap.page_allocator, task.bytes) else fur_map.decode(std.heap.page_allocator, task.bytes, idx == 1);
        }
    }
    fn deinit(self: *Decode) void {
        if (self.bytes.len > 0) std.heap.page_allocator.free(self.bytes);
        if (self.image) |im| {
            var owned = im;
            owned.deinit(std.heap.page_allocator);
        } else |_| {}
    }
};

pub const Maps = struct {
    width: u32,
    height: u32,
    pixels: [3][]Pixel,
    original: []u8,
    stamp: []u8,
    regions: ?[]const u8 = null,
    stroke: u8 = 0,

    /// All allocations belong to the animal arena.
    pub fn init(alloc: Allocator, root: []const u8, coat: *const Fur, patch: ?*const edits.Patch) !Maps {
        var size: ?[2]u32 = null;
        var pixels: [3][]Pixel = @splat(&.{});
        var batch: [4]Decode = @splat(.{});
        defer for (&batch) |*task| task.deinit();
        var count_files: u32 = 0;
        for ([_][]const u8{ coat.shapeMap(), coat.colorMap(), coat.stateMap(), coat.regionMap() }, 0..) |path, idx| {
            if (path.len == 0) continue;
            batch[idx].bytes = try file(std.heap.page_allocator, root, path);
            if (batch[idx].bytes.len == 0) return error.Unreadable;
            count_files += 1;
        }
        const slots: u32 = if (coat.region_map_len == 0) 3 else 4;
        if (count_files > 1) {
            var pool = try @import("../util/jobs.zig").Pool.init(alloc, @import("../util/blocking_io.zig").io(), count_files);
            defer pool.deinit();
            pool.run(slots, slots, &batch, Decode.run);
        } else Decode.run(&batch, 0, 0, slots);
        var regions: ?[]const u8 = null;
        for (&batch, 0..) |*task, idx| {
            if (task.bytes.len == 0) continue;
            const im = try task.image;
            if (size) |known| if (im.width != known[0] or im.height != known[1]) return error.DifferentDimensions;
            size = .{ im.width, im.height };
            const data = std.mem.bytesAsSlice(Pixel, im.rgba);
            if (idx == 3) {
                const labels = try alloc.alloc(u8, data.len);
                for (labels, data) |*label, pixel| label.* = pixel[0];
                regions = labels;
            } else pixels[idx] = try alloc.dupe(Pixel, data);
        }
        const width, const height = size orelse if (patch) |saved| [2]u32{ saved.width, saved.height } else [2]u32{ 512, 512 };
        const count = width * height;
        for (&pixels, defaults) |*plane, blank| if (plane.len == 0) {
            plane.* = try alloc.alloc(Pixel, count);
            @memset(plane.*, blank);
        };
        const original = try alloc.alloc(u8, count);
        for (original, pixels[0]) |*length, shape| length.* = shape[3];
        const stamp = try alloc.alloc(u8, count);
        @memset(stamp, 0);
        if (patch) |saved| {
            if (saved.width != width or saved.height != height) return error.DifferentDimensions;
        }
        return .{ .width = width, .height = height, .pixels = pixels, .original = original, .stamp = stamp, .regions = regions };
    }

    /// Nearest root texel. The end of the UV interval belongs to the last texel.
    pub fn region(self: *const Maps, uv: Vec) u8 {
        const labels = self.regions orelse return 0;
        const col = bound(uv[0] * float(self.width), self.width - 1) orelse return 0;
        const row = bound(uv[1] * float(self.height), self.height - 1) orelse return 0;
        return labels[row * self.width + col];
    }

    pub fn sample(self: *const Maps, uv: Vec) Vec {
        return self.bilinear(0, uv);
    }

    /// How much of its fluff the hair there has lost: `fur_heavy` in shaders/fur.wgsl.
    pub fn heavy(self: *const Maps, uv: Vec) f32 {
        return weight(self.state(uv));
    }

    /// The same of a `state`.
    pub fn weight(there: Vec) f32 {
        return @max(math.smoothstep(0, 0.6, there[0]), 0.45 * there[1]);
    }

    /// Wetness, dirt and smoothness of the hair rooted there.
    pub fn state(self: *const Maps, uv: Vec) Vec {
        return self.bilinear(2, uv);
    }

    fn bilinear(self: *const Maps, map: usize, uv: Vec) Vec {
        const sx = uv[0] * float(self.width) - 0.5;
        const sy = uv[1] * float(self.height) - 0.5;
        const left = @floor(sx);
        const top = @floor(sy);
        // A projection can overflow even when its inputs are finite. Use the
        // missing map's value instead of blending with an invalid fraction.
        const x0 = wrap(left, self.width) orelse return unpack(defaults[map]);
        const x1 = wrap(left + 1, self.width) orelse return unpack(defaults[map]);
        const y0 = (wrap(top, self.height) orelse return unpack(defaults[map])) * self.width;
        const y1 = (wrap(top + 1, self.height) orelse return unpack(defaults[map])) * self.width;
        const dx: Vec = @splat(sx - left);
        const dy: Vec = @splat(sy - top);
        const pixels = self.pixels[map];
        const first = unpack(pixels[y0 + x0]);
        const second = unpack(pixels[y1 + x0]);
        const upper = first + (unpack(pixels[y0 + x1]) - first) * dx;
        const lower = second + (unpack(pixels[y1 + x1]) - second) * dx;
        return upper + (lower - upper) * dy;
    }
};
fn wrap(value: f32, size: u32) ?u32 {
    if (!std.math.isFinite(value)) return null;
    return if (value < 0) size - 1 else if (value >= float(size)) 0 else @intFromFloat(value);
}
/// An inclusive image or grid bound. A non-finite coordinate has no cell.
pub fn bound(value: f32, limit: u32) ?u32 {
    if (!std.math.isFinite(value)) return null;
    return if (value <= 0) 0 else if (value >= float(limit)) limit else @intFromFloat(value);
}
pub fn float(value: anytype) f32 {
    return @floatFromInt(value);
}
pub fn unpack(pixel: Pixel) Vec {
    return @as(Vec, @floatFromInt(@as(@Vector(4, u8), pixel))) * @as(Vec, @splat(1.0 / 255.0));
}
pub fn byte(value: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
}
