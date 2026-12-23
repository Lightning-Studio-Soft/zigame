//! **A material's pictures as blocks the GPU samples directly** (docs/ASSETS.md
//! → "Compressed textures"): a quarter of the memory, and less to read per
//! pixel.
//!
//! - Which format is the map's: BC7 for a colour or packed numbers, BC5 for a
//!   normal map (its z is rebuilt in the shader).
//! - Only a picture worn by a material comes here. Sprites, screens, fonts,
//!   ramps and lookup tables are loaded as they always were, and so is one
//!   the sampler shows texel by texel (`filter: nearest`).
//! - A picture the blocks would show worse than `Limits` allows stays as it is.
//!   Making them takes a tenth of a second to a second for a 1024 texture, so
//!   both answers are kept (`cooked.zig`).
//!
//! Core tier: no GPU.
const std = @import("std");
const block_encode = @import("../image/block_encode.zig");
const cooked = @import("cooked.zig");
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

    pub fn coding(self: Role) mip_chain.Coding {
        return if (self == .normal) .bc5 else .bc7;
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
        .{ "occlusion_texture", .numbers },
        .{ "normal_texture", .normal },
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

/// Whether a picture of this size can be stored in blocks: the first level has
/// to be whole blocks.
pub fn fits(width: u32, height: u32) bool {
    return width % 4 == 0 and height % 4 == 0 and @as(u64, width) * height >= fewest_pixels;
}

/// What the blocks may change. Over it the picture stays as it is.
pub const Limits = struct {
    /// Root mean square over the whole picture, of 255.
    const whole = [_]f32{ 3.0, 3.0, 2.0, 1.7 };
    /// One block this far off (root mean square) shows as a patch; this share
    /// of the blocks may be.
    const block = [_]f32{ 12, 12, 6, 5 };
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

/// Every level of `chain` in blocks. `stop` set on another thread ends it
/// early.
pub fn compress(allocator: Allocator, chain: *const Chain, role: Role, quality: *Quality, stop: ?*const std.atomic.Value(bool)) Error!Chain {
    std.debug.assert(chain.coding == .rgba8 and fits(chain.width(), chain.height()));
    const slots = try allocator.alloc(mip_chain.Level, chain.built);
    var out = Chain{ .wanted = chain.built, .slots = slots, .built = 0, .coding = role.coding() };
    errdefer out.deinit(allocator);
    for (chain.levels(), 0..) |level, index| {
        const bytes = try allocator.alloc(u8, out.coding.bytesFor(level.width, level.height));
        slots[index] = .{ .width = level.width, .height = level.height, .rgba = bytes };
        out.built += 1;
        var sums = Sums{ .limit = Limits.block[@backingInt(role)] };
        const columns = std.math.divCeil(u32, level.width, 4) catch unreachable;
        for (0..std.math.divCeil(u32, level.height, 4) catch unreachable) |row| {
            if (stop) |flag| if (flag.load(.monotonic)) return error.Stopped;
            for (0..columns) |column| {
                const pixels = blockOf(level, @intCast(column), @intCast(row));
                const encoded = switch (role) {
                    .color, .numbers, .whole_normal => block_encode.encodeBc7(&pixels),
                    .normal => block_encode.encodeBc5(&try slopes(&pixels)),
                };
                @memcpy(bytes[(row * columns + column) * block_encode.block_bytes ..][0..block_encode.block_bytes], &encoded.bytes);
                sums.add(encoded.err / @as(f32, if (role == .normal) 32 else 64));
            }
        }
        if (index == 0) quality.* = sums.done();
    }
    return out;
}

const Sums = struct {
    limit: f32,
    total: f64 = 0,
    worst: f32 = 0,
    off: f32 = 0,
    count: f32 = 0,

    fn add(self: *Sums, mean: f32) void {
        self.total += mean;
        self.worst = @max(self.worst, mean);
        if (mean > self.limit * self.limit) self.off += 1;
        self.count += 1;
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

/// The next number when the same picture gives other blocks.
const version = "texture 1";

/// What a load knows of one picture.
pub const Work = struct {
    store: cooked.Store,
    role: Role,
    key: cooked.Key,

    /// `encoded` is the picture's file, `encoding` and `mips` how its chain is
    /// made.
    pub fn of(store: cooked.Store, encoded: []const u8, role: Role, encoding: mip_chain.Encoding, mips: bool) Work {
        var maker = cooked.KeyMaker.init(version);
        maker.add(&.{ @backingInt(role), @backingInt(encoding), @intFromBool(mips) });
        maker.add(encoded);
        return .{ .store = store, .role = role, .key = maker.key() };
    }

    /// The work on bare texels, which do not say their size.
    fn sized(self: Work, width: u32, height: u32) Work {
        var maker = cooked.KeyMaker.init("texels");
        maker.add(std.mem.asBytes(&[2]u32{ width, height }));
        maker.add(std.mem.asBytes(&self.key));
        return .{ .store = self.store, .role = self.role, .key = maker.key() };
    }

    pub const Kept = union(enum) {
        chain: Chain,
        /// It was tried, and the picture stays as it is.
        exact,
    };

    pub fn fetch(self: *const Work, allocator: Allocator) ?Kept {
        const bytes = self.store.read(allocator, self.key) orelse return null;
        defer allocator.free(bytes);
        return unpack(allocator, bytes, self.role.coding());
    }

    /// Compress `chain` and keep the result. Null when the picture stays as it
    /// is, which is kept too.
    pub fn make(self: *const Work, allocator: Allocator, chain: *const Chain, stop: ?*const std.atomic.Value(bool)) error{ OutOfMemory, Stopped }!?Chain {
        var quality = Quality{};
        var made: ?Chain = null;
        if (chain.built == chain.wanted and fits(chain.width(), chain.height())) {
            made = compress(allocator, chain, self.role, &quality, stop) catch |err| switch (err) {
                error.NotNormals => null,
                else => |other| return other,
            };
        }
        if (made) |*blocks| {
            if (!quality.good(self.role)) {
                blocks.deinit(allocator);
                made = null;
            }
        }
        const bytes = pack(allocator, if (made) |*blocks| blocks else null) catch return made;
        defer allocator.free(bytes);
        self.store.keep(allocator, self.key, bytes);
        return made;
    }
};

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
            const work = Work.of(self.store, chain.levels()[0].rgba, role, role.encoding(), self.mips).sized(chain.width(), chain.height());
            made[count] = found: {
                if (work.fetch(allocator)) |kept| switch (kept) {
                    .chain => |blocks| break :found blocks,
                    .exact => return,
                };
                if (self.mode == .kept) {
                    self.uncooked.* = true;
                    return;
                }
                break :found try work.make(allocator, chain, self.stop) orelse return;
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

/// Nothing, or the size, the levels and their bytes one after the other.
pub fn pack(allocator: Allocator, chain: ?*const Chain) error{OutOfMemory}![]u8 {
    const blocks = chain orelse return allocator.alloc(u8, 0);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, 12 + blocks.byteCount());
    for ([_]u32{ blocks.width(), blocks.height(), blocks.built }) |value| out.appendSliceAssumeCapacity(std.mem.asBytes(&value));
    for (blocks.levels()) |level| out.appendSliceAssumeCapacity(level.rgba);
    return out.toOwnedSlice(allocator);
}

/// Null when `bytes` are not a whole texture.
pub fn unpack(allocator: Allocator, bytes: []const u8, coding: mip_chain.Coding) ?Work.Kept {
    if (bytes.len == 0) return .exact;
    var walk = cooked.Walk{ .bytes = bytes };
    var width = walk.number(u32) orelse return null;
    var height = walk.number(u32) orelse return null;
    const count = walk.number(u32) orelse return null;
    if (width > max_side or height > max_side or !fits(width, height)) return null;
    if (count != 1 and count != mip_chain.levelCount(width, height)) return null;
    const slots = allocator.alloc(mip_chain.Level, count) catch return null;
    var chain = Chain{ .wanted = count, .slots = slots, .built = 0, .coding = coding };
    for (slots) |*slot| {
        const level = walk.slice(coding.bytesFor(width, height)) orelse break;
        slot.* = .{ .width = width, .height = height, .rgba = allocator.dupe(u8, level) catch break };
        chain.built += 1;
        width = mip_chain.halved(width);
        height = mip_chain.halved(height);
    }
    if (chain.built == count and walk.done()) return .{ .chain = chain };
    chain.deinit(allocator);
    return null;
}

/// No chain is larger: a picture that is, is halved first (`mip_chain.build`).
const max_side = mip_chain.max_side;

test {
    _ = @import("texture_cook_tests.zig");
}
