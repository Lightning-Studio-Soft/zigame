//! `transform` and `select` through the ops door: what a gizmo drag, a nudge
//! key and "make THIS one red" all reach. No git, no GPU — a project in a
//! temporary directory is enough.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const math = @import("../math/vec.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

test "duplicate remaps internal entity links and keeps references outside the copied subtree" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const root = try fixture.spawnAt("Rig", .{ 0, 0, 0 });
    const child = try fixture.spawnAt("Aim", .{ 1, 0, 0 });
    const outside = try fixture.spawnAt("Outside", .{ 2, 0, 0 });
    try fixture.session.world.setParent(child, root);
    const FollowCamera = @import("../components/follow_camera.zig").FollowCamera;
    const Mover = @import("../components/mover.zig").Mover;
    try fixture.session.world.setComponent(root, FollowCamera, .{ .target = child });
    try fixture.session.world.setComponent(child, FollowCamera, .{ .target = root });
    try fixture.session.world.setComponent(child, Mover, .{ .target = outside });
    const copies = try fixture.ops().duplicate(allocator, &.{root});
    defer allocator.free(copies);
    const copied_root = copies[0];
    const copied_child = fixture.session.world.getChildren(copied_root).?[0];
    try expectEqual(copied_child, fixture.session.world.getComponent(copied_root, FollowCamera).?.target);
    try expectEqual(copied_root, fixture.session.world.getComponent(copied_child, FollowCamera).?.target);
    try expectEqual(outside, fixture.session.world.getComponent(copied_child, Mover).?.target);
    try expectEqual(child, fixture.session.world.getComponent(root, FollowCamera).?.target);
    try expectEqual(root, fixture.session.world.getComponent(child, FollowCamera).?.target);
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    fn spawnAt(self: *Fixture, name: []const u8, position: [3]f32) !Entity {
        const json = try std.fmt.allocPrint(allocator, "{{\"Transform\":{{\"position\":[{d},{d},{d}]}}}}", .{ position[0], position[1], position[2] });
        defer allocator.free(json);
        return self.ops().spawn(.{ .name = name, .components_json = json });
    }

    fn localOf(self: *Fixture, entity: Entity) components.Transform {
        return hierarchy.localTransform(&self.session.world, entity);
    }

    fn worldOf(self: *Fixture, entity: Entity) components.Transform {
        return hierarchy.worldTransform(&self.session.world, entity);
    }

    /// How many events the trace holds right now (a `transform` must add none).
    fn eventCount(self: *Fixture) !usize {
        const records = try self.ops().events(allocator, .{ .max = 1000 });
        defer Session.freeEventRecords(allocator, records);
        return records.len;
    }
};

fn expectVecApprox(wanted: [3]f32, actual: math.Vec) !void {
    // A runtime index into a `@Vector` is not allowed on this Zig master: copy
    // it into an array first (the same fix `math/vec.zig` documents).
    const lanes: [4]f32 = actual;
    for (wanted, lanes[0..3]) |value, lane| {
        try std.testing.expectApproxEqAbs(value, lane, 1e-4);
    }
}

test "a delta moves each of three entities and records nothing itself" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();

    const first = try fixture.spawnAt("A", .{ 0, 0, 0 });
    const second = try fixture.spawnAt("B", .{ 1, 1, 1 });
    const third = try fixture.spawnAt("C", .{ -3, 2, 5 });
    const events_before = try fixture.eventCount();
    const history_before = fixture.session.historyRevision();

    try ops.transform(.{ .entities = &.{ first, second, third }, .position = .{ 0, 2, 0 } });

    try expectVecApprox(.{ 0, 2, 0 }, fixture.localOf(first).position);
    try expectVecApprox(.{ 1, 3, 1 }, fixture.localOf(second).position);
    try expectVecApprox(.{ -3, 4, 5 }, fixture.localOf(third).position);

    // It is one stroke of a longer piece of work: the caller decides when that
    // work is finished and checkpoints it.
    try expectEqual(events_before, try fixture.eventCount());
    try expectEqual(history_before, fixture.session.historyRevision());
}

test "a transform or an instance placement that is not a finite number is refused, and nothing moves" {
    // 1e39 from a JSON argument narrows to an f32 infinity; the scene writer
    // then saved it as 0 — the silent change `set_component` already refuses.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const first = try fixture.spawnAt("A", .{ 1, 2, 3 });
    const infinity = std.math.inf(f32);
    try std.testing.expectError(error.InvalidField, ops.transform(.{ .entities = &.{first}, .position = .{ infinity, 0, 0 } }));
    try std.testing.expectError(error.InvalidField, ops.transform(.{ .entities = &.{first}, .mode = .absolute, .scale = .{ 1, std.math.nan(f32), 1 } }));
    try std.testing.expectError(error.InvalidField, ops.transform(.{ .entities = &.{first}, .rotation = .{ 0, -infinity, 0 } }));
    try expectVecApprox(.{ 1, 2, 3 }, fixture.localOf(first).position);
    try std.testing.expect(std.math.isFinite(fixture.localOf(first).scale[1]));
}

test "a delta multiplies the scale and leaves the rest alone" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const crate = try fixture.spawnAt("Crate", .{ 4, 0, 0 });

    try ops.transform(.{ .entities = &.{crate}, .scale = .{ 2, 2, 2 } });
    try expectVecApprox(.{ 2, 2, 2 }, fixture.localOf(crate).scale);
    // Twice again is four times, not three: a scale delta is a factor.
    try ops.transform(.{ .entities = &.{crate}, .scale = .{ 2, 2, 2 } });
    try expectVecApprox(.{ 4, 4, 4 }, fixture.localOf(crate).scale);
    // And nothing else moved.
    try expectVecApprox(.{ 4, 0, 0 }, fixture.localOf(crate).position);
}

test "absolute replaces only what it is given" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const crate = try fixture.spawnAt("Crate", .{ 4, 5, 6 });
    try ops.transform(.{ .entities = &.{crate}, .scale = .{ 3, 3, 3 } });

    try ops.transform(.{ .entities = &.{crate}, .mode = .absolute, .position = .{ 0, 0, 0 } });
    try expectVecApprox(.{ 0, 0, 0 }, fixture.localOf(crate).position);
    try expectVecApprox(.{ 3, 3, 3 }, fixture.localOf(crate).scale);
}

test "a world-space move lands where it was asked to, inside a rotated parent" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();

    const parent = try fixture.spawnAt("Parent", .{ 0, 0, 0 });
    // A quarter turn about Y: the parent's local X now points along world -Z.
    try ops.transform(.{ .entities = &.{parent}, .mode = .absolute, .rotation = .{ 0, 90, 0 } });
    const child = try fixture.spawnAt("Child", .{ 0, 0, 0 });
    try ops.reparent(.{ .entity = child, .parent = parent, .keep_world = true });

    try ops.transform(.{ .entities = &.{child}, .position = .{ 1, 0, 0 } });
    // World space means world space: one metre along the SCENE's X.
    try expectVecApprox(.{ 1, 0, 0 }, fixture.worldOf(child).position);
    // Which, under a parent turned 90° about Y, is not a local X of 1.
    try expect(@abs(fixture.localOf(child).position[0]) < 0.5);

    // The local door moves it along the PARENT's axes instead.
    try ops.transform(.{ .entities = &.{child}, .space = .local, .mode = .absolute, .position = .{ 1, 0, 0 } });
    try expectVecApprox(.{ 1, 0, 0 }, fixture.localOf(child).position);
    try expect(@abs(fixture.worldOf(child).position[0]) < 0.5);
}

test "transform refuses an empty request and a dead entity" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const crate = try fixture.spawnAt("Crate", .{ 0, 0, 0 });

    try expectError(error.InvalidField, ops.transform(.{ .entities = &.{crate} }));
    try expectError(error.InvalidField, ops.transform(.{ .entities = &.{}, .position = .{ 1, 0, 0 } }));
    try ops.destroy(crate);
    try expectError(error.NotFound, ops.transform(.{ .entities = &.{crate}, .position = .{ 1, 0, 0 } }));
}

test "the selection round-trips with names and defaults its primary" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const first = try fixture.spawnAt("A", .{ 0, 0, 0 });
    const second = try fixture.spawnAt("B", .{ 0, 0, 0 });

    const empty = try ops.getSelection(allocator);
    defer Session.freeSelection(allocator, empty);
    try expectEqual(@as(usize, 0), empty.entities.len);
    try expect(empty.primary == null);

    try ops.select(.{ .entities = &.{ first, second } });
    const selection = try ops.getSelection(allocator);
    defer Session.freeSelection(allocator, selection);
    try expectEqual(@as(usize, 2), selection.entities.len);
    // No primary given: the first of the set.
    try expectEqual(@as(?Entity, first), selection.primary);
    try std.testing.expectEqualStrings("A", selection.names[0]);
    try std.testing.expectEqualStrings("B", selection.names[1]);

    try ops.select(.{ .entities = &.{ first, second }, .primary = second });
    const focused = try ops.getSelection(allocator);
    defer Session.freeSelection(allocator, focused);
    try expectEqual(@as(?Entity, second), focused.primary);

    // The primary has to be in the set, and a dead entity cannot be selected.
    try expectError(error.InvalidField, ops.select(.{ .entities = &.{first}, .primary = second }));
    try ops.destroy(second);
    try expectError(error.NotFound, ops.select(.{ .entities = &.{ first, second } }));
}

test "a destroyed entity leaves the selection on the next read, not with an error" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.ops();
    const first = try fixture.spawnAt("A", .{ 0, 0, 0 });
    const second = try fixture.spawnAt("B", .{ 0, 0, 0 });
    try ops.select(.{ .entities = &.{ first, second }, .primary = second });

    // A selection is a person's pointer, and it goes stale.
    try ops.destroy(second);
    const selection = try ops.getSelection(allocator);
    defer Session.freeSelection(allocator, selection);
    try expectEqual(@as(usize, 1), selection.entities.len);
    try expectEqual(@as(?Entity, first), selection.primary);

    try ops.select(.{ .entities = &.{} });
    const cleared = try ops.getSelection(allocator);
    defer Session.freeSelection(allocator, cleared);
    try expectEqual(@as(usize, 0), cleared.entities.len);
    try expect(cleared.primary == null);
}
