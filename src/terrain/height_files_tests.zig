//! Height maps off a disk: a PNG and a raw file of the same ground read alike,
//! tiles join with and without a shared edge, and every file that cannot be a
//! map is named with its reason.
const std = @import("std");
const height_files = @import("height_files.zig");
const height_map = @import("height_map.zig");
const landscape = @import("landscape.zig");
const png_gray = @import("../image/png_gray.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;

/// A project folder with an `assets/` to write maps into.
const Folder = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    report: height_files.Report = .{},

    fn init() !Folder {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "assets/land");
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        return .{ .tmp = tmp, .root = try allocator.dupe(u8, buffer[0..length]) };
    }

    fn deinit(self: *Folder) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn write(self: *Folder, path: []const u8, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    }

    /// `samples` as little-endian bytes, the `.r16` way.
    fn writeRaw(self: *Folder, path: []const u8, samples: []const u16) !void {
        const bytes = try allocator.alloc(u8, samples.len * 2);
        defer allocator.free(bytes);
        for (samples, 0..) |sample, index| std.mem.writeInt(u16, bytes[index * 2 ..][0..2], sample, .little);
        try self.write(path, bytes);
    }

    fn load(self: *Folder, spec: []const u8) height_files.Error!height_map.HeightMap {
        self.report = .{};
        return height_files.load(allocator, .{ .io = std.testing.io, .root = self.root }, spec, &self.report);
    }

    fn expectRefused(self: *Folder, spec: []const u8, why: []const u8) !void {
        if (self.load(spec)) |loaded| {
            var map = loaded;
            map.deinit();
            return error.TestExpectedRefusal;
        } else |err| try expectEqual(error.Refused, err);
        if (std.mem.indexOf(u8, self.report.problem(), why) == null) {
            std.debug.print("expected '{s}' in: {s}\n", .{ why, self.report.problem() });
            return error.TestUnexpectedResult;
        }
    }

    /// Cut `tiles` x `tiles` tiles out of `whole`, `overlap` samples shared.
    fn cut(self: *Folder, whole: []const u16, side: u32, tiles: u32, tile: u32, overlap: u32, first: u32) !void {
        const one = try allocator.alloc(u16, tile * tile);
        defer allocator.free(one);
        for (0..tiles) |row| for (0..tiles) |column| {
            for (0..tile) |line| {
                const from = (row * (tile - overlap) + line) * side + column * (tile - overlap);
                @memcpy(one[line * tile ..][0..tile], whole[from..][0..tile]);
            }
            var name: [64]u8 = undefined;
            try self.writeRaw(try std.fmt.bufPrint(&name, "assets/land/t_{d}_{d}.r16", .{ column + first, row + first }), one);
        };
    }
};

test "height_files: a 16-bit PNG and a raw file of one landscape are the same map" {
    var folder = try Folder.init();
    defer folder.deinit();
    const side = 65;
    const ground = try landscape.samples(allocator, side, .{});
    defer allocator.free(ground);
    const picture = try png_gray.encode(allocator, side, side, ground);
    defer allocator.free(picture);
    try folder.write("assets/land.png", picture);
    try folder.writeRaw("assets/land.r16", ground);

    var from_png = try folder.load("assets/land.png");
    defer from_png.deinit();
    try expectEqual(@as(usize, 0), folder.report.warning().len);
    // As every asset path: `assets/` may be left out.
    var from_raw = try folder.load("land.r16");
    defer from_raw.deinit();
    try expectEqual(@as(u32, side), from_png.side);
    try expectEqualSlices(u16, ground, from_png.samples);
    try expectEqualSlices(u16, ground, from_raw.samples);
}

test "height_files: an 8-bit PNG loads and says its steps will show" {
    var folder = try Folder.init();
    defer folder.deinit();
    // 2 x 2, 8 bits: written by hand, a stored deflate block.
    const raw = [_]u8{ 0, 10, 20, 0, 30, 40 };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const png = @import("../image/png.zig");
    try out.writer.writeAll(&png.signature);
    try png.writeChunk(&out.writer, "IHDR", &.{ 0, 0, 0, 2, 0, 0, 0, 2, 8, 0, 0, 0, 0 });
    var stream: [2 + 5 + raw.len + 4]u8 = undefined;
    stream[0..7].* = .{ 0x78, 0x01, 1, raw.len, 0, 255 - raw.len, 255 };
    stream[7..][0..raw.len].* = raw;
    std.mem.writeInt(u32, stream[7 + raw.len ..][0..4], std.hash.Adler32.hash(&raw), .big);
    try png.writeChunk(&out.writer, "IDAT", &stream);
    try png.writeChunk(&out.writer, "IEND", &.{});
    try folder.write("assets/low.png", out.written());
    var map = try folder.load("assets/low.png");
    defer map.deinit();
    try expectEqualSlices(u16, &.{ 10 * 257, 20 * 257, 30 * 257, 40 * 257 }, map.samples);
    try expect(std.mem.indexOf(u8, folder.report.warning(), "8 bits") != null);
}

test "height_files: tiles that repeat their edge are joined on it, counted from 0 or from 1" {
    const side = 65;
    const ground = try landscape.samples(allocator, side, .{});
    defer allocator.free(ground);
    // Four tiles of 33 sharing an edge, then nine of 9 cut from a smaller
    // square: the second size repeats its edges without being told to.
    for ([_]u32{ 0, 1 }) |first| {
        var folder = try Folder.init();
        defer folder.deinit();
        try folder.cut(ground, side, 2, 33, 1, first);
        var map = try folder.load("assets/land/t_{x}_{y}.r16");
        defer map.deinit();
        try expectEqual(@as(u32, side), map.side);
        try expectEqualSlices(u16, ground, map.samples);
        try expectEqual(@as(usize, 0), folder.report.warning().len);
    }
    var folder = try Folder.init();
    defer folder.deinit();
    try folder.cut(ground, side, 3, 11, 1, 0);
    var map = try folder.load("assets/land/t_{x}_{y}.r16");
    defer map.deinit();
    try expectEqual(@as(u32, 31), map.side);
    for (0..31) |row| try expectEqualSlices(u16, ground[row * side ..][0..31], map.samples[row * 31 ..][0..31]);
}

test "height_files: tiles that share no edge lie side by side, every sample its own" {
    const side = 64;
    const ground = try landscape.samples(allocator, side, .{});
    defer allocator.free(ground);
    var folder = try Folder.init();
    defer folder.deinit();
    try folder.cut(ground, side, 4, 16, 0, 0);
    var map = try folder.load("assets/land/t_{x}_{y}.r16");
    defer map.deinit();
    try expectEqual(@as(u32, side), map.side);
    try expectEqualSlices(u16, ground, map.samples);
}

test "height_files: an edge two tiles disagree on is the middle of both, and says so" {
    var folder = try Folder.init();
    defer folder.deinit();
    const low: [9]u16 = @splat(100);
    const high: [9]u16 = @splat(300);
    try folder.writeRaw("assets/land/t_0_0.r16", &low);
    try folder.writeRaw("assets/land/t_1_0.r16", &high);
    try folder.writeRaw("assets/land/t_0_1.r16", &low);
    try folder.writeRaw("assets/land/t_1_1.r16", &high);
    var map = try folder.load("assets/land/t_{x}_{y}.r16");
    defer map.deinit();
    try expectEqual(@as(u32, 5), map.side);
    for (0..5) |row| try expectEqualSlices(u16, &.{ 100, 100, 200, 300, 300 }, map.samples[row * 5 ..][0..5]);
    try expect(std.mem.indexOf(u8, folder.report.warning(), "by up to 200") != null);
}

test "height_files: what is no height map is refused by name and reason" {
    var folder = try Folder.init();
    defer folder.deinit();
    try folder.expectRefused("assets/none.r16", "is not there");
    try folder.expectRefused("../secret.r16", "outside the project");
    try folder.expectRefused("assets/ground.jpg", "neither");
    try folder.expectRefused("assets/land/t_{x}.r16", "needs both {x} and {y}");
    try folder.expectRefused("assets/land/t_{x}_{y}.r16", "no tile 0 and no tile 1");
    try folder.write("assets/odd.r16", "abc");
    try folder.expectRefused("assets/odd.r16", "3 bytes");
    try folder.write("assets/oblong.r16", &@as([24]u8, @splat(0)));
    try folder.expectRefused("assets/oblong.r16", "no square");
    try folder.write("assets/text.png", "a height map, honest");
    try folder.expectRefused("assets/text.png", "not a PNG");

    const png = @import("../image/png.zig");
    const colour = try png.encodeRgba(allocator, 2, 2, &@as([16]u8, @splat(9)));
    defer allocator.free(colour);
    try folder.write("assets/colour.png", colour);
    try folder.expectRefused("assets/colour.png", "must be grey");
    const oblong = try png_gray.encode(allocator, 3, 2, &@as([6]u16, @splat(9)));
    defer allocator.free(oblong);
    try folder.write("assets/oblong.png", oblong);
    try folder.expectRefused("assets/oblong.png", "3 x 2");
    const cut_short = try png_gray.encode(allocator, 40, 40, &@as([1600]u16, @splat(9)));
    defer allocator.free(cut_short);
    cut_short[60] ^= 0xff;
    try folder.write("assets/damaged.png", cut_short);
    try folder.expectRefused("assets/damaged.png", "damaged");

    // A set with a hole, one of two sizes and one that is not square.
    const four: [4]u16 = @splat(1);
    const nine: [9]u16 = @splat(1);
    try folder.writeRaw("assets/land/t_0_0.r16", &nine);
    try folder.writeRaw("assets/land/t_1_0.r16", &nine);
    try folder.writeRaw("assets/land/t_0_1.r16", &nine);
    try folder.expectRefused("assets/land/t_{x}_{y}.r16", "t_1_1.r16' is not there");
    try folder.writeRaw("assets/land/t_1_1.r16", &four);
    try folder.expectRefused("assets/land/t_{x}_{y}.r16", "2 samples a side and the others are 3");
    try folder.writeRaw("assets/land/t_1_1.r16", &nine);
    try folder.writeRaw("assets/land/t_0_2.r16", &nine);
    try folder.expectRefused("assets/land/t_{x}_{y}.r16", "must be square");
}

test "height_files: a changed file is known for a part of the map it belongs to" {
    const couldName = height_files.couldName;
    try std.testing.expect(couldName("assets/land.r16", "assets/land.r16"));
    try std.testing.expect(!couldName("assets/land.r16", "assets/land.png"));
    const tiles = "assets/land/tile_{x}_{y}.r16";
    try std.testing.expect(couldName(tiles, "assets/land/tile_0_0.r16"));
    try std.testing.expect(couldName(tiles, "assets/land/tile_12_7.r16"));
    for ([_][]const u8{ "assets/land/tile_0_.r16", "assets/land/tile_0_0.png", "assets/land/tile_0_0.r16.tmp", "assets/other/tile_0_0.r16", "assets/land/tile_", "" }) |other| {
        try std.testing.expect(!couldName(tiles, other));
    }
    try std.testing.expect(couldName("assets/{y}.png", "assets/3.png"));
    try std.testing.expect(!couldName("assets/{z}.png", "assets/3.png"));
}
