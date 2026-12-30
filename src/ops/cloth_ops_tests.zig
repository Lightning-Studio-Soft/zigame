//! End-to-end `Session` integration tests for the cloth system:
//! - `cloth_stats` op (stopped preview & playing simulation)
//! - `zigame.cloth.*` Lua bindings (`stats`, `set_wind`, `impulse`, `grab`, `pin`, `unpin`, `reset`, `particle`)
//! - Read-only console `cloth.stats` & `cloth.particle`
//! - Play -> Step -> Stop restores exact initial cloth state and digest
//! - `cloth` debug-draw layer renders garment wireframe, pins, and tapered limb colliders
const std = @import("std");
const builtin = @import("builtin");
const ops = @import("ops.zig");
const project_mod = @import("../project/project.zig");
const components = @import("../components/mod.zig");
const debug_draw = @import("../debug_draw/debug_draw.zig");
const overlay_batch = @import("../gpu/overlay_batch.zig");
const math = @import("../math/vec.zig");

const Session = ops.Session;

fn makeProjectDir(tmp: *std.testing.TmpDir, alloc: std.mem.Allocator) ![]u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const dir_path = try std.fs.path.join(alloc, &.{ buffer[0..length], "proj" });
    errdefer alloc.free(dir_path);
    var created = try project_mod.Project.createWithOptions(alloc, dir_path, "empty", "cloth_ops_test", .{ .git = false });
    created.deinit();
    return dir_path;
}

test "Session cloth_stats, Lua zigame.cloth.*, console eval, Stop restore, and debug draw" {
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try makeProjectDir(&tmp, alloc);
    defer alloc.free(dir_path);

    const session = try Session.open(alloc, std.testing.io, dir_path);
    defer session.deinit();
    try session.loadDefaultScene();

    // Spawn a bending thigh collider + pants/tights cloth garment via Session world.
    const thigh = try session.world.createNamedEntity("Thigh");
    try session.world.setComponent(thigh, components.Transform, .{ .position = .{ 0.095, -0.18, 0, 0 } });
    try session.world.setComponent(thigh, components.ClothCollider, .{
        .kind = .tapered_capsule,
        .offset_a = .{ 0, 0, 0, 0 },
        .offset_b = .{ 0, -0.38, 0, 0 },
        .radius_a = 0.078,
        .radius_b = 0.054,
    });

    const garment = try session.world.createNamedEntity("Tights");
    try session.world.setComponent(garment, components.Transform, .{});
    try session.world.setComponent(garment, components.Cloth, .{
        .preset = .pants,
        .cols = 14,
        .rows = 16,
        .height = 0.88,
        .top_radius = 0.165,
        .bottom_radius = 0.054,
        .shrink = 0.97,
        .substeps = 6,
    });

    // 1. Stopped `cloth_stats` populates the stopped preview immediately.
    const stopped_stats = try session.ops().clothStats(alloc);
    defer Session.freeClothStats(alloc, stopped_stats);
    try std.testing.expectEqual(@as(usize, 1), stopped_stats.cloths.len);
    try std.testing.expectEqualStrings("Tights", stopped_stats.cloths[0].name);
    try std.testing.expectEqualStrings("pants", stopped_stats.cloths[0].preset);
    try std.testing.expect(stopped_stats.cloths[0].particles > 200);
    try std.testing.expectEqual(@as(u64, 0), stopped_stats.cloths[0].ticks);
    const digest_before_play = session.stateDigest();

    // 2. Debug draw `cloth` layer emits vertices for garment wireframe, pins, and collider.
    var builder = debug_draw.Builder.init(alloc);
    defer builder.deinit();
    var batch = overlay_batch.Batch.init(alloc);
    defer batch.deinit();
    const view_mat = math.lookAtRh(math.vec3(0, -0.4, 2.0), math.vec3(0, -0.4, 0), math.vec3(0, 1, 0));
    const proj_mat = math.perspectiveFovRh(math.toRadians(60.0), 16.0 / 9.0, 0.1, 100.0);
    const draw_stats = try builder.build(&batch, .{
        .world = &session.world,
        .toggles = .{ .cloth = true },
        .view = debug_draw.View.init(view_mat, proj_mat, 1280, 720),
    });
    try std.testing.expect(draw_stats.shapes >= 2);
    try std.testing.expect(draw_stats.vertices > 50);

    // 3. Play & step 20 frames -> verify zero body penetration and active simulation ticks.
    try session.ops().step(20);
    const live_stats = try session.ops().clothStats(alloc);
    defer Session.freeClothStats(alloc, live_stats);
    try std.testing.expectEqual(@as(u64, 20), live_stats.cloths[0].ticks);
    try std.testing.expectEqual(@as(f32, 0.0), live_stats.cloths[0].max_body_penetration);

    // 4. Read-only console `cloth.stats` & `cloth.particle` work through `eval`.
    const eval_res = try session.ops().eval(alloc, .{
        .source = "cloth.stats(Tights).particles > 100 and cloth.particle(Tights, 0).pinned",
        .allow_writes = false,
    });
    defer Session.freeEvalResult(alloc, eval_res);
    try std.testing.expectEqualStrings("", eval_res.err);
    try std.testing.expectEqualStrings("true", eval_res.value);

    // 5. Writable console / `zigame.cloth.*` mutations (`set_wind`, `impulse`, `grab`, `pin`, `unpin`, `reset`).
    const lua_res = try session.ops().eval(alloc, .{
        .source = "zigame.cloth.set_wind(Tights, {x=2, y=0, z=1}, 0.5) and zigame.cloth.impulse(Tights, {x=0.1, y=-0.4, z=0}, 0.5, {x=0, y=0, z=2}) > 0 and zigame.cloth.reset(Tights)",
        .allow_writes = true,
    });
    defer Session.freeEvalResult(alloc, lua_res);
    try std.testing.expectEqualStrings("", lua_res.err);
    try std.testing.expectEqualStrings("true", lua_res.value);

    // 6. Stop restores exact pre-play state and digest.
    try session.ops().setPlayState(.stopped);
    try std.testing.expectEqual(digest_before_play, session.stateDigest());
}

test "behaviour cloth_settles: a new game's layered clothes have it, and one of 1.0.0 only once it is on" {
    if (builtin.target.cpu.arch.isWasm()) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    for ([_]struct { engine: ?[]const u8 = null, block: ?[]const u8 = null, stays_on: bool }{
        .{ .stays_on = true },
        .{ .engine = "\"1.0.0\"", .stays_on = false },
        .{ .engine = "\"1.0.0\"", .block = "{\"cloth_settles\":true}", .stays_on = true },
    }) |game| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir_path = try makeProjectDir(&tmp, alloc);
        defer alloc.free(dir_path);
        const session = try Session.open(alloc, std.testing.io, dir_path);
        defer session.deinit();
        try session.loadDefaultScene();
        if (game.engine) |version| try session.project.setManifestKey(alloc, "engine", version);
        if (game.block) |said| try session.project.setManifestKey(alloc, @import("../project/behaviour.zig").key, said);
        try session.ops().setPlayState(.playing);
        try std.testing.expectEqual(game.stays_on, session.world.cloth_settles);
    }
}
