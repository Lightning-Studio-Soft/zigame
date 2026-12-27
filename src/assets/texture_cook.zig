//! **A material's pictures as blocks the GPU samples directly** (docs/ASSETS.md
//! → "Compressed textures"): a quarter of the memory, and less to read per
//! pixel.
//!
//! - Which format is the map's: BC7 for a colour or packed numbers, BC5 for a
//!   normal map (its z is rebuilt in the shader), BC4 for one number.
//! - Only a picture worn by a material comes here. Sprites, screens, fonts,
//!   ramps and lookup tables are loaded as they always were, and so is one
//!   the sampler shows texel by texel (`filter: nearest`).
//! - A picture the blocks would show worse than `Limits` allows keeps its
//!   texels. Making them takes a tenth of a second to a second for a 1024
//!   texture, so either way every level is kept (`cooked.zig`), each readable
//!   alone (`level_file.zig`): a load reads the small ones, and the large ones
//!   follow when they are needed.
//!
//! Core tier: no GPU.
const std = @import("std");
const builtin = @import("builtin");
const block_encode = @import("../image/block_encode.zig");
const cooked = @import("cooked.zig");
const level_file = @import("level_file.zig");
const mip_chain = @import("mip_chain.zig");

const Allocator = std.mem.Allocator;
const Chain = mip_chain.Chain;

/// What a material uses the picture as.
pub const Role = enum {
    /// Base colour, emissive: read as sRGB.
    color,
    /// Metallic-roughness, occlusion.
    numbers,
    /// Tangent-space normals, as x and y.
    normal,
    /// Normals in an array with pictures of other numbers, which has one
    /// format: z is kept.
    whole_normal,
    /// One number a texel, in red: an occlusion of its own, heights.
    single,
    /// The heights a tangent-space normal map's slopes add up to, one number a
    /// texel (`image/relief.zig`).
    relief,
    /// A normal map for close up, with what each level leaves out in its blue
    /// (`detail_map.zig`).
    detail,

    /// The formats it can have, the one it is given first where that shows it
    /// well enough.
    pub fn codings(self: Role) []const mip_chain.Coding {
        return switch (self) {
            .color, .numbers, .whole_normal, .detail => &.{.bc7},
            .normal => &.{.bc5},
            // Half the bytes, and half the steps in a block.
            .single, .relief => &.{ .bc4, .bc7 },
        };
    }

    pub fn encoding(self: Role) mip_chain.Encoding {
        return if (self == .color) .srgb else .linear;
    }
};

/// The role of the picture a field of this name holds (`Material` and the
/// files that hold one), or null.
pub fn roleOf(field: []const u8) ?Role {
    const fields = [_]struct { []const u8, Role }{
        .{ "material", .color },
        .{ "base_color_texture", .color },
        .{ "emissive_texture", .color },
        .{ "metallic_roughness_texture", .numbers },
        .{ "occlusion_texture", .single },
        .{ "normal_texture", .normal },
        .{ "height_texture", .single },
        .{ "detail_normal_texture", .detail },
        .{ "mask_texture", .numbers },
    };
    for (fields) |entry| {
        if (std.mem.eql(u8, field, entry[0])) return entry[1];
    }
    return null;
}

/// What a load does about it.
pub const Mode = enum {
    /// Every texel as the file has it (a picture that is read back).
    exact,
    /// Use what was made before; load the rest as it is and say so.
    kept,
    /// Make what is missing now.
    cook,
};

/// A picture of fewer pixels saves too little to change.
pub const fewest_pixels = 128 * 128;

/// Whether the levels of a picture of this size are kept at all.
pub fn worthKeeping(width: u32, height: u32) bool {
    return @as(u64, width) * height >= fewest_pixels and @max(width, height) <= level_file.most_side;
}

/// Whether a picture of this size can be stored in blocks: the first level has
/// to be whole blocks.
pub fn fits(width: u32, height: u32) bool {
    return width % 4 == 0 and height % 4 == 0 and worthKeeping(width, height);
}

/// What the blocks may change. Over it the picture stays as it is.
pub const Limits = struct {
    /// Root mean square over the whole picture, of 255.
    const whole = [_]f32{ 3.0, 3.0, 2.0, 1.7, 2.0, 2.0, 2.0 };
    /// One block this far off (root mean square) shows as a patch; this share
    /// of the blocks may be.
    const block = [_]f32{ 12, 12, 6, 5, 8, 8, 6 };
    const blocks = 0.002;
};

/// How far a picture's blocks are from it, over the first level.
pub const Quality = struct {
    /// Root mean square error over every value that is stored, of 255.
    rms: f32 = 0,
    /// The worst block's.
    worst: f32 = 0,
    /// The share of blocks further off than `Limits.block`.
    off: f32 = 0,

    pub fn good(self: Quality, role: Role) bool {
        return self.rms <= Limits.whole[@backingInt(role)] and self.off <= Limits.blocks;
    }
};

pub const Error = error{ OutOfMemory, Stopped, NotNormals };

/// Every level of `chain` in blocks of `coding`, made by so many `threads`; the
/// bytes do not depend on how many. `stop` set on another thread ends it early.
pub fn compress(allocator: Allocator, chain: *const Chain, role: Role, coding: mip_chain.Coding, quality: *Quality, threads: usize, stop: ?*const std.atomic.Value(bool)) Error!Chain {
    std.debug.assert(chain.coding == .rgba8 and fits(chain.width(), chain.height()));
    const slots = try allocator.alloc(mip_chain.Level, chain.built);
    var out = Chain{ .wanted = chain.built, .slots = slots, .built = 0, .coding = coding };
    errdefer out.deinit(allocator);
    const sums = try allocator.alloc(Sums, Rows.countOf(chain.height()));
    defer allocator.free(sums);
    for (chain.levels(), 0..) |level, index| {
        const bytes = try allocator.alloc(u8, out.coding.bytesFor(level.width, level.height));
        slots[index] = .{ .width = level.width, .height = level.height, .rgba = bytes };
        out.built += 1;
        var rows = Rows{ .level = level, .role = role, .coding = coding, .bytes = bytes, .sums = sums[0..Rows.countOf(level.height)], .stop = stop };
        try rows.encode(threads);
        if (index == 0) {
            // In one order, whichever thread came first.
            var all = Sums{};
            for (rows.sums) |*row| all.join(row);
            quality.* = all.done();
        }
    }
    return out;
}

/// One level's rows of blocks, which the threads take one after the other.
const Rows = struct {
    level: mip_chain.Level,
    role: Role,
    coding: mip_chain.Coding,
    bytes: []u8,
    /// One a row.
    sums: []Sums,
    stop: ?*const std.atomic.Value(bool),
    next: std.atomic.Value(usize) = .init(0),
    ended: std.atomic.Value(End) = .init(.none),

    const End = enum(u8) { none, stopped, not_normals };
    /// A level of fewer rows is made sooner than a thread starts.
    const worth_sharing = 32;

    fn countOf(height: u32) usize {
        return std.math.divCeil(u32, height, 4) catch unreachable;
    }

    fn encode(self: *Rows, threads: usize) error{ Stopped, NotNormals }!void {
        if (comptime builtin.single_threaded) {
            self.run();
        } else {
            var group: [31]std.Thread = undefined;
            const wanted = if (self.sums.len < worth_sharing) 0 else @min(threads -| 1, group.len);
            var started: usize = 0;
            for (group[0..wanted]) |*thread| {
                thread.* = std.Thread.spawn(.{}, run, .{self}) catch break;
                started += 1;
            }
            self.run();
            for (group[0..started]) |thread| thread.join();
        }
        return switch (self.ended.load(.monotonic)) {
            .none => {},
            .stopped => error.Stopped,
            .not_normals => error.NotNormals,
        };
    }

    fn run(self: *Rows) void {
        while (self.ended.load(.monotonic) == .none) {
            const row = self.next.fetchAdd(1, .monotonic);
            if (row >= self.sums.len) return;
            if (self.stop) |flag| if (flag.load(.monotonic)) return self.ended.store(.stopped, .monotonic);
            self.encodeRow(row) catch return self.ended.store(.not_normals, .monotonic);
        }
    }

    fn encodeRow(self: *Rows, row: usize) error{NotNormals}!void {
        const columns = std.math.divCeil(u32, self.level.width, 4) catch unreachable;
        const row_bytes = self.coding.rowBytes(self.level.width);
        const out = self.bytes[row * row_bytes ..][0..row_bytes];
        const limit = Limits.block[@backingInt(self.role)];
        var sums = Sums{};
        for (0..columns) |column| {
            const pixels = blockOf(self.level, @intCast(column), @intCast(row));
            sums.add(switch (self.coding) {
                .bc7 => store(out, column, block_encode.encodeBc7(&pixels), 64),
                .bc5 => store(out, column, block_encode.encodeBc5(&try slopes(&pixels)), 32),
                .bc4 => store(out, column, block_encode.encodeBc4(&reds(&pixels)), 16),
                .rgba8 => unreachable,
            }, limit);
        }
        self.sums[row] = sums;
    }

    /// The mean squared error of a block that says so many values.
    fn store(out: []u8, column: usize, encoded: anytype, values: f32) f32 {
        const size = encoded.bytes.len;
        out[column * size ..][0..size].* = encoded.bytes;
        return encoded.err / values;
    }
};

const Sums = struct {
    total: f64 = 0,
    worst: f32 = 0,
    off: f32 = 0,
    count: f32 = 0,

    fn add(self: *Sums, mean: f32, limit: f32) void {
        self.total += mean;
        self.worst = @max(self.worst, mean);
        if (mean > limit * limit) self.off += 1;
        self.count += 1;
    }

    fn join(self: *Sums, other: *const Sums) void {
        self.total += other.total;
        self.worst = @max(self.worst, other.worst);
        self.off += other.off;
        self.count += other.count;
    }

    fn done(self: *const Sums) Quality {
        return .{ .rms = @floatCast(@sqrt(self.total / self.count)), .worst = @sqrt(self.worst), .off = self.off / self.count };
    }
};

/// The 4x4 pixels at block (`column`, `row`); past the edge the last ones
/// again.
fn blockOf(level: mip_chain.Level, column: u32, row: u32) block_encode.Pixels {
    var pixels: block_encode.Pixels = undefined;
    for (&pixels, 0..) |*pixel, index| {
        const x = @min(column * 4 + @as(u32, @intCast(index % 4)), level.width - 1);
        const y = @min(row * 4 + @as(u32, @intCast(index / 4)), level.height - 1);
        pixel.* = level.rgba[(@as(usize, y) * level.width + x) * 4 ..][0..4].*;
    }
    return pixels;
}

fn reds(pixels: *const block_encode.Pixels) [16]f32 {
    var out: [16]f32 = undefined;
    for (&out, pixels) |*slot, pixel| slot.* = @floatFromInt(pixel[0]);
    return out;
}

/// The x and y of each normal at length 1, as the 0 to 255 they are stored as.
/// A level far down holds averages shorter than 1, and the z that is left out
/// is rebuilt as if they were not.
fn slopes(pixels: *const block_encode.Pixels) error{NotNormals}![16][2]f32 {
    var out: [16][2]f32 = undefined;
    for (&out, pixels) |*slot, pixel| {
        var normal: [3]f32 = undefined;
        for (&normal, pixel[0..3]) |*value, stored| value.* = @as(f32, @floatFromInt(stored)) / 127.5 - 1;
        const length = @sqrt(normal[0] * normal[0] + normal[1] * normal[1] + normal[2] * normal[2]);
        // One that faces into the surface has no place here.
        if (normal[2] <= 0 or length < 0.1) return error.NotNormals;
        for (slot, normal[0..2]) |*value, part| value.* = (part / length + 1) * 127.5;
    }
    return out;
}

// ─── Kept between runs ─────────────────────────────────────────────────────

/// The next number when what is kept of a picture no longer does. Blocks that only come a little
/// closer do not ask for it: every picture of every project would be made again.
const version = "texture 2";

/// For `Prepare.at_once`: every level.
pub const everything = std.math.maxInt(u32);

/// One read of this much brings a file's header and the levels a texture
/// starts with.
const first_read = 32 * 1024;

/// How a picture's levels are made.
pub const Making = struct {
    encoding: mip_chain.Encoding,
    mips: bool,
    /// Off for a picture whose texels the person wants as they are.
    compress: bool = true,

    fn addTo(self: Making, maker: *cooked.KeyMaker, role: Role) void {
        maker.add(&.{ @backingInt(role), @backingInt(self.encoding), @intFromBool(self.mips), @intFromBool(self.compress) });
    }
};

/// What a load knows of one picture.
pub const Work = struct {
    store: cooked.Store,
    role: Role,
    key: cooked.Key,
    compress: bool = true,

    /// `encoded` is the picture's file.
    pub fn of(store: cooked.Store, encoded: []const u8, role: Role, making: Making) Work {
        var maker = cooked.KeyMaker.init(version);
        making.addTo(&maker, role);
        maker.add(encoded);
        return .{ .store = store, .role = role, .key = maker.key(), .compress = making.compress };
    }

    /// The work on bare texels, which do not say their size.
    fn sized(self: Work, width: u32, height: u32) Work {
        var maker = cooked.KeyMaker.init("texels");
        maker.add(std.mem.asBytes(&[2]u32{ width, height }));
        maker.add(std.mem.asBytes(&self.key));
        return .{ .store = self.store, .role = self.role, .key = maker.key() };
    }

    /// The levels no larger than `side` of what was made of it before, in
    /// blocks or as its texels; null when nothing was, or it is spoiled.
    pub fn fetch(self: *const Work, allocator: Allocator, side: u32) ?Chain {
        const start = allocator.alloc(u8, first_read) catch return null;
        defer allocator.free(start);
        const length = self.store.readAt(allocator, self.key, start, 0) orelse return null;
        const table = level_file.Table.read(start[0..length]) orelse return null;
        if (table.coding.isBlocks() and std.mem.indexOfScalar(mip_chain.Coding, self.role.codings(), table.coding) == null) return null;
        const rest = level_file.Rest{ .key = self.key, .table = table };
        const chain = readLevels(self.store, allocator, &rest, table.firstWithin(side), table.count, start[0..length]) orelse return null;
        self.store.carryWhole(allocator, self.key);
        return chain;
    }

    pub const Made = struct {
        /// Null when the picture keeps its texels.
        blocks: ?Chain,
        /// Where the levels are kept now; null when they could not be.
        rest: ?level_file.Rest,
    };

    /// Compress `chain`, and keep whichever is to be shown: the blocks, or
    /// (`texels`) `chain` itself.
    pub fn make(self: *const Work, allocator: Allocator, chain: *const Chain, texels: bool, stop: ?*const std.atomic.Value(bool)) error{ OutOfMemory, Stopped }!Made {
        if (chain.built != chain.wanted) return .{ .blocks = null, .rest = null };
        var blocks: ?Chain = null;
        if (self.compress and fits(chain.width(), chain.height())) for (self.role.codings()) |coding| {
            var quality = Quality{};
            var made = compress(allocator, chain, self.role, coding, &quality, self.store.source.prepare.threads, stop) catch |err| switch (err) {
                error.NotNormals => continue,
                else => |other| return other,
            };
            if (quality.good(self.role)) {
                blocks = made;
                break;
            }
            made.deinit(allocator);
        };
        const rest = if (blocks) |*made| self.keep(allocator, made) else if (texels) self.keep(allocator, chain) else self.keepNothing(allocator);
        return .{ .blocks = blocks, .rest = rest };
    }

    fn keep(self: *const Work, allocator: Allocator, chain: *const Chain) ?level_file.Rest {
        const table = level_file.Table.of(chain);
        var header: [level_file.most_header]u8 = undefined;
        var parts: [level_file.most_levels + 1][]const u8 = undefined;
        parts[0] = table.write(&header);
        for (chain.levels(), 0..) |level, index| parts[table.count - index] = level.rgba;
        if (!self.store.keepParts(allocator, self.key, parts[0 .. @as(usize, table.count) + 1])) return null;
        return .{ .key = self.key, .table = table };
    }

    /// One texel: it was tried, and nothing came of it.
    fn keepNothing(self: *const Work, allocator: Allocator) ?level_file.Rest {
        var texel = [4]u8{ 0, 0, 0, 0 };
        var slot = [1]mip_chain.Level{.{ .width = 1, .height = 1, .rgba = &texel }};
        _ = self.keep(allocator, &.{ .wanted = 1, .slots = &slot, .built = 1 });
        return null;
    }
};

/// Levels `first` up to `end` of the kept file `rest`, each held to its
/// checksum; null when one is not there or not what was kept. `start` is what
/// was read of the file already.
pub fn readLevels(store: cooked.Store, allocator: Allocator, rest: *const level_file.Rest, first: u8, end: u8, start: []const u8) ?Chain {
    const table = &rest.table;
    std.debug.assert(first < end and end <= table.count);
    const slots = allocator.alloc(mip_chain.Level, end - first) catch return null;
    var chain = Chain{
        .wanted = end - first,
        .slots = slots,
        .built = 0,
        .coding = table.coding,
        .skipped = first,
        .picture = .{ .width = table.width, .height = table.height },
        .rest = rest.*,
    };
    for (slots, first..) |*slot, level| {
        const size = table.sizeAt(level);
        const bytes = allocator.alloc(u8, table.bytesAt(level)) catch break;
        slot.* = .{ .width = size.width, .height = size.height, .rgba = bytes };
        chain.built += 1;
        const at = table.offsetOf(level);
        if (at + bytes.len <= start.len) {
            @memcpy(bytes, start[@intCast(at)..][0..bytes.len]);
        } else {
            const length = store.readAt(allocator, rest.key, bytes, at) orelse break;
            if (length != bytes.len) break;
        }
        if (!table.holds(level, bytes)) break;
    } else return chain;
    chain.deinit(allocator);
    return null;
}

/// The pictures of one texture array, which have one format: every one goes
/// into blocks, or none does.
pub const ArrayWork = struct {
    store: cooked.Store,
    mode: Mode,
    mips: bool,
    stop: ?*const std.atomic.Value(bool) = null,
    /// Set when blocks could be made and were not (`Mode.kept`).
    uncooked: *bool,

    /// `roles` has one entry or more per chain. After an error the chains are
    /// as they were.
    pub fn settle(self: ArrayWork, allocator: Allocator, chains: []Chain, roles: []const Role) error{ OutOfMemory, Stopped }!void {
        if (self.mode == .exact or chains.len == 0) return;
        for (chains) |*chain| if (chain.coding != .rgba8 or chain.built != chain.wanted or !fits(chain.width(), chain.height())) return;
        const made = try allocator.alloc(Chain, chains.len);
        defer allocator.free(made);
        var count: usize = 0;
        var whole = false;
        defer if (!whole) for (made[0..count]) |*chain| chain.deinit(allocator);
        for (chains, roles[0..chains.len]) |*chain, role| {
            // A layer's picture is stretched to its array's size: known by its
            // texels, not by its file.
            const work = Work.of(self.store, chain.levels()[0].rgba, role, .{ .encoding = role.encoding(), .mips = self.mips }).sized(chain.width(), chain.height());
            made[count] = found: {
                if (work.fetch(allocator, everything)) |kept| {
                    var held = kept;
                    var room = level_file.Table.sizesOf(chain);
                    room.coding = held.coding;
                    if (room.coding.isBlocks() and room.describes(&held, 0, room.count)) break :found held;
                    const blocks = held.coding.isBlocks();
                    held.deinit(allocator);
                    // Texels: it was tried. Blocks of another size: a stranger's.
                    if (!blocks) return;
                }
                if (self.mode == .kept) {
                    self.uncooked.* = true;
                    return;
                }
                break :found (try work.make(allocator, chain, false, self.stop)).blocks orelse return;
            };
            count += 1;
        }
        whole = true;
        for (chains, made) |*chain, blocks| {
            chain.deinit(allocator);
            chain.* = blocks;
        }
    }
};

// ─── Found again without the picture ───────────────────────────────────────

/// **Which kept file a picture became, known without reading the picture**: a
/// kept file is named after everything it was made from, and hashing a large
/// picture costs more than reading the levels a texture starts with. A link is
/// named after the picture's path, and holds what the file was like then.
///
/// - In a project it says nothing once the file's size or either of its times
///   changed.
/// - In a packaged game, which gives its files new times when it is unpacked,
///   the size and both ends of the file have to be the same instead (a PNG
///   ends in a checksum of all of it).
pub const Link = struct {
    store: cooked.Store,
    name: cooked.Key,
    absolute: []const u8,
    size: u64,
    written: i64,
    changed: i64,

    const Body = extern struct { size: u64, written: i64, changed: i64, ends: u64, target: [32]u8 };
    const end_bytes = 4096;
    /// A file written this shortly before may be written again within the
    /// same tick of its clock.
    const fresh = 2 * std.time.ns_per_s;

    /// `key` is the picture's path in the project, `absolute` where that is.
    /// Null when it is no file of the disk's.
    pub fn of(store: cooked.Store, key: []const u8, absolute: []const u8, role: Role, making: Making) ?Link {
        const stat = std.Io.Dir.cwd().statFile(store.source.io, absolute, .{}) catch return null;
        if (stat.kind != .file) return null;
        var maker = cooked.KeyMaker.init("link 1");
        making.addTo(&maker, role);
        maker.add(key);
        return .{
            .store = store,
            .name = maker.key(),
            .absolute = absolute,
            .size = stat.size,
            .written = std.math.lossyCast(i64, stat.mtime.nanoseconds),
            .changed = std.math.lossyCast(i64, stat.ctime.nanoseconds),
        };
    }

    /// The name of the kept file, if the picture is still the one it was.
    pub fn follow(self: *const Link, allocator: Allocator) ?cooked.Key {
        const bytes = self.store.read(allocator, self.name) orelse return null;
        defer allocator.free(bytes);
        if (bytes.len != @sizeOf(Body)) return null;
        const body = std.mem.bytesToValue(Body, bytes[0..@sizeOf(Body)]);
        if (body.size != self.size) return null;
        const same = if (self.store.source.prepare.read_only)
            body.ends == (self.readEnds(allocator) orelse return null)
        else
            body.written == self.written and body.changed == self.changed;
        return if (same) cooked.keyOf(body.target) else null;
    }

    /// Remember that the picture, `encoded`, became `target`.
    pub fn make(self: *const Link, allocator: Allocator, encoded: []const u8, target: cooked.Key) void {
        const now = std.Io.Timestamp.now(self.store.source.io, .real).nanoseconds;
        if (encoded.len != self.size or now - self.written < fresh) return;
        const body = Body{
            .size = self.size,
            .written = self.written,
            .changed = self.changed,
            .ends = endsOf(encoded[0..@min(encoded.len, end_bytes)], encoded[encoded.len -| end_bytes..]),
            .target = target,
        };
        self.store.keep(allocator, self.name, std.mem.asBytes(&body));
    }

    fn readEnds(self: *const Link, allocator: Allocator) ?u64 {
        var buffers: [2][end_bytes]u8 = undefined;
        var lengths: [2]usize = undefined;
        for (&buffers, &lengths, [_]u64{ 0, self.size -| end_bytes }) |*buffer, *length, at| {
            length.* = self.store.source.reader.range(self.store.source.io, allocator, self.absolute, buffer, at, @intCast(@min(self.size, std.math.maxInt(usize)))) catch return null;
        }
        return endsOf(buffers[0][0..lengths[0]], buffers[1][0..lengths[1]]);
    }

    fn endsOf(head: []const u8, tail: []const u8) u64 {
        var hash = std.hash.Wyhash.init(0x656e);
        hash.update(head);
        hash.update(tail);
        return hash.final();
    }
};

test {
    _ = @import("texture_cook_tests.zig");
}
