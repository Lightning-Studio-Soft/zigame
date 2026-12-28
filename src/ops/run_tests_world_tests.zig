//! **`run_tests` gives back the world it found** (docs/TESTING.md → "Play
//! tests"). The play tests run in the live session and load scenes of their
//! own; since 2026-10-10 the tool is on the agent's allowlist — its own verify
//! loop, never a card (docs/GAME_QUALITY.md, shortfall 4) — so a run must not
//! leave the last test's scene where the person's (or the agent's unsaved,
//! mid-turn) world was: the turn's checkpoint would commit a world nobody made.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// An `empty` project with a second level and a play test that loads it.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        try writeFile(root, "scenes/other.json",
            \\{"zigame_scene":1,"entities":[{"id":1,"name":"Other Level","parent":null,"components":{"Transform":{}}}]}
        );
        try writeFile(root, "tests/levels.lua",
            \\test("the other level loads", function(t)
            \\  t.load("scenes/other.json")
            \\  t.step(2)
            \\  t.expect(t.entity("Other Level") ~= nil, "the other level's entity")
            \\end)
            \\test("a snapshot round trip", function(t)
            \\  t.load("scenes/other.json")
            \\  t.snapshot("checkpoint")
            \\  t.load_snapshot("checkpoint")
            \\  t.step(1)
            \\end)
        );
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

    /// The two cases of `tests/levels.lua` (the template ships tests of its own).
    fn runAll(self: *Fixture) !void {
        const result = try self.session.ops().runTests(allocator, .{ .filter = "levels" });
        defer Session.freeTestRunResult(allocator, result);
        if (result.failed != 0) {
            for (result.cases) |case| std.debug.print("{s}: {s}\n", .{ case.name, case.message });
        }
        try expectEqual(@as(u32, 2), result.passed);
        try expectEqual(@as(u32, 0), result.failed);
    }
};

fn writeFile(root: []const u8, relative: []const u8, contents: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ root, relative });
    defer allocator.free(path);
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(std.testing.io, parent);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = contents });
}

test "run_tests puts back the world it found: an unsaved entity, the open scene, no snapshot armed" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const opened = session.project.defaultScenePath();
    // The agent's edit of a moment ago, not saved yet: the turn's checkpoint
    // is what will save it.
    _ = try session.ops().spawn(.{ .name = "Unsaved", .components_json = "{\"Transform\":{\"position\":[1,2,3]}}" });

    try fixture.runAll();

    if (session.findEntityByName("Unsaved") == null) {
        std.debug.print("run_tests left the world of its last test: the unsaved entity is gone\n", .{});
        return error.WorldNotRestored;
    }
    try expect(session.findEntityByName("Other Level") == null);
    try expectEqualStrings(opened, session.scene_path.?);
    try expectEqual(.stopped, session.play_state);
    // The tests' `t.load_snapshot` does not arm the person's next Play.
    try expect(session.play_start_override == null);
}

test "run_tests while the game plays stops it and gives back the edit-mode world" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    _ = try session.ops().spawn(.{ .name = "Before Play", .components_json = "{\"Transform\":{}}" });
    try session.ops().setPlayState(.playing);
    _ = try session.ops().spawn(.{ .name = "Made While Playing", .components_json = "{\"Transform\":{}}" });

    try fixture.runAll();

    try expectEqual(.stopped, session.play_state);
    if (session.findEntityByName("Before Play") == null) {
        std.debug.print("run_tests while playing lost the edit-mode world\n", .{});
        return error.WorldNotRestored;
    }
    try expect(session.findEntityByName("Made While Playing") == null);
    try expect(session.findEntityByName("Other Level") == null);
}

test "each test file starts from the scene the run did, not from the last file's" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // After `levels.lua`, which leaves the other level loaded. It names no scene.
    try writeFile(fixture.root, "tests/levels_then.lua",
        \\test("where a file starts", function(t)
        \\  t.expect(t.entity("Other Level") == nil, "the last file's scene")
        \\end)
    );
    const result = try fixture.session.ops().runTests(allocator, .{ .filter = "levels" });
    defer Session.freeTestRunResult(allocator, result);
    for (result.cases) |case| if (case.outcome == .failed) std.debug.print("{s}: {s}\n", .{ case.name, case.message });
    try expectEqual(@as(u32, 3), result.passed);
}

/// What the stand-in process of the test below was told, read after this
/// session's own run has loaded another scene.
var told_scene: [64]u8 = undefined;
var told_len: std.atomic.Value(usize) = .init(0);

fn slowLaunch(gpa: std.mem.Allocator, io: std.Io, command: @import("test_children.zig").Command, file: []const u8) anyerror![]u8 {
    std.Io.sleep(io, .fromMilliseconds(150), .awake) catch {};
    const scene = command.scene orelse "";
    @memcpy(told_scene[0..scene.len], scene);
    told_len.store(scene.len, .release);
    return std.fmt.allocPrint(gpa, "{{\"passed\":1,\"failed\":0,\"skipped\":0,\"cases\":[{{\"name\":\"elsewhere\",\"file\":\"{s}\",\"outcome\":\"passed\",\"duration_ms\":1,\"message\":\"\",\"frame\":0,\"events\":[]}}]}}", .{file});
}

test "a file run in a process of its own is told the run's scene, whatever this one has loaded since" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const opened = session.project.defaultScenePath();
    try writeFile(fixture.root, "suite/one.lua",
        \\test("loads, and goes on until the other file is taken", function(t)
        \\  t.load("scenes/other.json")
        \\  t.step(3000)
        \\end)
    );
    try writeFile(fixture.root, "suite/two.lua", "test(\"two\", function(t) t.step(1) end)");
    session.play_tests.exe_buffer[0..4].* = "/exe".*;
    session.play_tests.exe_len = 4;
    session.play_tests.helpers = 1;
    session.play_tests.patience_ms = 0;
    session.play_tests.launch = slowLaunch;
    const result = try session.ops().runTests(allocator, .{ .dir = "suite" });
    defer Session.freeTestRunResult(allocator, result);
    try expectEqual(@as(u32, 2), result.passed);
    try expectEqualStrings("elsewhere", result.cases[1].name);
    try expectEqualStrings(opened, told_scene[0..told_len.load(.acquire)]);
}

var gpu_starts: u32 = 0;

fn noGpu(_: *anyopaque) ?ops_mod.Renderer {
    gpu_starts += 1;
    return null;
}

test "the GPU a host holds back is started by the first test that looks at a picture, once" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    gpu_starts = 0;
    session.play_tests.late_renderer = .{ .ctx = session, .start = noGpu };
    try fixture.runAll();
    try expectEqual(@as(u32, 0), gpu_starts);

    try writeFile(fixture.root, "tests/pictures.lua",
        \\test("one", function(t) t.load("scenes/other.json") t.step(1) t.screenshot("one") end)
        \\test("two", function(t) t.load("scenes/other.json") t.step(1) t.expect_golden("two") end)
    );
    const result = try session.ops().runTests(allocator, .{ .filter = "pictures" });
    defer Session.freeTestRunResult(allocator, result);
    try expectEqual(@as(u32, 1), gpu_starts);
    try expectEqual(@as(usize, 2), result.cases.len);
    try expectEqual(@as(u32, 0), result.failed);
    // The first takes a picture, and asks nothing about it.
    try expectEqual(.passed, result.cases[0].outcome);
    try expectEqual(.skipped, result.cases[1].outcome);
    try expectEqual(1, result.notLookedAt());
}

/// A renderer whose whole picture has one brightness.
const Flat = struct {
    light: u8 = 0,

    fn renderer(self: *Flat) ops_mod.Renderer {
        return .{ .ctx = self, .vtable = &.{ .render = render, .renderSession = renderSession } };
    }

    fn picture(ctx: *anyopaque, gpa: std.mem.Allocator, width: u32, height: u32) ![]u8 {
        const pixels = try gpa.alloc(u8, @as(usize, width) * height * 4);
        @memset(pixels, @as(*Flat, @ptrCast(@alignCast(ctx))).light);
        return pixels;
    }

    fn render(ctx: *anyopaque, gpa: std.mem.Allocator, _: *const @import("../ecs/world.zig").World, _: api.CameraChoice, width: u32, height: u32, _: f32) anyerror![]u8 {
        return picture(ctx, gpa, width, height);
    }

    fn renderSession(ctx: *anyopaque, gpa: std.mem.Allocator, _: *Session, _: api.CameraChoice, width: u32, height: u32) anyerror![]u8 {
        return picture(ctx, gpa, width, height);
    }
};

test "a check looks at the pictures of a project it can't write to" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    var flat: Flat = .{};
    session.setRenderer(flat.renderer());
    defer session.setRenderer(null);
    try writeFile(fixture.root, "looks/pictures.lua",
        \\test("evidence", function(t) t.step(1) t.screenshot("tour") end)
        \\test("golden", function(t) t.step(1) t.expect_golden("start") end)
    );
    const makes = try session.ops().runTests(allocator, .{ .dir = "looks" });
    defer Session.freeTestRunResult(allocator, makes);
    try expectEqual(@as(u32, 2), makes.passed);

    // Where the pictures are kept there is a file in the way, for a folder's permissions say nothing to an administrator.
    const kept = try std.fs.path.join(allocator, &.{ fixture.root, ".zigame/test-out" });
    defer allocator.free(kept);
    try std.Io.Dir.cwd().deleteTree(std.testing.io, kept);
    try writeFile(fixture.root, ".zigame/test-out", "");
    const checked = try session.ops().runTests(allocator, .{ .dir = "looks", .make_golden = false });
    defer Session.freeTestRunResult(allocator, checked);
    for (checked.cases) |case| try expectEqualStrings("", case.message);
    try expectEqual(@as(u32, 2), checked.passed);

    // Who asks for the pictures themselves is told that there are none.
    const tested = try session.ops().runTests(allocator, .{ .dir = "looks" });
    defer Session.freeTestRunResult(allocator, tested);
    try expectEqualStrings("t.screenshot failed: IoFailed", tested.cases[0].message);
    try expectEqual(.passed, tested.cases[1].outcome);

    // And it does look: another picture still fails.
    flat.light = 200;
    const wrong = try session.ops().runTests(allocator, .{ .dir = "looks", .make_golden = false });
    defer Session.freeTestRunResult(allocator, wrong);
    try expectEqual(.passed, wrong.cases[0].outcome);
    try expect(std.mem.startsWith(u8, wrong.cases[1].message, "golden \"start\" differs"));
}
