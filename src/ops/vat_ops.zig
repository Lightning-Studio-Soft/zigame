//! **`bake_vat`** (docs/SCALE.md → "Vertex animation"): a model's clips baked
//! to vertex animation exactly as a crowd with that `model` will draw them
//! (`assets/vat.zig`, the file read with its import sidecar the way the
//! renderer's cache reads it), and reported — vertices, triangles, each
//! clip's frames, the bytes the GPU will hold, the box every frame fits in,
//! how long the bake took. Nothing is written: the bake is a pure function of
//! the file and the clip names, made again by the renderer when a crowd first
//! draws. What the agent checks before it hands a crowd a model ("will this
//! model bake? how heavy is a million of it?").
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const gltf = @import("../assets/gltf.zig");
const vat = @import("../assets/vat.zig");
const asset_path = @import("../assets/asset_path.zig");
const import_settings = @import("../assets/import_settings.zig");
const kept_clips = @import("../animation/kept_clips.zig");
const bench = @import("../harness/bench.zig");
const log = @import("../util/log.zig").scoped(.assets);

const Session = ops_mod.Session;
const Allocator = std.mem.Allocator;

/// The most clip names one request bakes (a crowd plays two).
pub const max_clips: usize = 16;

/// **`bake_vat`**: bake `request.model`'s clips (all of them, or the
/// comma-separated `request.clips`) at `request.fps` and report the bake.
/// Everything in the result is allocated with `allocator`; free with `free`.
pub fn bake(session: *Session, allocator: Allocator, request: api.BakeVatRequest) api.Error!api.BakeVatResult {
    const reference = asset_path.parseRef(request.model);
    if (reference.path.len == 0 or !asset_path.isAssetRef(request.model) or asset_path.escapesProject(reference.path)) {
        log.err("bake_vat: \"{s}\" is not a model under assets/ (assets/x.glb)", .{request.model});
        return error.NotFound;
    }
    if (!(request.fps >= 1 and request.fps <= 120)) {
        log.err("bake_vat: fps is 1 to 120 frames a second, not {d}", .{request.fps});
        return error.InvalidField;
    }
    var names: [max_clips][]const u8 = undefined;
    var name_count: usize = 0;
    var split = std.mem.splitScalar(u8, request.clips, ',');
    while (split.next()) |raw| {
        const name = std.mem.trim(u8, raw, " ");
        if (name.len == 0) continue;
        if (name_count == max_clips) {
            log.err("bake_vat: at most {d} clips at once", .{max_clips});
            return error.InvalidField;
        }
        names[name_count] = name;
        name_count += 1;
    }

    const absolute = session.project.resolve(allocator, reference.path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.err("bake_vat: {s} is not inside the project", .{reference.path});
            return error.NotFound;
        },
    };
    defer allocator.free(absolute);
    var model = gltf.loadFile(allocator, absolute, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ReadFailed => {
            log.err("bake_vat: {s} does not exist or cannot be read", .{reference.path});
            return error.NotFound;
        },
        else => {
            log.err("bake_vat: {s} is not a model this engine reads ({s})", .{ reference.path, @errorName(err) });
            return error.InvalidField;
        },
    };
    defer model.deinit();
    model.applyImport(import_settings.read(allocator, &session.project, reference.path).modelImport()) catch |err| {
        log.err("bake_vat: {s}: its import settings could not be applied ({s})", .{ reference.path, @errorName(err) });
        return error.InvalidField;
    };
    try kept_clips.addTo(.disk, allocator, absolute, reference.path, &model);
    for (names[0..name_count]) |name| {
        if (model.findAnimation(name) == null) {
            log.err("bake_vat: {s} has no clip named \"{s}\"", .{ reference.path, name });
            return error.NotFound;
        }
    }

    var clock = bench.Stopwatch.start(session.io);
    var baked = vat.bake(allocator, &model, .{ .fps = request.fps, .clips = names[0..name_count] }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.err("bake_vat: {s} does not bake ({s})", .{ reference.path, @errorName(err) });
            return error.InvalidField;
        },
    };
    defer baked.deinit();
    const elapsed = clock.lap();

    const clips = try allocator.alloc(api.BakedClip, baked.clips.len);
    var filled: usize = 0;
    errdefer {
        for (clips[0..filled]) |clip| allocator.free(clip.name);
        allocator.free(clips);
    }
    for (baked.clips, clips) |source, *clip| {
        clip.* = .{ .name = try allocator.dupe(u8, source.name), .first = source.first, .frames = source.frames, .duration = source.duration };
        filled += 1;
    }
    return .{
        .vertices = baked.vertexCount(),
        .triangles = @intCast(baked.indices.len / 3),
        .frames = baked.frame_count,
        .fps = baked.fps,
        .bytes = baked.frameBytes().len,
        .clips = clips,
        .bounds_min = baked.bounds_min,
        .bounds_max = baked.bounds_max,
        .ms = @as(f64, @floatFromInt(elapsed)) / 1e6,
    };
}

/// Free what `bake` returned.
pub fn free(allocator: Allocator, result: api.BakeVatResult) void {
    for (result.clips) |clip| allocator.free(clip.name);
    allocator.free(result.clips);
}

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// `bake_vat` (docs/SCALE.md -> "Vertex animation"): a model's clips baked
/// as a crowd draws them, reported. Free with `freeBakeVat`.
pub fn opBakeVat(ctx: *anyopaque, allocator: Allocator, request: api.BakeVatRequest) api.Error!api.BakeVatResult {
    return bake(from(ctx), allocator, request);
}

/// Free what `bake_vat` returned.
pub fn freeBakeVat(allocator: Allocator, result: api.BakeVatResult) void {
    free(allocator, result);
}
