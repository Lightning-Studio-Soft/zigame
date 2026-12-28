//! **Test files in real processes** (docs/TESTING.md → "Files side by side"):
//! the zigame this build made plays a suite's files beside a session's own
//! run, and off a frame loop, and both reports are what one process says.
//! Every process's home, settings and trust files point into the test's
//! temporary folder (AGENTS.md rule 5).
const std = @import("std");
const builtin = @import("builtin");
const lane_paths = @import("lane_paths");
/// The zigame this build made; a build without one (no GPU deps) skips these tests.
const zigame_exe: ?[]const u8 = if (@hasDecl(lane_paths, "zigame_exe")) lane_paths.zigame_exe else null;
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const test_children = @import("test_children.zig");
const child_run = @import("../util/child_run.zig");
const Patience = @import("../harness/patience.zig").Patience;

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const Session = ops_mod.Session;

const Fixture = struct {
    tmp: testing.TmpDir,
    base: []u8,
    environ: std.process.Environ.Map,
    session: *Session,

    fn init(self: *Fixture) !void {
        if (zigame_exe == null or builtin.single_threaded) return error.SkipZigTest;
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        self.base = try allocator.dupe(u8, buffer[0..try self.tmp.dir.realPath(io, &buffer)]);
        errdefer allocator.free(self.base);
        const root = try std.fs.path.join(allocator, &.{ self.base, "game" });
        defer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Suite", .{ .git = false });
        project.deinit();
        try self.tmp.dir.createDirPath(io, "game/suite");
        for ([_][2][]const u8{
            .{ "game/suite/a.lua", "test(\"a walks\", function(t) t.load(\"scenes/main.json\") t.step(600) end)" },
            .{ "game/suite/b.lua", "test(\"b starts where the run did\", function(t) t.step(1) t.expect(t.frame() == 1, \"one step\") end)\ntest(\"b skips\", function(t) t.load(\"scenes/main.json\") t.step(1) t.screenshot(\"b\") end)" },
            .{ "game/suite/c.lua", "test(\"c falls\", function(t) t.load(\"scenes/main.json\") t.step(3) t.expect(false, \"it \\\"fell\\\"\") end)" },
        }) |file| try self.tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });

        self.environ = try testing.environ.createMap(allocator);
        errdefer self.environ.deinit();
        try self.tmp.dir.createDirPath(io, "home");
        const home = try std.fs.path.join(allocator, &.{ self.base, "home" });
        defer allocator.free(home);
        for ([_][]const u8{ "HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME", "APPDATA", "LOCALAPPDATA" }) |name| try self.environ.put(name, home);
        for ([_][2][]const u8{
            .{ "ZIGAME_TRUSTED_PROJECTS", "trusted.json" },
            .{ "ZIGAME_PERMISSIONS", "permissions.json" },
            .{ "ZIGAME_EDITOR_SETTINGS", "settings.json" },
            .{ "ZIGAME_RECENT_PROJECTS", "recent.json" },
        }) |pair| {
            const path = try std.fs.path.join(allocator, &.{ home, pair[1] });
            defer allocator.free(path);
            try self.environ.put(pair[0], path);
        }
        try self.environ.put("ZIGAME_AUDIO", "none");

        self.session = try Session.open(allocator, io, root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.environ.deinit();
        allocator.free(self.base);
        self.tmp.cleanup();
    }

    /// From here on this session may start the real thing.
    fn allow(self: *Fixture) void {
        const state = &self.session.play_tests;
        @memcpy(state.exe_buffer[0..zigame_exe.?.len], zigame_exe.?);
        state.exe_len = zigame_exe.?.len;
        state.helpers = 2;
        state.patience_ms = 0;
        state.environ = &self.environ;
    }
};

fn expectSame(one: api.TestRunResult, other: api.TestRunResult) !void {
    try testing.expectEqual(one.passed, other.passed);
    try testing.expectEqual(one.failed, other.failed);
    try testing.expectEqual(one.skipped, other.skipped);
    try testing.expectEqual(one.cases.len, other.cases.len);
    for (one.cases, other.cases) |left, right| {
        try testing.expectEqualStrings(left.name, right.name);
        try testing.expectEqualStrings(left.file, right.file);
        try testing.expectEqual(left.outcome, right.outcome);
        try testing.expectEqualStrings(left.message, right.message);
        try testing.expectEqual(left.frame, right.frame);
    }
}

test "a suite played in several processes reports what one process does" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const alone = try session.ops().runTests(allocator, .{ .dir = "suite" });
    defer Session.freeTestRunResult(allocator, alone);
    try testing.expectEqual(@as(usize, 4), alone.cases.len);
    try testing.expectEqual(@as(u32, 1), alone.failed);

    fixture.allow();
    const before = test_children.started_count.load(.monotonic);
    const shared = try session.ops().runTests(allocator, .{ .dir = "suite" });
    defer Session.freeTestRunResult(allocator, shared);
    try testing.expect(test_children.started_count.load(.monotonic) > before);
    try expectSame(alone, shared);

    // The person's `/test` in a host that draws: every file in a process.
    _ = session.pump();
    const all = test_children.started_count.load(.monotonic);
    try testing.expect(session.play_tests.jobs.startForPerson(session, .{ .dir = "suite" }) == .started);
    // No deadline: three real processes, which a busy machine starts late.
    var patience: Patience = .start(io, "the person's suite in processes to be answered");
    const answer = while (true) {
        _ = patience.due();
        _ = session.pump();
        if (session.play_tests.jobs.takePerson()) |answer| break answer;
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    };
    defer answer.deinit(session);
    try testing.expectEqual(all + 3, test_children.started_count.load(.monotonic));
    try expectSame(alone, try answer.result);
}

/// A game whose script takes a photo as it starts, and the play test that waits
/// for the answer: `tests/photo.lua` fails with the words the script was given.
/// `tests/plain.lua` plays the same project without one.
const PhotoGame = struct {
    fixture: Fixture,
    root: []u8,

    fn init(self: *PhotoGame) !void {
        try self.fixture.init();
        errdefer self.fixture.deinit();
        const dir = self.fixture.tmp.dir;
        for ([_][]const u8{ "game/scripts", "game/tests" }) |folder| try dir.createDirPath(io, folder);
        // The template's own play test.
        try dir.deleteFile(io, "game/tests/play.lua");
        for ([_][2][]const u8{
            .{
                "game/scripts/photo.lua",
                \\function on_start(self)
                \\  zigame.on("photo", function(p) zigame.vars.set("photo", p.error or "taken") end)
                \\  assert(zigame.photo.take({width=32, height=32}))
                \\end
            },
            .{
                "game/scenes/photo.json",
                \\{"zigame_scene":1,"entities":[
                \\  {"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,0,5]},"Camera":{}}},
                \\  {"id":1,"name":"Photographer","parent":null,"components":{"Transform":{},"Script":{"path":"scripts/photo.lua"},
                \\   "Variables":{"vars":[{"name":"photo","kind":"text","text":"no answer"}]}}}]}
            },
            .{
                "game/tests/photo.lua",
                \\test("a photo is taken", function(t)
                \\  t.load("scenes/photo.json")
                \\  t.step(3)
                \\  t.expect(t.var("photo") == "taken", t.var("photo"))
                \\end)
            },
        }) |file| try dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
        self.root = try std.fs.path.join(allocator, &.{ self.fixture.base, "game" });
    }

    fn deinit(self: *PhotoGame) void {
        allocator.free(self.root);
        self.fixture.deinit();
    }

    /// `zigame check`, which plays its one test file itself.
    fn check(self: *PhotoGame) !std.process.RunResult {
        return child_run.run(allocator, io, .{
            .argv = &.{ zigame_exe.?, "check", self.root },
            .environ_map = &self.fixture.environ,
            .create_no_window = true,
        });
    }

    /// What a helper of that check answers for the same file.
    fn helper(self: *PhotoGame) !@import("../harness/test_runner.zig").FileResult {
        const report = try test_children.launchProcess(allocator, io, .{
            .exe_path = zigame_exe.?,
            .root = self.root,
            .dir = "tests",
            .no_pictures = true,
            .environ = &self.fixture.environ,
        }, "photo.lua");
        defer allocator.free(report);
        return (try test_children.parseReport(allocator, report)) orelse {
            std.debug.print("the helper said:\n{s}\n", .{report});
            return error.NoReport;
        };
    }
};

/// What zigame logs when it opens a graphics card, or the software one.
const opened_card = "adapter: ";

// `zigame check` lent the scripts a camera and its helpers had none, so a play
// test that waits for a photo passed or failed by which process took its file.
test "a script's photo comes out in a helper of `zigame check` as in the check itself, and nothing else opens the card" {
    var game: PhotoGame = undefined;
    try game.init();
    defer game.deinit();
    const checked = try game.check();
    defer allocator.free(checked.stdout);
    defer allocator.free(checked.stderr);
    errdefer std.debug.print("the check said:\n{s}{s}\n", .{ checked.stdout, checked.stderr });
    var helped = try game.helper();
    defer helped.deinit(allocator);
    try testing.expectEqual(1, helped.cases.len);
    errdefer std.debug.print("the helper said: {t} {s}\n", .{ helped.cases[0].outcome, helped.cases[0].message });
    const taken = helped.cases[0].outcome == .passed;
    const said = if (taken) "tests: 1 passed, 0 failed, 0 skipped" else helped.cases[0].message;
    try testing.expect(std.mem.find(u8, checked.stdout, said) != null);
    if (taken) try testing.expect(std.mem.find(u8, checked.stderr, opened_card) != null);

    // Played as a helper plays it, but for its log, which is read here.
    try game.fixture.tmp.dir.writeFile(io, .{ .sub_path = "game/tests/plain.lua", .data = "test(\"no photo\", function(t) t.load(\"scenes/main.json\") t.step(3) end)" });
    const plain = try child_run.run(allocator, io, .{
        .argv = &.{ zigame_exe.?, "test", game.root, "tests/plain.lua", "--no-pictures" },
        .environ_map = &game.fixture.environ,
        .create_no_window = true,
    });
    defer allocator.free(plain.stdout);
    defer allocator.free(plain.stderr);
    errdefer std.debug.print("without a photo:\n{s}{s}\n", .{ plain.stdout, plain.stderr });
    try testing.expect(std.mem.find(u8, plain.stdout, "ok: 1 passed, 0 failed, 0 skipped") != null);
    try testing.expectEqual(null, std.mem.find(u8, plain.stderr, opened_card));
}

test "with no graphics card a script's photo gets the same words in every process" {
    var game: PhotoGame = undefined;
    try game.init();
    defer game.deinit();
    // Vulkan alone, and none of its drivers.
    for ([_][2][]const u8{
        .{ "ZIGAME_BACKEND", "vulkan" }, .{ "VK_DRIVER_FILES", "/dev/null" }, .{ "VK_ICD_FILENAMES", "/dev/null" },
    }) |pair| try game.fixture.environ.put(pair[0], pair[1]);
    // A session with neither renderer nor camera: `zigame test` and `zigame mcp` there.
    const alone = try game.fixture.session.ops().runTests(allocator, .{ .dir = "tests" });
    defer Session.freeTestRunResult(allocator, alone);
    try testing.expectEqual(1, alone.cases.len);
    try testing.expectEqual(1, alone.failed);
    const words = alone.cases[0].message;
    errdefer std.debug.print("a session with no renderer said: {s}\n", .{words});
    try testing.expect(std.mem.find(u8, words, "take the photo") != null);

    var helped = try game.helper();
    defer helped.deinit(allocator);
    try testing.expectEqual(1, helped.cases.len);
    errdefer std.debug.print("the helper said: {t} {s}\n", .{ helped.cases[0].outcome, helped.cases[0].message });
    const checked = try game.check();
    defer allocator.free(checked.stdout);
    defer allocator.free(checked.stderr);
    errdefer std.debug.print("the check said:\n{s}{s}\n", .{ checked.stdout, checked.stderr });
    try testing.expectEqualStrings(words, helped.cases[0].message);
    try testing.expect(std.mem.find(u8, checked.stdout, words) != null);
}

/// A game with one play test, `tests/play.lua`, and what the commands say about it.
const PictureGame = struct {
    fixture: Fixture,
    root: []u8,

    fn init(self: *PictureGame, play: []const u8) !void {
        try self.fixture.init();
        errdefer self.fixture.deinit();
        try self.fixture.tmp.dir.writeFile(io, .{ .sub_path = "game/tests/play.lua", .data = play });
        self.root = try std.fs.path.join(allocator, &.{ self.fixture.base, "game" });
    }

    fn deinit(self: *PictureGame) void {
        allocator.free(self.root);
        self.fixture.deinit();
    }

    /// Vulkan alone, and none of its drivers.
    fn takeCard(self: *PictureGame) !void {
        for ([_][2][]const u8{
            .{ "ZIGAME_BACKEND", "vulkan" }, .{ "VK_DRIVER_FILES", "/dev/null" }, .{ "VK_ICD_FILENAMES", "/dev/null" },
        }) |pair| try self.fixture.environ.put(pair[0], pair[1]);
    }

    fn run(self: *PictureGame, command: []const u8, more: []const []const u8) !Said {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.appendSlice(allocator, &.{ zigame_exe.?, command, self.root });
        try argv.appendSlice(allocator, more);
        return .{ .result = try child_run.run(allocator, io, .{ .argv = argv.items, .environ_map = &self.fixture.environ, .create_no_window = true }) };
    }

    const Said = struct {
        result: std.process.RunResult,

        fn deinit(self: Said) void {
            allocator.free(self.result.stdout);
            allocator.free(self.result.stderr);
        }

        fn has(self: Said, words: []const u8) !void {
            if (std.mem.find(u8, self.result.stdout, words) != null) return;
            std.debug.print("\"{s}\" is not in what it said:\n{s}{s}\n", .{ words, self.result.stdout, self.result.stderr });
            return error.TestUnexpectedResult;
        }

        fn endsWith(self: Said, code: u8, words: []const u8) !void {
            const text = std.mem.trimEnd(u8, self.result.stdout, "\r\n");
            const last = text[if (std.mem.findScalarLast(u8, text, '\n')) |end| end + 1 else 0..];
            if (std.meta.eql(self.result.term, .{ .exited = code }) and std.mem.find(u8, last, words) != null) return;
            std.debug.print("ended with {any}, not {d} and \"{s}\":\n{s}{s}\n", .{ self.result.term, code, words, self.result.stdout, self.result.stderr });
            return error.TestUnexpectedResult;
        }
    };
};

const impossible_picture =
    \\test("a picture that can never be right", function(t)
    \\  t.load("scenes/main.json")
    \\  t.step(2)
    \\  t.expect_pixels({ x = 0, y = 0, w = 16, h = 16 }, { luma_min = 0.999, luma_max = 0.001 })
    \\end)
;

const nobody_looked = "1 test asks about a picture that nobody looked at: run `zigame test` where there is a graphics card";

// `zigame check` had nothing to draw with, and said "1 passed" of a test whose picture nobody had looked at.
test "with no graphics card a test that asks about a picture is skipped in every process, and the last line says so" {
    var game: PictureGame = undefined;
    try game.init(impossible_picture);
    defer game.deinit();
    try game.takeCard();

    const checked = try game.run("check", &.{});
    defer checked.deinit();
    try checked.has("tests: 0 passed, 0 failed, 1 skipped");
    try checked.has("test \"a picture that can never be right\" is skipped: t.expect_pixels: nobody looked at the picture, for nothing draws here (no graphics card, or --no-pictures)");
    try checked.endsWith(0, "ok: 0 errors, 0 warnings, but " ++ nobody_looked);
    // An open question is no error, and is not logged as one.
    try testing.expectEqual(null, std.mem.find(u8, checked.result.stderr, "no renderer in this session"));

    const tested = try game.run("test", &.{});
    defer tested.deinit();
    try tested.endsWith(0, "ok: 0 passed, 0 failed, 1 skipped in ");
    try tested.endsWith(0, ", but " ++ nobody_looked);

    const report = try game.run("test", &.{"--json"});
    defer report.deinit();
    try report.has("\"passed\": 0,");
    try report.has("\"not_looked_at\": 1,");
    var helped = (try test_children.parseReport(allocator, report.result.stdout)).?;
    defer helped.deinit(allocator);
    try testing.expectEqual(1, helped.skipped);
    try testing.expectEqual(.skipped, helped.cases[0].outcome);
    try testing.expect(std.mem.find(u8, helped.cases[0].message, "nobody looked at the picture") != null);
}

fn noCard(_: *anyopaque) ?ops_mod.Renderer {
    return null;
}

// Where nothing can draw at all there is no golden either: with the software card CI has, this fails when a helper isn't told.
test "a helper of `zigame check` makes no golden either" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const dir = fixture.tmp.dir;
    try dir.createDirPath(io, "game/goldens");
    for ([_][]const u8{ "one", "two", "three" }) |name| {
        var path: [64]u8 = undefined;
        var play: [160]u8 = undefined;
        try dir.writeFile(io, .{
            .sub_path = try std.fmt.bufPrint(&path, "game/goldens/{s}.lua", .{name}),
            .data = try std.fmt.bufPrint(&play, "test(\"{s}\", function(t) t.load(\"scenes/main.json\") t.step(600) t.expect_golden(\"{s}\") end)", .{ name, name }),
        });
    }
    fixture.allow();
    const session = fixture.session;
    // The helpers look for a card of their own, for this session might have one.
    session.play_tests.late_renderer = .{ .ctx = session, .start = noCard };
    const before = test_children.started_count.load(.monotonic);
    const result = try session.ops().runTests(allocator, .{ .dir = "goldens", .make_golden = false });
    defer Session.freeTestRunResult(allocator, result);
    try testing.expect(test_children.started_count.load(.monotonic) > before);
    try testing.expectError(error.FileNotFound, dir.access(io, "game/tests/golden", .{}));
    try testing.expectEqual([3]u32{ 0, 0, 3 }, [3]u32{ result.passed, result.failed, result.skipped });
}

test "`zigame check` looks at a picture as `zigame test` does, and makes no golden" {
    var game: PictureGame = undefined;
    try game.init(impossible_picture);
    defer game.deinit();
    const tested = try game.run("test", &.{});
    defer tested.deinit();
    // No card and no software one: the test above has that case.
    if (std.mem.find(u8, tested.result.stdout, "no graphics card here") != null) return error.SkipZigTest;
    try tested.endsWith(1, "failed: 0 passed, 1 failed, 0 skipped");
    const checked = try game.run("check", &.{});
    defer checked.deinit();
    try checked.has("tests: 0 passed, 1 failed, 0 skipped");
    try checked.has("the test asked for");
    try checked.endsWith(1, "failed: 1 errors, 0 warnings");
    // Left out by choice it is skipped, and no card is opened.
    const without = try game.run("check", &.{"--no-pictures"});
    defer without.deinit();
    try without.has("tests: 0 passed, 0 failed, 1 skipped");
    try without.endsWith(0, nobody_looked);
    try testing.expectEqual(null, std.mem.find(u8, without.result.stderr, opened_card));

    // A golden that is not there yet: a check leaves the project as it is, `zigame test` makes it, and then the check compares.
    const dir = game.fixture.tmp.dir;
    try dir.writeFile(io, .{ .sub_path = "game/tests/play.lua", .data = "test(\"it looks as it did\", function(t) t.load(\"scenes/main.json\") t.step(2) t.expect_golden(\"start\") end)" });
    const first = try game.run("check", &.{});
    defer first.deinit();
    try first.has("there is no tests/golden/start.png yet to compare with, and `zigame test` makes it");
    try first.endsWith(0, nobody_looked);
    try testing.expectError(error.FileNotFound, dir.access(io, "game/tests/golden/start.png", .{}));
    const makes = try game.run("test", &.{});
    defer makes.deinit();
    try makes.endsWith(0, "ok: 1 passed, 0 failed, 0 skipped");
    try dir.access(io, "game/tests/golden/start.png", .{});
    const second = try game.run("check", &.{});
    defer second.deinit();
    try second.has("tests: 1 passed, 0 failed, 0 skipped");
    try second.endsWith(0, "ok: 0 errors, 0 warnings");
}
