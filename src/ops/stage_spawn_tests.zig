//! **A stage's model stands in the scene at once** (`stage_spawn.zig`;
//! docs/ASSETS.md → "Side by side"). With the fake Blender held, so what is in
//! the scene is there before one model is made:
//!
//! - The answer to a stage with `spawn` has the entity, and the entity draws
//!   the `.glb` that is not on disk yet. A stage sent again adds no second one.
//! - A list of rows is a copy each, named and answered in the rows' order.
//! - A row `place` would not take starts no Blender and adds nothing.
//! - The renderer is told of a model being made, and told again when it is
//!   there or will not come.
//! - In line (a command) the model comes first, then the entity.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const fixture = @import("gate23/fixture.zig");
const background_tests = @import("blender_background_tests.zig");
const Transform = @import("../math/transform.zig").Transform;

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Caller = background_tests.Caller;
const isFile = background_tests.isFile;
const openSideBySide = background_tests.openSideBySide;
const started = background_tests.started;
const untilStarted = background_tests.untilStarted;

/// `count` entities of the open scene are called `name`.
fn named(session: *Session, name: []const u8) usize {
    var count: usize = 0;
    var entities = session.world.entityIterator();
    while (entities.next()) |entity| {
        if (std.mem.eql(u8, session.world.getName(entity) orelse "", name)) count += 1;
    }
    return count;
}

fn meshOf(session: *Session, entity: api.Entity) []const u8 {
    const renderer = session.world.getComponent(entity, components.MeshRenderer) orelse return "";
    return renderer.getMesh();
}

/// Each request asked and answered in turn, the Blenders held or not.
fn ask(session: *Session, requests: []const api.BlenderRunRequest) !Caller {
    var caller: Caller = .{ .ops = session.threadSafeOps(), .requests = requests };
    errdefer caller.deinit();
    try caller.run(session);
    return caller;
}

/// A renderer that draws nothing and writes down what it is told of assets.
const Told = struct {
    lines: std.ArrayList(u8) = .empty,

    fn renderer(self: *Told) ops_mod.Renderer {
        return .{ .ctx = self, .vtable = &.{ .render = render, .invalidateAsset = invalidate, .expectAsset = expected } };
    }

    fn deinit(self: *Told) void {
        self.lines.deinit(allocator);
    }

    fn render(_: *anyopaque, _: std.mem.Allocator, _: *const @import("../ecs/world.zig").World, _: api.CameraChoice, _: u32, _: u32, _: f32) anyerror![]u8 {
        return error.NotSupported;
    }

    fn invalidate(ctx: *anyopaque, path: []const u8) void {
        const self: *Told = @ptrCast(@alignCast(ctx));
        self.lines.print(allocator, "read {s}\n", .{path}) catch {};
    }

    fn expected(ctx: *anyopaque, path: []const u8, box: gltf.Bounds) void {
        const self: *Told = @ptrCast(@alignCast(ctx));
        self.lines.print(allocator, "box {s} {d:.1} m tall\n", .{ path, box.max[1] - box.min[1] }) catch {};
    }

    fn count(self: *const Told, line: []const u8) usize {
        return std.mem.count(u8, self.lines.items, line);
    }

    fn expectAtLeast(self: *const Told, least: usize, line: []const u8) !void {
        if (self.count(line) >= least) return;
        std.debug.print("\"{s}\" {d} times, not {d} or more, in:\n{s}", .{ line, self.count(line), least, self.lines.items });
        return error.TestUnexpectedResult;
    }
};

test "stage_spawn: the model's entity is in the scene while Blender still works, and a stage sent again adds no second one" {
    var machine = try openSideBySide("stands", 8);
    defer machine.deinit();
    const session = machine.session;
    try fixture.hold(allocator, machine.bin);
    const request: api.BlenderRunRequest = .{
        .stage = "rock",
        .params_json = "{\"seed\": 7}",
        .file = "art/boulder.blend",
        .wait = false,
        .spawn_json = "{\"position\": [2, 0, -1], \"components\": {\"RigidBody\": {\"motion\": \"static\"}}}",
    };
    var first = try ask(session, &.{request});
    defer first.deinit();
    const answer = try first.answers[0];
    try expect(answer.ok and answer.started);
    try expectEqual(@as(usize, 1), answer.spawned.len);
    try expect(!isFile(&machine, "assets/models/boulder.glb"));
    const boulder = answer.spawned[0];
    try expectEqualStrings("Boulder", session.world.getName(boulder).?);
    try expectEqualStrings("assets/models/boulder.glb", meshOf(session, boulder));
    try expectEqual(@as(f32, 2), session.world.getComponent(boulder, Transform).?.position[0]);
    try expect(session.world.getComponent(boulder, components.RigidBody) != null);

    // The same stage with another seed: its model again, and one entity.
    var second = try ask(session, &.{request});
    defer second.deinit();
    const again = try second.answers[0];
    try expect(again.started);
    try expectEqual(@as(usize, 0), again.spawned.len);
    try expect(std.mem.indexOf(u8, again.spawn_note, "draws it already") != null);
    try expectEqual(@as(usize, 1), named(session, "Boulder"));

    try fixture.release(allocator, machine.bin);
    session.blender_jobs.finishAll(session);
    try expect(isFile(&machine, "assets/models/boulder.glb"));
    try expectEqualStrings("assets/models/boulder.glb", meshOf(session, boulder));
}

test "stage_spawn: a list of rows is a copy each, in the rows' order, and a creature plays its idle" {
    var machine = try openSideBySide("copies", 8);
    defer machine.deinit();
    const session = machine.session;
    const requests = [_]api.BlenderRunRequest{
        .{ .stage = "tree", .params_json = "{\"kind\": \"pine\"}", .file = "art/pine.blend", .wait = false, .spawn_json = "[{\"position\": [1, 0, 0]}, {\"name\": \"Old pine\", \"position\": [2, 0, 0]}, {\"position\": [3, 0, 0], \"standing\": true}]" },
        .{ .stage = "creature", .params_json = "{\"preset\": \"fox\", \"name\": \"Vixen\"}", .file = "art/fox.blend", .wait = false, .spawn_json = "{}" },
        .{ .stage = "creature", .params_json = "{\"preset\": \"cat\", \"clips\": [\"run\"]}", .file = "art/cat.blend", .wait = false, .spawn_json = "{}" },
    };
    var caller = try ask(session, &requests);
    defer caller.deinit();
    const pines = (try caller.answers[0]).spawned;
    try expectEqual(@as(usize, 3), pines.len);
    for (pines, [_][]const u8{ "Pine 1", "Old pine", "Pine 3" }, 1..) |pine, name, place| {
        try expectEqualStrings(name, session.world.getName(pine).?);
        const position = session.world.getComponent(pine, Transform).?.position;
        try expectEqual(@as(f32, @floatFromInt(place)), position[0]);
        // Its feet are its origin: nothing lifts it.
        try expectEqual(@as(f32, 0), position[1]);
        try expect(session.world.getComponent(pine, components.Animator) == null);
    }
    const fox = (try caller.answers[1]).spawned[0];
    try expectEqualStrings("Vixen", session.world.getName(fox).?);
    try expectEqualStrings("idle", session.world.getComponent(fox, components.Animator).?.getClip());
    // This one has no idle to play.
    try expect(session.world.getComponent((try caller.answers[2]).spawned[0], components.Animator) == null);
    session.blender_jobs.finishAll(session);
}

test "stage_spawn: a row it cannot take starts no Blender and adds nothing" {
    var machine = try openSideBySide("refused", 8);
    defer machine.deinit();
    const session = machine.session;
    const before = session.world.entityCount();
    const stage: api.BlenderRunRequest = .{ .stage = "rock", .params_json = "{}", .file = "art/rock.blend", .wait = false };
    var requests: [4]api.BlenderRunRequest = @splat(stage);
    requests[0].spawn_json = "{\"name\": \"Rock\", \"postion\": [1, 0, 0]}";
    requests[1].spawn_json = "[{\"name\": \"Rock\"}, 4]";
    requests[2].spawn_json = "{\"components\": {\"RigidBody\": {\"motion\": \"heavy\"}}}";
    // A script says nothing of what it makes.
    requests[3] = .{ .script = "zigame.result(1)", .file = "art/rock.blend", .wait = false, .spawn_json = "{}" };
    var caller = try ask(session, &requests);
    defer caller.deinit();
    for (caller.answers[0..4], [_][]const u8{ "postion", "a list of such rows", "RigidBody", "a shipped stage's model" }) |slot, word| {
        const answer = try slot;
        try expect(!answer.ok and !answer.started);
        if (std.mem.indexOf(u8, answer.refused, word) == null) {
            std.debug.print("no \"{s}\" in: {s}\n", .{ word, answer.refused });
            return error.TestUnexpectedResult;
        }
    }
    try expectEqual(@as(usize, 0), session.blender_jobs.list.items.len);
    try expectEqual(@as(usize, 0), try started(&machine));
    try expectEqual(before, session.world.entityCount());
}

test "stage_spawn: the renderer is told of a model being made, and again when it is there or will not come" {
    var machine = try openSideBySide("told-boxes", 1);
    defer machine.deinit();
    const session = machine.session;
    var told: Told = .{};
    defer told.deinit();
    session.setRenderer(told.renderer());
    defer session.setRenderer(null);
    try fixture.hold(allocator, machine.bin);
    const requests = [_]api.BlenderRunRequest{
        .{ .stage = "tree", .params_json = "{\"kind\": \"round\", \"height\": 5}", .file = "art/oak.blend", .wait = false, .spawn_json = "{}" },
        .{ .stage = "bush", .params_json = "{}", .file = "art/bush.blend", .wait = false, .spawn_json = "{}" },
    };
    var caller = try ask(session, &requests);
    defer caller.deinit();
    // Both, though the second waits its turn.
    try untilStarted(&machine, 1);
    try told.expectAtLeast(1, "box assets/models/oak.glb 5.0 m tall\n");
    try told.expectAtLeast(1, "box assets/models/bush.glb");
    try expectEqual(@as(usize, 0), told.count("read "));

    // Stopped: the one that had not begun will not come, and is read as any
    // file that is not there.
    try expectEqual(@as(usize, 2), session.blender_jobs.stop(session));
    try expectEqual(@as(usize, 1), told.count("read assets/models/bush.glb\n"));
    try fixture.release(allocator, machine.bin);
    session.blender_jobs.finishAll(session);
    try expectEqual(@as(usize, 1), told.count("read assets/models/oak.glb\n"));

    // Made this time, and then a second time over the file that is there.
    var made = try ask(session, requests[0..1]);
    defer made.deinit();
    session.blender_jobs.finishAll(session);
    try expect(isFile(&machine, "assets/models/oak.glb"));
    try told.expectAtLeast(2, "read assets/models/oak.glb\n");
    const boxes = told.count("box assets/models/oak.glb");
    var over = try ask(session, requests[0..1]);
    defer over.deinit();
    session.blender_jobs.finishAll(session);
    // The old model is drawn until the new one is there.
    try expectEqual(boxes, told.count("box assets/models/oak.glb"));
}

/// What the agent's next answer is told of Blender's jobs; `arena`'s.
fn toldNext(session: *Session, arena: std.mem.Allocator) ![]const u8 {
    return try session.blender_jobs.news.take(arena) orelse "nothing";
}

fn expectSaid(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) != null) return;
    std.debug.print("the agent is told: {s}\n  and not: {s}\n", .{ text, needle });
    return error.NotSaid;
}

test "stage_spawn: a stage that failed, or was stopped, says who stands in the scene without its model" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var machine = try openSideBySide("left-behind", 8);
    defer machine.deinit();
    const session = machine.session;
    const pines: api.BlenderRunRequest = .{ .stage = "tree", .params_json = "{\"kind\": \"pine\"}", .file = "art/pine.blend", .wait = false, .spawn_json = "[{}, {}, {}, {}, {}]" };
    try fixture.makeFailWith(allocator, machine.bin, "ValueError: no such colour\n");
    var failed = try ask(session, &.{pines});
    defer failed.deinit();
    session.blender_jobs.finishAll(session);
    const trees = (try failed.answers[0]).spawned;
    try expectEqual(@as(usize, 5), trees.len);
    try expectSaid(try toldNext(session, arena), try std.fmt.allocPrint(arena, "): ValueError: no such colour. Pine 1 (entity {d}), Pine 2 (entity {d}), Pine 3 (entity {d}) and 2 more stand in the scene without their model: make it again, or destroy them.", .{ trees[0], trees[1], trees[2] }));

    // A call that waited has it in its own answer.
    var waited_request = pines;
    waited_request.wait = true;
    waited_request.file = "art/fir.blend";
    waited_request.spawn_json = "{\"name\": \"Fir\"}";
    var waited = try ask(session, &.{waited_request});
    defer waited.deinit();
    const fir = try waited.answers[0];
    try expect(!fir.ok);
    try expectSaid(fir.spawn_note, try std.fmt.allocPrint(arena, "Fir (entity {d}) stands in the scene without its model: make it again, or destroy the entity.", .{fir.spawned[0]}));

    // Made this time: nobody is left without, and one that fails over the model
    // that is there leaves nobody either.
    try fixture.clearFail(allocator, machine.bin);
    var made = try ask(session, &.{pines});
    defer made.deinit();
    session.blender_jobs.finishAll(session);
    const done = try toldNext(session, arena);
    try expectSaid(done, "tree, is done (");
    try expect(std.mem.indexOf(u8, done, "without") == null);
    try fixture.makeFail(allocator, machine.bin);
    var over = try ask(session, &.{pines});
    defer over.deinit();
    session.blender_jobs.finishAll(session);
    const again = try toldNext(session, arena);
    try expectSaid(again, "FAILED (");
    try expect(std.mem.indexOf(u8, again, "without") == null);

    // Stopped at work: the two on one file leave the same entity, said once.
    try fixture.clearFail(allocator, machine.bin);
    try fixture.hold(allocator, machine.bin);
    const never: api.BlenderRunRequest = .{ .stage = "rock", .params_json = "{}", .file = "art/never.blend", .wait = false, .spawn_json = "{\"name\": \"Never\"}" };
    var stopped = try ask(session, &.{ never, never });
    defer stopped.deinit();
    const left = (try stopped.answers[0]).spawned[0];
    try expectEqual(@as(usize, 2), session.blender_jobs.stop(session));
    const after = try toldNext(session, arena);
    try expectSaid(after, try std.fmt.allocPrint(arena, "rock on art/never.blend, was stopped. Never (entity {d}) stands in the scene without its model: make it again, or destroy the entity.", .{left}));
    try expectEqual(@as(usize, 2), std.mem.count(u8, after, "was stopped."));
    try expectEqual(@as(usize, 1), std.mem.count(u8, after, "without its model"));
    try fixture.release(allocator, machine.bin);
    session.blender_jobs.finishAll(session);
}

test "stage_spawn: in line the model comes first, then its entity, and a row it cannot take leaves the model" {
    var machine = try background_tests.Machine.init("in-line-spawn");
    defer machine.deinit();
    const session = machine.session;
    var made = try session.ops().blenderRun(allocator, .{ .stage = "rock", .params_json = "{}", .file = "art/rock.blend", .spawn_json = "{\"name\": \"Rock\"}" });
    defer made.deinit();
    try expect(made.ok);
    try expectEqualStrings("assets/models/rock.glb", made.asset_path);
    try expect(isFile(&machine, "assets/models/rock.glb"));
    try expectEqual(@as(usize, 1), made.spawned.len);
    try expectEqualStrings("assets/models/rock.glb", meshOf(session, made.spawned[0]));

    var refused = try session.ops().blenderRun(allocator, .{ .stage = "bush", .params_json = "{}", .file = "art/bush.blend", .spawn_json = "{\"colour\": 1}" });
    defer refused.deinit();
    try expect(refused.ok);
    try expect(isFile(&machine, "assets/models/bush.glb"));
    try expectEqual(@as(usize, 0), refused.spawned.len);
    try expect(std.mem.indexOf(u8, refused.spawn_note, "colour") != null);
}
