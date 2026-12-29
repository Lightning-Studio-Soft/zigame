//! **Height maps from files** (docs/RENDERING.md → "Height maps"): what a
//! `Terrain.heightmap` names, checked and read.
//!
//! - a 16-bit grey **PNG** (an 8-bit one works, with a warning: its 256 steps
//!   show as terraces);
//! - a raw **`.r16`** (or `.raw`): nothing but little-endian 16-bit samples,
//!   rows from -Z, so its side is the root of its length;
//! - a **tiled set** of either: `assets/land/tile_{x}_{y}.r16` names one square
//!   of equal square tiles, `{x}` counting along +X and `{y}` along +Z, from 0
//!   or from 1. Tiles that repeat their neighbour's edge are joined on it (and
//!   an edge the two do not agree on is the middle of both, so nothing gapes);
//!   tiles that do not are laid side by side.
//!
//! A stranger's file: the path stays in the project (`asset_path.joinUnder`),
//! and every size is read off the file and held to `max_side` before anything
//! is allocated for it. Fuzzed (`fuzz/targets/height_map.zig`).
const std = @import("std");
const height_map = @import("height_map.zig");
const asset_path = @import("../assets/asset_path.zig");
const png_gray = @import("../image/png_gray.zig");

const Allocator = std.mem.Allocator;
const HeightMap = height_map.HeightMap;
const max_side = height_map.max_side;

/// Most tiles along each side of a set.
pub const max_tiles: u32 = 128;
/// Longest `Terrain.heightmap`, with its tile numbers written in.
const max_path = asset_path.max_path_len + 16;
/// The largest PNG read: a map nothing could compress, and its chunks.
const max_png_bytes: u64 = @as(u64, max_side) * max_side * 2 + (32 << 20);

/// Where a project's files are, and the `Io` to read them with (a worker
/// thread brings its own).
pub const Files = struct {
    io: std.Io,
    root: []const u8,
};

/// What is wrong with a height map, in words a person can act on.
pub const Report = struct {
    buffer: [512]u8 = undefined,
    len: usize = 0,
    /// The map loads, and something about it will be seen.
    warning_buffer: [512]u8 = undefined,
    warning_len: usize = 0,

    /// Why it does not load ("" when it does).
    pub fn problem(self: *const Report) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn warning(self: *const Report) []const u8 {
        return self.warning_buffer[0..self.warning_len];
    }

    fn refuse(self: *Report, comptime format: []const u8, args: anytype) error{Refused} {
        const text = std.fmt.bufPrint(&self.buffer, format, args) catch self.buffer[0..];
        self.len = text.len;
        return error.Refused;
    }

    fn warn(self: *Report, comptime format: []const u8, args: anytype) void {
        if (self.warning_len > 0) return;
        const text = std.fmt.bufPrint(&self.warning_buffer, format, args) catch self.warning_buffer[0..];
        self.warning_len = text.len;
    }
};

pub const Error = error{ OutOfMemory, Refused };

pub const Kind = enum {
    png,
    raw,

    /// By extension, whatever its case; null for a file that is no height map.
    pub fn of(path: []const u8) ?Kind {
        const extension = std.fs.path.extension(path);
        if (std.ascii.eqlIgnoreCase(extension, ".png")) return .png;
        if (std.ascii.eqlIgnoreCase(extension, ".r16") or std.ascii.eqlIgnoreCase(extension, ".raw")) return .raw;
        return null;
    }
};

/// What a `heightmap` names, from its files' names, lengths and headers alone.
pub const Plan = struct {
    kind: Kind,
    /// The normalised path, with `{x}` and `{y}` still in a tiled set's.
    path_buffer: [asset_path.max_path_len]u8,
    path_len: usize,
    /// Tiles along each side: 1 for a single file.
    tiles: u32,
    /// What the first tile is called: 0 or 1.
    first: u32,
    /// Samples along each side of a tile.
    tile_side: u32,

    pub fn path(self: *const Plan) []const u8 {
        return self.path_buffer[0..self.path_len];
    }

    /// Samples along each side of the whole map. Tiles that are not 2^n + 1 wide
    /// and still repeat their neighbour's edge make it a sample a tile less, which
    /// only their samples tell.
    pub fn side(self: *const Plan) u32 {
        return if (sharesEdges(self.tile_side)) self.tiles * (self.tile_side - 1) + 1 else self.tiles * self.tile_side;
    }

    /// Whether `changed` (a project path) is one of its files.
    pub fn names(self: *const Plan, changed: []const u8) bool {
        var buffer: [max_path]u8 = undefined;
        for (0..self.tiles) |row| for (0..self.tiles) |column| {
            if (std.mem.eql(u8, self.tilePath(&buffer, @intCast(column), @intCast(row)), changed)) return true;
        };
        return false;
    }

    fn tilePath(self: *const Plan, buffer: *[max_path]u8, column: u32, row: u32) []const u8 {
        return fillPattern(buffer, self.path(), column + self.first, row + self.first);
    }
};

/// Whether `spec` is a pattern for a tiled set.
pub fn isTiled(spec: []const u8) bool {
    return std.mem.indexOf(u8, spec, "{x}") != null or std.mem.indexOf(u8, spec, "{y}") != null;
}

/// Whether a file that changed (`changed`, a project path) may be part of what
/// `spec` names: the file itself, or any one a tiled set's pattern fits.
pub fn couldName(spec: []const u8, changed: []const u8) bool {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    var rest = asset_path.normalize(&buffer, spec) orelse return false;
    var left = changed;
    while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
        if (!std.mem.startsWith(u8, left, rest[0..open])) return false;
        if (!std.mem.startsWith(u8, rest[open..], "{x}") and !std.mem.startsWith(u8, rest[open..], "{y}")) break;
        left = left[open..];
        rest = rest[open + 3 ..];
        var digits: usize = 0;
        while (digits < left.len and std.ascii.isDigit(left[digits])) digits += 1;
        if (digits == 0) return false;
        left = left[digits..];
    }
    return std.mem.eql(u8, rest, left);
}

fn fillPattern(buffer: *[max_path]u8, pattern: []const u8, x: u32, y: u32) []const u8 {
    var length: usize = 0;
    var rest = pattern;
    while (rest.len > 0) {
        const number: ?u32 = if (std.mem.startsWith(u8, rest, "{x}")) x else if (std.mem.startsWith(u8, rest, "{y}")) y else null;
        if (number) |value| {
            length += (std.fmt.bufPrint(buffer[length..], "{d}", .{value}) catch return buffer[0..length]).len;
            rest = rest[3..];
        } else {
            if (length == buffer.len) break;
            buffer[length] = rest[0];
            length += 1;
            rest = rest[1..];
        }
    }
    return buffer[0..length];
}

/// Look at what `spec` names without reading its samples: what `zigame check`
/// asks, and the first half of `load`.
pub fn inspect(allocator: Allocator, files: Files, spec: []const u8, report: *Report) Error!Plan {
    var plan = Plan{ .kind = .raw, .path_buffer = undefined, .path_len = 0, .tiles = 1, .first = 0, .tile_side = 0 };
    const normal = asset_path.normalize(&plan.path_buffer, spec) orelse return report.refuse("a height map's path is at most {d} characters", .{asset_path.max_path_len});
    plan.path_len = normal.len;
    if (asset_path.escapesProject(normal)) return report.refuse("the height map '{s}' is outside the project", .{spec});
    plan.kind = Kind.of(normal) orelse return report.refuse("the height map '{s}' is neither a 16-bit grey .png nor a .r16", .{spec});
    var buffer: [max_path]u8 = undefined;
    if (isTiled(normal)) {
        if (std.mem.indexOf(u8, normal, "{x}") == null or std.mem.indexOf(u8, normal, "{y}") == null) {
            return report.refuse("the tiled height map '{s}' needs both {{x}} and {{y}}", .{spec});
        }
        if (try lengthOf(allocator, files, plan.tilePath(&buffer, 0, 0)) == null) plan.first = 1;
        if (try lengthOf(allocator, files, plan.tilePath(&buffer, 0, 0)) == null) {
            return report.refuse("the tiled height map '{s}' has no tile 0 and no tile 1", .{spec});
        }
        while (plan.tiles < max_tiles and try lengthOf(allocator, files, plan.tilePath(&buffer, plan.tiles, 0)) != null) plan.tiles += 1;
    }
    for (0..plan.tiles) |row| for (0..plan.tiles) |column| {
        const file = plan.tilePath(&buffer, @intCast(column), @intCast(row));
        const side = try sideOf(allocator, files, plan.kind, file, report);
        if (plan.tile_side == 0) plan.tile_side = side;
        if (side != plan.tile_side) return report.refuse("the height map tile '{s}' is {d} samples a side and the others are {d}", .{ file, side, plan.tile_side });
    };
    // A set's tiles past the square nobody asked for would be left out quietly.
    if (plan.tiles > 1 or isTiled(normal)) {
        if (try lengthOf(allocator, files, plan.tilePath(&buffer, 0, plan.tiles)) != null) {
            return report.refuse("the tiled height map '{s}' has {d} tiles along x and more along y: it must be square", .{ spec, plan.tiles });
        }
    }
    if (plan.side() > max_side) {
        return report.refuse("the height map '{s}' is {d} samples a side; the most is {d}", .{ spec, plan.side(), max_side });
    }
    return plan;
}

/// A tile of 2^n + 1 samples is made to repeat its neighbour's edge.
fn sharesEdges(tile_side: u32) bool {
    return tile_side > 2 and std.math.isPowerOfTwo(tile_side - 1);
}

fn fullPath(allocator: Allocator, files: Files, rel: []const u8) error{OutOfMemory}![]u8 {
    // `inspect` refused a path that leaves the project before any is joined.
    return (try asset_path.joinUnder(allocator, files.root, rel)) orelse allocator.dupe(u8, files.root);
}

/// A file's bytes, or null when there is no such file.
fn lengthOf(allocator: Allocator, files: Files, rel: []const u8) error{OutOfMemory}!?u64 {
    const path = try fullPath(allocator, files, rel);
    defer allocator.free(path);
    const info = std.Io.Dir.cwd().statFile(files.io, path, .{}) catch return null;
    return if (info.kind == .file) info.size else null;
}

fn sideOf(allocator: Allocator, files: Files, kind: Kind, rel: []const u8, report: *Report) Error!u32 {
    const bytes = try lengthOf(allocator, files, rel) orelse return report.refuse("the height map '{s}' is not there", .{rel});
    switch (kind) {
        .raw => return sideOfRaw(bytes) orelse
            report.refuse("the height map '{s}' is {d} bytes, which is no square of 16-bit samples of at most {d} a side", .{ rel, bytes, max_side }),
        .png => {
            var head: [33]u8 = undefined;
            const path = try fullPath(allocator, files, rel);
            defer allocator.free(path);
            const file = std.Io.Dir.cwd().openFile(files.io, path, .{}) catch return report.refuse("the height map '{s}' cannot be read", .{rel});
            defer file.close(files.io);
            const got = file.readPositionalAll(files.io, &head, 0) catch 0;
            const picture = png_gray.header(head[0..got]) catch |err| return refusePng(report, rel, err);
            if (picture.width != picture.height) return report.refuse("the height map '{s}' is {d} x {d}; it must be square", .{ rel, picture.width, picture.height });
            if (picture.width < 2 or picture.width > max_side) return report.refuse("the height map '{s}' is {d} samples a side; 2 to {d} can be used", .{ rel, picture.width, max_side });
            if (picture.bits == 8) report.warn("the height map '{s}' has 8 bits a sample: its 256 steps show as terraces; save it as a 16-bit grey PNG", .{rel});
            return picture.width;
        },
    }
}

/// The side of a raw square of `bytes` bytes, or null when there is none.
pub fn sideOfRaw(bytes: u64) ?u32 {
    if (bytes % 2 != 0 or bytes > @as(u64, max_side) * max_side * 2) return null;
    const count = bytes / 2;
    const side: u32 = std.math.sqrt(count);
    return if (side >= 2 and @as(u64, side) * side == count) side else null;
}

fn refusePng(report: *Report, rel: []const u8, err: anyerror) error{Refused} {
    return switch (err) {
        error.NotGray => report.refuse("the height map '{s}' is a colour picture; it must be grey, 16 bits a sample", .{rel}),
        error.NotPng => report.refuse("the height map '{s}' is not a PNG", .{rel}),
        error.Unsupported => report.refuse("the height map '{s}' must be a grey PNG of 16 bits a sample, not interlaced", .{rel}),
        error.TooLarge => report.refuse("the height map '{s}' says it is larger than its file could hold", .{rel}),
        else => report.refuse("the height map '{s}' is damaged ({s})", .{ rel, @errorName(err) }),
    };
}

/// Read what `spec` names. The map is the caller's (`HeightMap.deinit`);
/// `error.Refused` leaves the reason in `report`.
pub fn load(allocator: Allocator, files: Files, spec: []const u8, report: *Report) Error!HeightMap {
    const plan = try inspect(allocator, files, spec, report);
    return loadPlan(allocator, files, &plan, 1, report);
}

/// Read the files of a plan `inspect` made, its ground curving between the
/// samples in `curve` quads each (`Terrain.curve`).
pub fn loadPlan(allocator: Allocator, files: Files, plan: *const Plan, curve: u32, report: *Report) Error!HeightMap {
    var buffer: [max_path]u8 = undefined;
    if (plan.tiles == 1) {
        const samples = try readTile(allocator, files, plan, plan.tilePath(&buffer, 0, 0), report);
        return finish(allocator, plan, plan.tile_side, samples, curve, report);
    }
    const tile = plan.tile_side;
    const wide = plan.tiles * tile;
    var samples = try allocator.alloc(u16, @as(usize, wide) * wide);
    errdefer allocator.free(samples);
    for (0..plan.tiles) |row| for (0..plan.tiles) |column| {
        const one = try readTile(allocator, files, plan, plan.tilePath(&buffer, @intCast(column), @intCast(row)), report);
        defer allocator.free(one);
        for (0..tile) |line| {
            @memcpy(samples[(row * tile + line) * wide + column * tile ..][0..tile], one[line * tile ..][0..tile]);
        }
    };
    const gap = widestSeam(samples, wide, tile);
    if (gap > 0 and !sharesEdges(tile)) return finish(allocator, plan, wide, samples, curve, report);
    if (gap > 0) report.warn("the height map tiles of '{s}' disagree on their shared edges by up to {d} of 65535: the ground there is the middle of both", .{ plan.path(), gap });
    const side = join(samples, wide, tile);
    samples = allocator.realloc(samples, @as(usize, side) * side) catch return error.OutOfMemory;
    return finish(allocator, plan, side, samples, curve, report);
}

/// `HeightMap.initCurved` takes the samples whatever it answers.
fn finish(allocator: Allocator, plan: *const Plan, side: u32, samples: []u16, curve: u32, report: *Report) error{OutOfMemory}!HeightMap {
    const pieces = height_map.piecesFor(side, curve);
    if (pieces < height_map.piecesFor(2, curve)) report.warn("the height map '{s}' has {d} samples a side: too many for a Curve of {d}, so its ground has {d}", .{ plan.path(), side, curve, pieces });
    return HeightMap.initCurved(allocator, side, samples, pieces) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadSize => unreachable, // `inspect` held every size to the map's
    };
}

fn readTile(allocator: Allocator, files: Files, plan: *const Plan, rel: []const u8, report: *Report) Error![]u16 {
    const path = try fullPath(allocator, files, rel);
    defer allocator.free(path);
    const count = @as(usize, plan.tile_side) * plan.tile_side;
    switch (plan.kind) {
        .raw => {
            const file = std.Io.Dir.cwd().openFile(files.io, path, .{}) catch return report.refuse("the height map '{s}' cannot be read", .{rel});
            defer file.close(files.io);
            const samples = try allocator.alloc(u16, count);
            errdefer allocator.free(samples);
            const bytes = std.mem.sliceAsBytes(samples);
            const got = file.readPositionalAll(files.io, bytes, 0) catch 0;
            if (got != bytes.len) return report.refuse("the height map '{s}' ended early: {d} of {d} bytes", .{ rel, got, bytes.len });
            fromLittle(samples);
            return samples;
        },
        .png => {
            const bytes = std.Io.Dir.cwd().readFileAlloc(files.io, path, allocator, .limited64(max_png_bytes)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return report.refuse("the height map '{s}' cannot be read ({s})", .{ rel, @errorName(err) }),
            };
            defer allocator.free(bytes);
            const picture = png_gray.decode(allocator, bytes, max_side) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return refusePng(report, rel, err),
            };
            if (picture.samples.len != count) {
                // Written over between the look and the read.
                allocator.free(picture.samples);
                return report.refuse("the height map '{s}' changed size while it was read", .{rel});
            }
            return picture.samples;
        },
    }
}

fn fromLittle(samples: []u16) void {
    if (@import("builtin").cpu.arch.endian() == .little) return;
    for (samples) |*sample| sample.* = @byteSwap(sample.*);
}

/// The largest difference across any inner edge of tiles laid side by side.
fn widestSeam(samples: []const u16, wide: u32, tile: u32) u16 {
    var widest: u16 = 0;
    var edge: usize = tile;
    while (edge < wide) : (edge += tile) {
        for (0..wide) |along| {
            widest = @max(widest, apart(samples[along * wide + edge - 1], samples[along * wide + edge]));
            widest = @max(widest, apart(samples[(edge - 1) * wide + along], samples[edge * wide + along]));
        }
    }
    return widest;
}

fn apart(one: u16, other: u16) u16 {
    return if (one > other) one - other else other - one;
}

/// Make each inner edge the two tiles wrote one line of samples, the middle of
/// both, and close the rows up. Answers the side that is left.
fn join(samples: []u16, wide: u32, tile: u32) u32 {
    var edge: usize = tile;
    while (edge < wide) : (edge += tile) {
        for (0..wide) |along| average(&samples[along * wide + edge - 1], &samples[along * wide + edge]);
    }
    edge = tile;
    while (edge < wide) : (edge += tile) {
        for (0..wide) |along| average(&samples[(edge - 1) * wide + along], &samples[edge * wide + along]);
    }
    var out: usize = 0;
    for (0..wide) |row| {
        if (row >= tile and row % tile == 0) continue;
        for (0..wide) |column| {
            if (column >= tile and column % tile == 0) continue;
            samples[out] = samples[row * wide + column];
            out += 1;
        }
    }
    return wide / tile * (tile - 1) + 1;
}

fn average(one: *u16, other: *u16) void {
    const middle: u16 = @intCast((@as(u32, one.*) + other.*) / 2);
    one.* = middle;
    other.* = middle;
}

test {
    _ = @import("height_files_tests.zig");
}
