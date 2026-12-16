//! **`make_texture`** (docs/ASSETS.md → "Made assets"): a small square PNG
//! drawn by the engine, free and local, for a particle, a glow, a pickup's
//! sparkle or a sky band — the things a game otherwise fetches or leaves as
//! a flat quad (run 6). One shape (`shapes`), one colour; the shape is the
//! alpha, the colour is every pixel's RGB, so a bilinear edge never darkens.
//!
//! The file lands under `assets/textures/` (the import's own folder for a
//! texture), the renderer forgets any older copy of it, `credits.json`
//! records it as made for this game (licence `own`, the parameters in words
//! as its source), and ONE `edit:` checkpoint holds it. The credit is also
//! how a made file is known again: a path whose credit is not
//! `make_texture`'s is the person's, and is never replaced. A refusal is an
//! answer (`refused`), never an error.
const std = @import("std");
const api = @import("api.zig");
const Session = @import("ops.zig").Session;
const credits_mod = @import("../assets/credits.zig");
const asset_path = @import("../assets/asset_path.zig");
const png = @import("../image/png.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.assets);

/// Where a texture goes when no path is given.
pub const textures_dir = "assets/textures";
/// The shapes, as the tool schema and the refusals list them.
pub const Shape = enum { dot, star, ring, gradient, puff };
pub const shape_list = "dot, star, ring, gradient, puff";
pub const min_size = 8;
pub const max_size = 512;
/// What a made file's credit source starts with.
pub const made_by = "made with zigame's make_texture";

/// The parameters `draw` takes, already checked.
pub const Params = struct {
    shape: Shape,
    size: u32 = 64,
    color: [4]f32 = .{ 1, 1, 1, 1 },
    softness: f32 = 0.5,
    points: u32 = 4,
    seed: u32 = 1,
};

/// `make_texture` (the vtable entry).
pub fn opMakeTexture(ctx: *anyopaque, allocator: Allocator, request: api.MakeTextureRequest) api.Error!api.MadeTexture {
    const session: *Session = @ptrCast(@alignCast(ctx));
    var result = api.MadeTexture{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    const arena = result.arena.allocator();

    const params = try check(arena, request, &result) orelse return result;
    const target = try targetPath(session, arena, &result, request.path, @tagName(params.shape)) orelse return result;

    const rgba = try draw(arena, params);
    const file = png.encodeRgba(arena, params.size, params.size, rgba) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            result.refused = try std.fmt.allocPrint(arena, "the PNG could not be encoded ({s})", .{@errorName(err)});
            return result;
        },
    };
    session.project.writeFile(target.path, file) catch |err| {
        result.refused = switch (err) {
            error.ReadOnlyProject => "this project is open read-only",
            else => try std.fmt.allocPrint(arena, "{s} could not be written ({s})", .{ target.path, @errorName(err) }),
        };
        return result;
    };
    // A sprite or an emitter drawing the old file shows the new one.
    if (session.renderer) |renderer| renderer.invalidateAsset(target.path);

    result.path = target.path;
    result.remade = target.remade;
    result.width = params.size;
    result.height = params.size;
    result.bytes = file.len;
    result.coverage = coverage(rgba);
    const source = switch (params.shape) {
        .star => try std.fmt.allocPrint(arena, made_by ++ " (star, {d} points, {d} px)", .{ params.points, params.size }),
        .puff => try std.fmt.allocPrint(arena, made_by ++ " (puff, seed {d}, {d} px)", .{ params.seed, params.size }),
        else => try std.fmt.allocPrint(arena, made_by ++ " ({s}, {d} px)", .{ @tagName(params.shape), params.size }),
    };
    result.credited = try credit(session, target.path, source);
    log.info("make_texture: {s} ({s}, {d} px, coverage {d:.2})", .{ target.path, @tagName(params.shape), params.size, result.coverage });

    if (request.checkpoint) {
        const caption = if (target.remade)
            try std.fmt.allocPrint(arena, "Made {s} again", .{target.path})
        else
            try std.fmt.allocPrint(arena, "Made texture {s}", .{target.path});
        const done = session.ops().checkpoint(session.allocator, .{ .summary = caption, .kind = .direct_edit }) catch |err| {
            log.warn("make_texture: no checkpoint ({s}); the file is still there", .{@errorName(err)});
            return result;
        };
        Session.freeCheckpointResult(session.allocator, done);
    }
    return result;
}

/// Set `request`'s fields from a JSON object (the CLI's and `/`'s
/// `--params`): `size`, `color` (three or four 0-1 numbers), `softness`,
/// `points`, `seed`. Null when it applied, else what is wrong in words.
pub fn applyParams(arena: Allocator, text: []const u8, request: *api.MakeTextureRequest) error{OutOfMemory}!?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return "params: not JSON";
    if (parsed != .object) return "params: an object ({\"size\": 64, \"color\": [1, 0.8, 0.2, 1]})";
    var fields = parsed.object.iterator();
    while (fields.next()) |field| {
        const key = field.key_ptr.*;
        const value = field.value_ptr.*;
        const whole: ?*u32 = if (std.mem.eql(u8, key, "size"))
            &request.size
        else if (std.mem.eql(u8, key, "points"))
            &request.points
        else if (std.mem.eql(u8, key, "seed"))
            &request.seed
        else
            null;
        if (whole) |slot| {
            if (value != .integer or value.integer < 0 or value.integer > std.math.maxInt(u32))
                return try std.fmt.allocPrint(arena, "params.{s}: a whole number", .{key});
            slot.* = @intCast(value.integer);
        } else if (std.mem.eql(u8, key, "softness")) {
            request.softness = numberOf(value) orelse return "params.softness: a number";
        } else if (std.mem.eql(u8, key, "color")) {
            const items = if (value == .array) value.array.items else return "params.color: [r, g, b] or [r, g, b, a]";
            if (items.len != 3 and items.len != 4) return "params.color: [r, g, b] or [r, g, b, a]";
            var color: [4]f32 = .{ 1, 1, 1, 1 };
            for (items, 0..) |item, index| color[index] = numberOf(item) orelse return "params.color: [r, g, b] or [r, g, b, a]";
            request.color = color;
        } else {
            return try std.fmt.allocPrint(arena, "params: \"{s}\" is not one of size, color, softness, points, seed", .{key});
        }
    }
    return null;
}

fn numberOf(value: std.json.Value) ?f32 {
    return switch (value) {
        .float => |number| @floatCast(number),
        .integer => |number| @floatFromInt(number),
        else => null,
    };
}

/// The request as `Params`, or null with `result.refused` saying what is wrong.
fn check(arena: Allocator, request: api.MakeTextureRequest, result: *api.MadeTexture) error{OutOfMemory}!?Params {
    const shape = std.meta.stringToEnum(Shape, request.shape) orelse {
        result.refused = try std.fmt.allocPrint(arena, "shape: \"{s}\" is not one of {s}", .{ request.shape, shape_list });
        return null;
    };
    if (request.size < min_size or request.size > max_size) {
        result.refused = try std.fmt.allocPrint(arena, "size: {d} is outside {d}-{d} pixels", .{ request.size, min_size, max_size });
        return null;
    }
    for (request.color) |channel| {
        if (!(channel >= 0 and channel <= 1)) {
            result.refused = "color: each of r, g, b, a is 0-1 ([1, 0.8, 0.2, 1])";
            return null;
        }
    }
    if (!(request.softness >= 0 and request.softness <= 1)) {
        result.refused = "softness: 0 is a hard edge, 1 a fade from the centre; nothing outside 0-1";
        return null;
    }
    if (request.points < 2 or request.points > 12) {
        result.refused = try std.fmt.allocPrint(arena, "points: a star has 2-12, not {d}", .{request.points});
        return null;
    }
    return .{
        .shape = shape,
        .size = request.size,
        .color = request.color,
        .softness = request.softness,
        .points = request.points,
        .seed = request.seed,
    };
}

const Target = struct { path: []const u8, remade: bool };

/// The caller's path (replacing only a file `make_texture` made), or the
/// first free `assets/textures/<shape>.png`, `<shape>_2.png`, ….
fn targetPath(session: *Session, arena: Allocator, result: *api.MadeTexture, requested: []const u8, stem: []const u8) api.Error!?Target {
    if (requested.len == 0) {
        var attempt: u32 = 1;
        while (attempt < 1000) : (attempt += 1) {
            const candidate = if (attempt == 1)
                try std.fmt.allocPrint(arena, "{s}/{s}.png", .{ textures_dir, stem })
            else
                try std.fmt.allocPrint(arena, "{s}/{s}_{d}.png", .{ textures_dir, stem, attempt });
            if (!session.project.exists(candidate)) return .{ .path = candidate, .remade = false };
        }
        result.refused = try std.fmt.allocPrint(arena, "{s}/ already holds a thousand {s} files: give a path", .{ textures_dir, stem });
        return null;
    }
    const path = try canonicalPng(arena, requested) orelse {
        result.refused = try std.fmt.allocPrint(arena, "path: \"{s}\" is not a .png under assets/ (assets/textures/spark.png)", .{requested});
        return null;
    };
    if (!session.project.exists(path)) return .{ .path = path, .remade = false };
    if (!try madeHere(session, path)) {
        result.refused = try std.fmt.allocPrint(arena, "{s} is already there and was not made by make_texture: pick another path", .{path});
        return null;
    }
    return .{ .path = path, .remade = true };
}

/// `path` as `assets/…/x.png` (forward slashes, `assets/` added as an
/// import adds it), or null when it is not a PNG that stays inside `assets/`.
fn canonicalPng(arena: Allocator, path: []const u8) error{OutOfMemory}!?[]const u8 {
    if (asset_path.escapesProject(path)) return null;
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const normalized = asset_path.normalize(&buffer, path) orelse return null;
    if (asset_path.escapesProject(normalized)) return null;
    if (std.mem.indexOf(u8, normalized, "//") != null) return null;
    if (!std.ascii.endsWithIgnoreCase(normalized, ".png")) return null;
    if (std.fs.path.basenamePosix(normalized).len <= ".png".len) return null;
    return try arena.dupe(u8, normalized);
}

/// Whether `credits.json` says `make_texture` made `path`.
fn madeHere(session: *Session, path: []const u8) error{OutOfMemory}!bool {
    var diag = credits_mod.Diag{};
    var credits = credits_mod.read(session.allocator, &session.project, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer credits.deinit();
    const entry = credits.find(path) orelse return false;
    return std.mem.startsWith(u8, entry.source, made_by);
}

/// Record the file in `credits.json` as made for this game. Whether it was.
fn credit(session: *Session, path: []const u8, source: []const u8) error{OutOfMemory}!bool {
    var diag = credits_mod.Diag{};
    var credits = credits_mod.read(session.allocator, &session.project, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.warn("make_texture: {s} unreadable ({s}); no credit", .{ credits_mod.file_name, diag.message() });
            return false;
        },
    };
    defer credits.deinit();
    const title = std.fs.path.stem(std.fs.path.basenamePosix(path));
    credits.set(.{ .path = path, .title = title, .source = source, .license = "own" }, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    credits_mod.write(session.allocator, &session.project, &credits) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return true;
}

/// The fraction of pixels with any alpha.
pub fn coverage(rgba: []const u8) f32 {
    var lit: usize = 0;
    var index: usize = 3;
    while (index < rgba.len) : (index += 4) {
        if (rgba[index] > 0) lit += 1;
    }
    return @as(f32, @floatFromInt(lit)) / @as(f32, @floatFromInt(rgba.len / 4));
}

/// The pixels, RGBA8, rows top to bottom: the colour everywhere, the
/// shape's alpha times the colour's.
pub fn draw(allocator: Allocator, params: Params) error{OutOfMemory}![]u8 {
    const size = params.size;
    const rgba = try allocator.alloc(u8, @as(usize, size) * size * 4);
    const half: f32 = @as(f32, @floatFromInt(size)) / 2;
    // One pixel, in the units where the square's edge is 1 from its centre.
    const pixel = 1 / half;
    var row: u32 = 0;
    while (row < size) : (row += 1) {
        var column: u32 = 0;
        while (column < size) : (column += 1) {
            const u = (@as(f32, @floatFromInt(column)) + 0.5) / half - 1;
            const v = (@as(f32, @floatFromInt(row)) + 0.5) / half - 1;
            const shape_alpha = alphaAt(params, u, v, pixel);
            const at = (@as(usize, row) * size + column) * 4;
            for (0..3) |channel| rgba[at + channel] = byte(params.color[channel]);
            rgba[at + 3] = byte(shape_alpha * params.color[3]);
        }
    }
    return rgba;
}

/// The shape's alpha at `(u, v)`: -1..1 across, `v` down.
fn alphaAt(params: Params, u: f32, v: f32, pixel: f32) f32 {
    const distance = @sqrt(u * u + v * v);
    return switch (params.shape) {
        .dot => edge(distance, params.softness, pixel),
        .ring => {
            // A band 0.45-0.95 from the centre.
            const band = 0.25;
            return edge(@abs(distance - 0.7) / band, params.softness, pixel / band);
        },
        .star => {
            // Points at 0 (straight up), 1/points of a turn apart.
            const angle = std.math.atan2(u, -v);
            const lobe = std.math.pow(f32, @abs(@cos(@as(f32, @floatFromInt(params.points)) * angle / 2)), 3);
            const inner = 0.3;
            const reach = inner + (1 - inner) * lobe;
            return edge(distance / reach, params.softness, pixel / reach);
        },
        .gradient => 1 - (v + 1) / 2,
        .puff => {
            const noise = fractalNoise(u, v, params.seed);
            const reach = 0.65 + 0.35 * noise;
            return edge(distance / reach, @max(params.softness, 0.35), pixel / reach) * (0.6 + 0.4 * noise);
        },
    };
}

/// 1 inside, 0 past 1, fading over `softness` (never sharper than a pixel,
/// so a hard edge is still smooth).
fn edge(t: f32, softness: f32, pixel: f32) f32 {
    const feather = @max(softness, pixel);
    return 1 - smoothstep(1 - feather, 1, t);
}

fn smoothstep(low: f32, high: f32, x: f32) f32 {
    const t = std.math.clamp((x - low) / (high - low), 0, 1);
    return t * t * (3 - 2 * t);
}

fn byte(value: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
}

/// Three octaves of value noise, 0-1, the same for the same seed.
fn fractalNoise(u: f32, v: f32, seed: u32) f32 {
    var total: f32 = 0;
    var weight: f32 = 0.5;
    var scale: f32 = 3;
    var octave: u32 = 0;
    while (octave < 3) : (octave += 1) {
        total += weight * valueNoise(u * scale, v * scale, seed +% octave *% 7919);
        weight *= 0.5;
        scale *= 2;
    }
    return total / 0.875;
}

fn valueNoise(x: f32, y: f32, seed: u32) f32 {
    const cell_x = @floor(x);
    const cell_y = @floor(y);
    const fx = x - cell_x;
    const fy = y - cell_y;
    const ix: i32 = @intFromFloat(cell_x);
    const iy: i32 = @intFromFloat(cell_y);
    const sx = fx * fx * (3 - 2 * fx);
    const sy = fy * fy * (3 - 2 * fy);
    const top = lerp(lattice(ix, iy, seed), lattice(ix + 1, iy, seed), sx);
    const bottom = lerp(lattice(ix, iy + 1, seed), lattice(ix + 1, iy + 1, seed), sx);
    return lerp(top, bottom, sy);
}

fn lattice(x: i32, y: i32, seed: u32) f32 {
    var hash: u32 = @as(u32, @bitCast(x)) *% 0x27d4eb2d ^ @as(u32, @bitCast(y)) *% 0x165667b1 ^ seed *% 0x9e3779b9;
    hash ^= hash >> 15;
    hash *%= 0x85ebca6b;
    hash ^= hash >> 13;
    return @as(f32, @floatFromInt(hash & 0xffff)) / 65535;
}

fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

test {
    _ = @import("texture_ops_tests.zig");
}
