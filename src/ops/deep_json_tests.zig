//! **A stranger's JSON file nested without end is refused, by name.**
//!
//! `std.json` reads any depth, but what walks the value it answers calls itself
//! once a level: some ten thousand brackets, a file of 20 KB, ended the process
//! that read it. Each test here puts such a file behind one of the doors a
//! cloned project can use.
const std = @import("std");
const ops_mod = @import("ops.zig");
const validate = @import("../project/validate.zig");
const game_id = @import("../net/game_id.zig");
const hot_reload_ops = @import("hot_reload_ops.zig");
const sample_save_ops = @import("sample_save_ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const levels = 20_000;

/// `before`, `levels` arrays inside each other, `after`.
fn nested(arena: std.mem.Allocator, before: []const u8, after: []const u8) ![]u8 {
    const text = try arena.alloc(u8, before.len + 2 * levels + after.len);
    @memcpy(text[0..before.len], before);
    @memset(text[before.len..][0..levels], '[');
    @memset(text[before.len + levels ..][0..levels], ']');
    @memcpy(text[before.len + 2 * levels ..], after);
    return text;
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    session: *Session,

    fn init(self: *Fixture) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena = .init(allocator);
        errdefer self.arena.deinit();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(std.testing.io, &buffer);
        self.root = try std.fs.path.join(self.arena.allocator(), &.{ buffer[0..length], "game" });
        var project = try Project.createWithOptions(allocator, self.root, "sandbox3d", "Deep", .{ .git = false });
        project.deinit();
        self.session = try Session.open(allocator, std.testing.io, self.root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, relative: []const u8, text: []const u8) !void {
        const path = try std.fs.path.join(self.arena.allocator(), &.{ self.root, relative });
        try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = text });
    }
};

/// Every kind of JSON file a project may hold.
const kinds = [_][]const u8{
    "scenes/deep.json",
    "prefabs/deep.json",
    "cues/deep.cue.json",
    "ui/deep.json",
    "prompts.json",
    "strings.json",
    "subtitles.json",
    "credits.json",
    "assets/materials/deep.json",
    "assets/deep.gltf",
    "assets/deep.png.import.json",
    "assets/deep.moves.json",
    "assets/deep.states.json",
    "assets/deep.gen.json",
    "assets/deep.wfc.json",
    "assets/deep.sound.json",
    "assets/deep.pose.json",
    "packages/deep/package.json",
    "snapshots/deep.json",
    "tests/saves/deep.json",
};

test "deep_json: check reads a project whose every JSON file is nested without end, and names them" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    for ([_][2][]const u8{
        .{ "", "" },
        .{ "{\"zigame_scene\":1,\"name\":\"Deep\",\"entities\":[{\"id\":1,\"name\":\"Deep\",\"components\":{\"Transform\":{\"position\":", "}}}]}" },
        .{ "{\"zigame_scene\":1,\"asset\":{\"version\":\"2.0\"},\"extras\":", "}" },
    }) |shape| {
        const text = try nested(arena, shape[0], shape[1]);
        for (kinds) |kind| try fixture.write(kind, text);
        const found = try validate.validateProject(arena, &fixture.session.project, &fixture.session.registry);
        var named = false;
        for (found) |one| named = named or std.mem.eql(u8, one.path orelse "", "scenes/deep.json");
        try expect(named);
    }
}

test "deep_json: a scene and a snapshot nested without end are not loaded, and the world stays" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const before = fixture.session.stateDigest();
    const scene = try nested(arena, "{\"zigame_scene\":1,\"entities\":[{\"id\":1,\"name\":\"Deep\",\"components\":{\"Transform\":{\"position\":", "}}}]}");
    try fixture.write("scenes/deep.json", scene);
    try fixture.write("snapshots/deep.json", try std.fmt.allocPrint(arena, "{{\"zigame_snapshot\":1,\"scene\":\"scenes/main.json\",\"frame\":3,\"world\":{s}}}", .{scene}));
    const ops = fixture.session.ops();
    if (ops.loadScene("scenes/deep.json")) |_| return error.TestExpectedError else |_| {}
    if (ops.loadSnapshot("deep")) |_| return error.TestExpectedError else |_| {}
    try expectEqual(before, fixture.session.stateDigest());
}

test "deep_json: a sample save, and a player's progress, nested without end do not load whole" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    for ([_][2][]const u8{
        .{ "{\"zigame_save\":1,\"scene\":\"scenes/main.json\",\"entities\":[],\"script_states\":{\"1\":{\"bag\":", "}}}" },
        .{ "{\"zigame_progress\":1,\"levels\":[{\"scene\":\"scenes/main.json\",\"best_time\":", "}]}" },
    }) |shape| {
        try fixture.write("tests/saves/deep.json", try nested(arena, shape[0], shape[1]));
        const answer = try sample_save_ops.act(fixture.session, arena, .{});
        try expectEqual(@as(usize, 1), answer.samples.len);
        try expectEqual(@as(usize, 1), answer.not_whole);
    }
}

test "deep_json: a project.json nested without end is not taken while the project is open" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena.allocator();
    const text = try nested(arena, "{\"name\":\"Deep\",\"default_scene\":\"scenes/main.json\",\"notes\":", "}");
    try fixture.write("project.json", text);
    const watcher = fixture.session.watcher.?;
    watcher.scanOnce();
    watcher.scanOnce();
    _ = fixture.session.pump();
    try expect(std.mem.startsWith(u8, fixture.session.hot_reload.lastProblem(), "project.json:"));
    try expectEqual(@as(u32, 1), fixture.session.hot_reload.manifest_failures);
    // The comparison by itself, which that door stands before.
    try std.testing.expectError(error.NestedTooDeep, hot_reload_ops.changedKeys(arena, "{\"notes\":1}", text));
    try std.testing.expectError(error.NestedTooDeep, hot_reload_ops.changedKeys(arena, text, "{\"notes\":1}"));
}

test "deep_json: two copies of a game whose project.json is nested without end are still one game" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const text = try nested(fixture.arena.allocator(), "{\"name\":\"Deep\",\"notes\":", "}");
    try fixture.write("project.json", text);
    const first = game_id.compute(allocator, std.testing.io, fixture.root, "");
    try expectEqual(first, game_id.compute(allocator, std.testing.io, fixture.root, ""));
}
