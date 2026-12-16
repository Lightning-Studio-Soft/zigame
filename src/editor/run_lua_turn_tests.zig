//! **The turn's checkpoint carries the agent's Lua** (the rule as
//! amended 2026-09-27; docs/SCRIPTING.md → "The agent's Lua"): a turn in which
//! the agent ran `run_lua` ends, through the chat pane's own
//! `checkpointTurn`, in ONE `agent:` commit that holds the chunk's change and
//! whose body names the chunk — stopped, and while the game plays (the
//! chunk's change is in the scene Stop restores, which is what the turn's
//! checkpoint writes).
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const git_process = @import("../util/git_process.zig");

const ChatPane = chat_pane.ChatPane;
const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A git project with a red ball above a ground, and the chat pane over it.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    pane: ChatPane,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        _ = try session.ops().spawn(.{ .name = "Ground", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\"},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"plane\"}}" });
        _ = try session.ops().spawn(.{ .name = "Ball", .components_json = "{\"Transform\":{\"position\":[0,3,0]},\"MeshRenderer\":{\"mesh\":\"sphere\",\"material\":\"red\"},\"RigidBody\":{},\"Collider\":{\"shape\":\"sphere\",\"radius\":0.5}}" });
        const first = try session.ops().checkpoint(allocator, .{ .summary = "a red ball" });
        Session.freeCheckpointResult(allocator, first);
        var pane = try ChatPane.initDemo(allocator, session);
        errdefer pane.deinit();
        return .{ .tmp = tmp, .root = root, .session = session, .pane = pane };
    }

    fn deinit(self: *Fixture) void {
        self.pane.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn lastCommit(self: *Fixture, format: []const u8) ![]u8 {
        const result = try git_process.run(allocator, io, self.root, &.{ "git", "log", "-1", format });
        defer allocator.free(result.stderr);
        return result.stdout;
    }

    fn sceneFile(self: *Fixture) ![]u8 {
        return self.session.project.readFile(allocator, "scenes/main.json", 1 << 20);
    }
};

fn hasGit() bool {
    const result = std.process.run(allocator, io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

const gold_ball = "zigame.world.find(\"Ball\"):set(\"MeshRenderer\", { material = \"gold\" })";

test "a turn that ran run_lua ends in one agent: checkpoint holding the change, its body naming the chunk" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.pane.noteTurnStart();

    // The agent's call, as the mailbox runs it: no checkpoint of its own.
    var result = try fixture.session.agentOps().runLua(allocator, .{ .source = gold_ball });
    defer result.deinit();
    try expectEqualStrings("", result.commit);

    // The turn ends: the pane's own checkpoint.
    const files = try fixture.pane.checkpointTurn("Made the ball gold\nwith one chunk of Lua", "");
    try expectEqual(@as(u32, 1), files);
    const subject = try fixture.lastCommit("--format=%s");
    defer allocator.free(subject);
    try expectEqualStrings("agent: Made the ball gold", std.mem.trim(u8, subject, "\n"));
    const body = try fixture.lastCommit("--format=%b");
    defer allocator.free(body);
    try expectEqualStrings("run_lua: " ++ gold_ball ++ " (1 change)", std.mem.trim(u8, body, "\n"));
    const scene = try fixture.sceneFile();
    defer allocator.free(scene);
    try expect(std.mem.indexOf(u8, scene, "\"gold\"") != null);
}

test "a turn sent while the game plays commits the chunk's change as the scene, not the running frame" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.session.ops().setPlayState(.playing);
    try fixture.session.ops().step(45);
    fixture.pane.noteTurnStart();

    var result = try fixture.session.agentOps().runLua(allocator, .{ .source = gold_ball });
    defer result.deinit();
    try expectEqual(@import("../ops/api.zig").LuaKept.scene, result.kept_as);

    _ = try fixture.pane.checkpointTurn("Made the ball gold while it bounced", "");
    const body = try fixture.lastCommit("--format=%b");
    defer allocator.free(body);
    try expect(std.mem.startsWith(u8, std.mem.trim(u8, body, "\n"), "run_lua: "));
    // The committed scene: gold, and the ball where it STARTS (y = 3), never mid-fall.
    const scene = try fixture.sceneFile();
    defer allocator.free(scene);
    try expect(std.mem.indexOf(u8, scene, "\"gold\"") != null);
    try expect(std.mem.indexOf(u8, scene, "\"position\": [0, 3, 0]") != null);
    // And after Stop the game is gold too.
    try fixture.session.ops().setPlayState(.stopped);
    const ball = fixture.session.findEntityByName("Ball").?;
    try expectEqualStrings("gold", fixture.session.world.getComponent(ball, @import("../components/mod.zig").MeshRenderer).?.getMaterial());
}
