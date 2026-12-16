const std = @import("std");
const demo = @import("demo.zig");
const ops_mod = @import("../ops/ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "the demo scene, written into a project, opens with its 100,000 units standing, checks clean, and its walls are in the field" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    // `zig build fixtures -- --crowd <project>` is this call.
    try demo.writeProject(std.testing.io, allocator, root);
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    session.crowds.threads = 4;
    try session.ops().loadScene(demo.scene_path);

    const stats = try session.ops().crowdStats(allocator);
    defer Session.freeCrowdStats(allocator, stats);
    try expectEqual(@as(usize, 1), stats.crowds.len);
    try expectEqual(demo.units, stats.crowds[0].alive);
    try expectEqual(@as(u32, 220 * 220), stats.crowds[0].field_cells);
    // The swarm starts west of the walls (x = 40): nobody spawned past them.
    const rows = &session.crowds.instanceOf(7).?.sim.units;
    for (rows.x[0..rows.count]) |value| try expect(value < 22);

    const field = &session.crowds.instanceOf(7).?.sim.field;
    try expect(field.isBlocked(field.cellOf(40, -20).?));
    try expect(field.isBlocked(field.cellOf(40, 20).?));
    try expect(!field.isBlocked(field.cellOf(40, 0).?));
    try expect(field.isBlocked(field.cellOf(95, 10).?));
    try expect(field.isTarget(field.cellOf(150, 0).?));
    // Integrated while stopped: a unit at the spawn already knows its way east.
    try expect(field.rebuilds >= 1);
    const from_swarm = field.directionAt(field.cellOf(-60, 0).?);
    try expect(from_swarm[0] > 0);

    const check = try session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, check);
    for (check.diagnostics) |diagnostic| {
        if (diagnostic.severity == .err) {
            std.debug.print("demo scene: {s}\n", .{diagnostic.message});
            return error.DemoSceneHasErrors;
        }
    }
}

test "the million demo opens with 250,000 swarmlings standing, three followers each, the mid level past 24 m, cards past 120 m, and checks clean" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    try demo.writeProject(std.testing.io, allocator, root);
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    session.crowds.threads = 4;
    try session.ops().loadScene(demo.million_path);

    const stats = try session.ops().crowdStats(allocator);
    defer Session.freeCrowdStats(allocator, stats);
    try expectEqual(@as(usize, 1), stats.crowds.len);
    try expectEqual(demo.million_units, stats.crowds[0].alive);
    const settings = session.world.getComponent(7, @import("../components/mod.zig").Crowd).?;
    try expectEqual(demo.million_followers, settings.followers);
    try expectEqual(@as(u32, 1_000_000), stats.crowds[0].alive * (settings.followers + 1));
    try expectEqual(@as(f32, 120), settings.impostor_distance);
    // Swarmfall's creature in its own look, every clip it plays, and its mid
    // level past 24 m (docs/SCALE.md), both files written
    // beside the scene.
    try std.testing.expectEqualStrings(demo.model_path, settings.getModel());
    try std.testing.expectEqualStrings(demo.lod_model_path, settings.getLodModel());
    try expectEqual(@as(f32, 24), settings.lod_distance);
    try std.testing.expectEqualStrings("walk", settings.getWalkClip());
    try std.testing.expectEqualStrings("idle", settings.getIdleClip());
    try std.testing.expectEqualStrings("attack", settings.getAttackClip());
    try std.testing.expectEqualStrings("climb", settings.getClimbClip());
    try expectEqual(@import("../components/mod.zig").Crowd.Look.model, settings.look);
    try expectEqual(@as(f32, 0.7), settings.unit_height);
    for ([_][]const u8{ demo.model_path, demo.lod_model_path }) |relative| {
        const absolute = try std.fs.path.join(allocator, &.{ root, relative });
        defer allocator.free(absolute);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, absolute, allocator, .limited(1 << 20));
        defer allocator.free(bytes);
        try expect(std.mem.startsWith(u8, bytes, "glTF"));
    }
    const rows = &session.crowds.instanceOf(7).?.sim.units;
    for (rows.x[0..rows.count]) |value| try expect(value < 78);

    const check = try session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, check);
    for (check.diagnostics) |diagnostic| {
        if (diagnostic.severity == .err) {
            std.debug.print("million demo: {s}\n", .{diagnostic.message});
            return error.DemoSceneHasErrors;
        }
    }
}

/// Whether world point `point` lands inside the frame of the scene's
/// camera at `aspect` (the editor's preview is about 1.25, a 1080p game 1.78).
fn inFrame(session: *Session, point: [3]f32, aspect: f32) bool {
    const math = @import("../math/vec.zig");
    const components = @import("../components/mod.zig");
    const transform = session.world.getComponent(0, components.Transform).?.*;
    const camera = session.world.getComponent(0, components.CameraComponent).?.*;
    const view = math.lookAtRh(transform.position, transform.position + transform.forward(), transform.up());
    const projection = math.perspectiveFovRh(math.toRadians(camera.fov), aspect, camera.near, camera.far);
    const clip: [4]f32 = math.mul(math.vec4(point[0], point[1], point[2], 1), math.mul(view, projection));
    if (!(clip[3] > 0)) return false;
    return @abs(clip[0] / clip[3]) <= 1 and @abs(clip[1] / clip[3]) <= 1;
}

test "the million demo's camera frames the whole swarm's road: the spawn disc, the gap and the base, in the editor's preview and at 16:9" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    try demo.writeProject(std.testing.io, allocator, root);
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    session.crowds.threads = 2;
    try session.ops().loadScene(demo.million_path);
    // The live drive found the old camera losing the swarm once it reached the
    // base (every unit culled after a minute in the editor's preview).
    for ([_]f32{ 1.25, 16.0 / 9.0 }) |aspect| {
        for ([_][3]f32{ .{ -150, 0, 0 }, .{ 70, 0, 0 }, .{ -40, 0, -110 }, .{ -40, 0, 110 }, .{ 80, 0, 0 }, .{ 200, 0, 0 }, .{ 200, 6, 0 } }) |point| {
            if (!inFrame(session, point, aspect)) {
                std.debug.print("million demo camera: ({d}, {d}, {d}) is out of the frame at aspect {d:.2}\n", .{ point[0], point[1], point[2], aspect });
                return error.OutOfFrame;
            }
        }
    }
}
