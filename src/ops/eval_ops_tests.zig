//! The `eval` op through a real `Session` (docs/SCRIPTING.md → "The console"):
//! the watch language against a template's live world, the
//! read-only rule every door but the console lives by, a console write while
//! stopped, a console write while playing that the Keep card offers back, and
//! the mailbox carrying it from the MCP thread. Answers come from the world,
//! the scene file and `play_changes`, never from the op's own word.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        var project = try Project.createWithOptions(allocator, buffer[0..length], "platformer", "Eval", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, buffer[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    fn eval(self: *Fixture, source: []const u8, allow_writes: bool) !api.EvalResult {
        return self.ops().eval(allocator, .{ .source = source, .allow_writes = allow_writes });
    }

    fn material(self: *Fixture, name: []const u8) ![]const u8 {
        const entity = self.session.findEntityByName(name) orelse return error.NoSuchEntity;
        const renderer = self.session.world.getComponent(entity, components.MeshRenderer) orelse return error.NoRenderer;
        return renderer.getMaterial();
    }
};

test "eval reads a field, a game variable and an entity by id, and a watch reads the same" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    {
        const result = try fixture.eval("Player.Transform.position.y", false);
        defer Session.freeEvalResult(allocator, result);
        try expectEqualStrings("", result.err);
        try expectEqualStrings("0.6", result.value);
        try expect(!result.changed);
    }
    // The platformer keeps its score in a script; give the scene the
    // `Variables` table a game's numbers live in, the way the drawer would.
    const game = fixture.session.findEntityByName("Game").?;
    try fixture.ops().setComponent(.{ .entity = game, .component = "Variables", .fields_json = "{\"vars\":[{\"name\":\"coins\",\"kind\":\"number\",\"number\":3}]}" });
    {
        const result = try fixture.eval("vars.coins", false);
        defer Session.freeEvalResult(allocator, result);
        try expectEqualStrings("3", result.value);
    }
    const player = fixture.session.findEntityByName("Player").?;
    var line: [48]u8 = undefined;
    {
        const result = try fixture.eval(try std.fmt.bufPrint(&line, "entity({d}).name", .{player}), false);
        defer Session.freeEvalResult(allocator, result);
        try expectEqualStrings("\"Player\"", result.value);
    }
    // The watch strip's per-frame door: the same answer, no allocation.
    var out: [64]u8 = undefined;
    const watched = fixture.session.watch("Player.Transform.position.z", &out);
    try expect(watched.ok);
    try expectEqualStrings("2", watched.text);
}

test "eval is read-only unless the console asks: a write is an error and the digest does not move" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.ops().setPlayState(.playing);
    const before = fixture.session.stateDigest();
    for ([_][]const u8{
        "Ground.MeshRenderer = { material = \"red\" }",
        "Ground:set(\"MeshRenderer\", { material = \"red\" })",
        "vars.score = 1",
    }) |source| {
        const result = try fixture.eval(source, false);
        defer Session.freeEvalResult(allocator, result);
        try expect(result.err.len > 0);
        try expect(!result.changed);
    }
    try expectEqual(before, fixture.session.stateDigest());
    try expectEqual(@as(usize, 0), fixture.session.play_changes.count());
}

test "a console write while stopped changes the world, says so, and keeps nothing for Stop to offer" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const result = try fixture.eval("Ground.MeshRenderer = { material = \"red\" }", true);
    defer Session.freeEvalResult(allocator, result);
    try expectEqualStrings("", result.err);
    try expect(result.changed);
    try expectEqual(@as(u32, 0), result.kept);
    try expectEqualStrings("red", try fixture.material("Ground"));
    try expectEqual(@as(usize, 0), fixture.session.play_changes.count());
}

test "a console write while playing is a play-mode edit: Stop restores it and Keep puts it back" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().step(2);
    const result = try fixture.eval("Ground.MeshRenderer = { material = \"red\" }", true);
    defer Session.freeEvalResult(allocator, result);
    try expect(result.changed);
    try expectEqual(@as(u32, 1), result.kept);
    // Exactly the partial update the drawer would have recorded.
    const recorded = fixture.session.play_changes.slice();
    try expectEqual(@as(usize, 1), recorded.len);
    try expectEqualStrings("MeshRenderer", recorded[0].componentName());
    try expectEqualStrings("{\"material\":\"red\"}", recorded[0].json());

    try fixture.ops().setPlayState(.stopped);
    try expect(!std.mem.eql(u8, "red", try fixture.material("Ground")));
    const kept = try fixture.ops().keepPlayChanges(allocator);
    defer Session.freeKeptPlayChanges(allocator, kept);
    try expectEqualStrings("red", try fixture.material("Ground"));
}

test "an entity a console line makes while playing is made, but not kept" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.ops().setPlayState(.playing);
    const count = fixture.session.world.entityCount();
    const result = try fixture.eval("zigame.world.spawn(\"Probe\")", true);
    defer Session.freeEvalResult(allocator, result);
    try expectEqualStrings("", result.err);
    try expect(result.changed);
    try expectEqual(@as(u32, 0), result.kept);
    try expectEqual(count + 1, fixture.session.world.entityCount());
}

test "eval from another thread goes through the session mailbox" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const Worker = struct {
        finished: std.atomic.Value(bool) = .init(false),
        failed: ?api.Error = null,
        result: ?api.EvalResult = null,

        fn run(self: *@This(), ops: api.Ops) void {
            defer self.finished.store(true, .release);
            self.result = ops.eval(allocator, .{ .source = "Player.Transform.position.x" }) catch |err| {
                self.failed = err;
                return;
            };
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, fixture.session.threadSafeOps() });
    while (!worker.finished.load(.acquire)) {
        _ = fixture.session.pump();
        std.Thread.yield() catch {};
    }
    thread.join();
    try expect(worker.failed == null);
    defer Session.freeEvalResult(allocator, worker.result.?);
    try expectEqualStrings("0", worker.result.?.value);
}
