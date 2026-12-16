//! **Player slots through the ops** (docs/NETWORKING.md → "Players"):
//! `inject_input` names a player, the input reaches only that slot's scripts,
//! a recording carries the player and the `replay` op routes it back, and a
//! play test's `t.player(n)` drives another slot. Slot 1 is what every
//! existing test, template and replay uses without saying so.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const harness = @import("../harness/harness.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Transform = components.Transform;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

/// Moves along x for player 2's `right`, along z for player 1's — the same
/// script `scripting/player_input_tests.zig` uses, run here through a Session.
const two_player_script =
    \\function on_update(self, dt)
    \\  local two = zigame.input.player(2)
    \\  local position = self:get("Transform").position
    \\  if two.action("right") then position.x = position.x + 1 end
    \\  if zigame.input.action("right") then position.z = position.z + 1 end
    \\  self:set("Transform", { position = position })
    \\end
;

/// An `empty` project with the two-player script on one entity.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    mover: api.Entity,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        try writeFile(root, "scripts/two.lua", two_player_script);
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const mover = try session.ops().spawn(.{ .name = "Mover", .components_json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/two.lua\"}}" });
        try session.ops().saveScene(session.project.defaultScenePath());
        return .{ .tmp = tmp, .root = root, .session = session, .mover = mover };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn position(self: *Fixture) [3]f32 {
        const transform = self.session.world.getComponent(self.mover, Transform).?;
        return .{ transform.position[0], transform.position[1], transform.position[2] };
    }
};

fn writeFile(root: []const u8, relative: []const u8, contents: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ root, relative });
    defer allocator.free(path);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(std.testing.io, dir);
    try cwd.writeFile(std.testing.io, .{ .sub_path = path, .data = contents });
}

test "inject_input for player 2 reaches only the script reading player(2)" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    try ops.setPlayState(.playing);
    try ops.step(1);

    try ops.injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 3, .player = 2 });
    try ops.step(3);
    try expectEqual([3]f32{ 3, 0, 0 }, fixture.position());

    // The default is player 1, exactly as before.
    try ops.injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 2 });
    try ops.step(2);
    try expectEqual([3]f32{ 3, 0, 2 }, fixture.position());

    // Sixteen slots (a dedicated server's room); a slot the session does not
    // have is refused, not folded onto someone.
    try ops.injectInput(.{ .kind = .action, .name = "right", .phase = .release, .player = 16 });
    try expectError(error.InvalidField, ops.injectInput(.{ .kind = .action, .name = "right", .player = 0 }));
    try expectError(error.InvalidField, ops.injectInput(.{ .kind = .action, .name = "right", .player = 17 }));

    // Stop releases every slot: nothing carries into the next Play.
    try ops.injectInput(.{ .kind = .action, .name = "right", .phase = .hold, .player = 2 });
    try ops.setPlayState(.stopped);
    try ops.setPlayState(.playing);
    try ops.step(3);
    try expectEqual([3]f32{ 0, 0, 0 }, fixture.position());
}

test "a recording carries the player, and the replay op routes it to the same slot" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    var recording = try harness.Replay.init(allocator, .{
        .project = "proj",
        .scene = "scenes/main.json",
        .seed = fixture.session.seed,
        .step = Session.fixed_dt,
    });
    defer recording.deinit();
    fixture.session.setRecorder(&recording);
    defer fixture.session.setRecorder(null);

    try ops.setPlayState(.playing);
    try ops.step(2);
    try ops.injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 4, .player = 2 });
    try ops.step(10);
    try expectEqual(@as(usize, 1), recording.entries.items.len);
    try expectEqual(@as(u8, 2), recording.entries.items[0].player);
    try recording.addDigest(fixture.session.frame, fixture.session.stateDigest());
    try expectEqual([3]f32{ 4, 0, 0 }, fixture.position());

    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try writeFile(fixture.root, "replays/two.replay", text);
    const result = try ops.replay(allocator, .{ .path = "replays/two.replay" });
    defer Session.freeReplayResult(allocator, result);
    // The digest row at frame 12 agrees: the second session moved x, not z.
    try expect(result.diverged_frame == null);
    try expectEqual(fixture.session.stateDigest(), result.final_digest);
}

test "a play test drives another slot with t.player(n)" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try writeFile(fixture.root, "tests/two.lua",
        \\test("player two walks along x", function(t)
        \\  t.load("scenes/main.json")
        \\  t.step(1)
        \\  t.player(2).press("right", 3 / 60)
        \\  t.expect_near(t.entity("Mover").x, 3, 0.01, "three frames of player 2")
        \\  t.expect_near(t.entity("Mover").z, 0, 0.01, "player 1 never pressed")
        \\  t.player(2).hold("right")
        \\  t.step(2)
        \\  t.player(2).release("right")
        \\  t.step(2)
        \\  t.expect_near(t.entity("Mover").x, 5, 0.01, "a hold of two frames")
        \\  t.press("right", 2 / 60)
        \\  t.expect_near(t.entity("Mover").z, 2, 0.01, "player 1 is the default")
        \\end)
    );
    const result = try fixture.session.ops().runTests(allocator, .{ .filter = "player two" });
    defer Session.freeTestRunResult(allocator, result);
    if (result.failed != 0) {
        for (result.cases) |case| std.debug.print("{s}: {s}\n", .{ case.name, case.message });
    }
    try expectEqual(@as(u32, 1), result.passed);
    try expectEqual(@as(u32, 0), result.failed);
}

test "PlayerSlot marks the entity a slot drives, and round-trips through a scene" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();
    try ops.setComponent(.{ .entity = fixture.mover, .component = "PlayerSlot", .fields_json = "{\"slot\":2}" });
    try expectEqual(@as(u8, 2), fixture.session.world.getComponent(fixture.mover, components.PlayerSlot).?.slot);
    // Out of range is refused by the descriptor's range, like any field.
    try expectError(error.InvalidField, ops.setComponent(.{ .entity = fixture.mover, .component = "PlayerSlot", .fields_json = "{\"slot\":17}" }));
    try ops.saveScene(fixture.session.project.defaultScenePath());
    try ops.loadScene(fixture.session.project.defaultScenePath());
    const reloaded = fixture.session.findEntityByName("Mover") orelse return error.EntityMissing;
    try expectEqual(@as(u8, 2), fixture.session.world.getComponent(reloaded, components.PlayerSlot).?.slot);
}
