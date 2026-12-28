//! An upgrade tried on a copy, through the op every door calls: a store in a
//! temp folder with step 1's fake engines, a player that starts nothing and
//! writes down what it was asked, and a real project history for take and
//! undo (docs/PACKAGING.md → "Upgrading a project").
const std = @import("std");
const builtin = @import("builtin");
const ops_mod = @import("ops.zig");
const upgrade_ops = @import("upgrade_ops.zig");
const upgrade = @import("../project/upgrade.zig");
const behaviour = @import("../project/behaviour.zig");
const migrate = @import("../project/upgrade_migrate.zig");
const files_mod = @import("../project/upgrade_files.zig");
const renamed_fixture = @import("../ecs/renamed_fixture.zig");
const testing = @import("../package/engine_store_testing.zig");
const child_run = @import("../util/child_run.zig");
const png = @import("../image/png.zig");
const api = @import("api.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const Dir = std.Io.Dir;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

pub fn expectSays(text: []const u8, wanted: []const u8) !void {
    if (std.mem.indexOf(u8, text, wanted) != null) return;
    std.debug.print("\"{s}\" is not in:\n{s}\n", .{ wanted, text });
    return error.NotSaid;
}

/// A player that plays nothing: it writes a grey picture of the start scene,
/// reads which engine the copy names, and fails the test `jumps` on the new
/// side unless the copy has `fixed.txt`.
pub const Fake = struct {
    mutex: std.Io.Mutex = .init,
    calls: std.ArrayList(Call) = .empty,
    /// Each side waits for this before it answers: a try that is still running.
    hold: ?*std.atomic.Value(bool) = null,
    /// A report with one of each: the new side also draws the scene lighter,
    /// leaves a replay at frame 241, and takes longer a frame.
    rich: bool = false,
    /// The game saves while it is played, over a save it finds and as a new
    /// one, and a play test of its takes a snapshot.
    saves: bool = false,
    /// It ends while another scene is pictured, which the copy then starts with.
    scenes: bool = false,
    /// The version whose program ends at once, whatever it is asked.
    dead: []const u8 = "",

    /// `save` is what `saves/auto.json` said when the side began; "" when there
    /// was none.
    const Call = struct { program: []u8, version: []u8, dir: []u8, named: []u8, save: []u8 };

    pub fn player(self: *Fake) upgrade_ops.play.Player {
        return .{ .ctx = self, .recordFn = recordFn };
    }

    pub fn deinit(self: *Fake) void {
        for (self.calls.items) |call| {
            allocator.free(call.program);
            allocator.free(call.version);
            allocator.free(call.dir);
            allocator.free(call.named);
            allocator.free(call.save);
        }
        self.calls.deinit(allocator);
    }

    fn recordFn(ctx: *anyopaque, arena: std.mem.Allocator, record_io: std.Io, request: upgrade_ops.play.Request) std.mem.Allocator.Error!upgrade.Record {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        const manifest_path = try std.fs.path.join(arena, &.{ request.dir, "project.json" });
        const manifest = Dir.cwd().readFileAlloc(record_io, manifest_path, arena, .limited(1 << 20)) catch "{}";
        const parsed = std.json.parseFromSliceLeaky(struct { engine: []const u8 = "" }, arena, manifest, .{ .ignore_unknown_fields = true }) catch return error.OutOfMemory;
        const save_path = try std.fs.path.join(arena, &.{ request.dir, "saves", "auto.json" });
        const save = Dir.cwd().readFileAlloc(record_io, save_path, arena, .limited(1 << 20)) catch "";
        {
            self.mutex.lockUncancelable(record_io);
            defer self.mutex.unlock(record_io);
            self.calls.append(allocator, .{
                .program = try allocator.dupe(u8, request.program),
                .version = try allocator.dupe(u8, request.version),
                .dir = try allocator.dupe(u8, request.dir),
                .named = try allocator.dupe(u8, parsed.engine),
                .save = try allocator.dupe(u8, save),
            }) catch return error.OutOfMemory;
        }
        if (std.mem.eql(u8, request.version, self.dead)) return .{
            .engine = request.version,
            .pictures = try arena.dupe(upgrade.Picture, &.{.{ .scene = "scenes/main.json", .problem = "ended by signal 4" }}),
            .tests = .{ .problem = "ended by signal 4" },
        };
        if (self.saves) for ([_][]const u8{ "saves/auto.json", "saves/new.json", "snapshots/start.json" }) |path| {
            write(arena, request.dir, path, "played\n") catch return error.OutOfMemory;
        };
        if (self.scenes) {
            const other = try std.mem.replaceOwned(u8, arena, manifest, "scenes/main.json", "scenes/other.json");
            write(arena, request.dir, "project.json", other) catch return error.OutOfMemory;
        }
        if (self.hold) |go_on| while (!go_on.load(.acquire) and !request.cancelled.load(.acquire)) std.Io.sleep(record_io, .fromMilliseconds(1), .awake) catch {};
        const is_new = !std.mem.eql(u8, request.version, "1.0.0");
        var pixels: [8 * 8 * 4]u8 = @splat(if (self.rich and is_new) 140 else 90);
        const bytes = png.encodeRgba(arena, 8, 8, &pixels) catch return error.OutOfMemory;
        const picture = try std.fs.path.join(arena, &.{ request.out, "000.png" });
        Dir.cwd().writeFile(record_io, .{ .sub_path = picture, .data = bytes }) catch return error.OutOfMemory;
        const fixed_path = try std.fs.path.join(arena, &.{ request.dir, "fixed.txt" });
        const fixed = if (Dir.cwd().statFile(record_io, fixed_path, .{})) |_| true else |_| false;
        const cases = try arena.dupe(upgrade.Case, &.{
            .{ .name = "jumps", .file = "tests/jump.lua", .outcome = if (is_new and !fixed) .failed else .passed, .message = "the player stays on the ground" },
            .{ .name = "runs", .file = "tests/run.lua", .outcome = .passed },
        });
        if (!self.rich) return .{
            .engine = request.version,
            .pictures = try arena.dupe(upgrade.Picture, &.{.{ .scene = "scenes/main.json", .path = picture }}),
            .tests = .{ .cases = cases },
        };
        const digests = try arena.alloc(u64, 600);
        for (digests, 0..) |*digest, frame| digest.* = if (is_new and frame >= 240) 0xbad0 + frame else frame;
        return .{
            .engine = request.version,
            .pictures = try arena.dupe(upgrade.Picture, &.{.{ .scene = "scenes/main.json", .path = picture }}),
            .tests = .{ .cases = cases },
            .replays = try arena.dupe(upgrade.Replay, &.{.{ .name = "replays/boss.replay", .frames = digests.len, .digests = digests }}),
            .bench = .{ .frames = 120, .ms_per_frame = if (is_new) 6.3 else 4.1, .worst_frame_ms = if (is_new) 9.0 else 7.5, .peak_bytes = 180 << 20 },
        };
    }

    pub fn count(self: *Fake, version: []const u8) usize {
        var total: usize = 0;
        for (self.calls.items) |call| total += @intFromBool(std.mem.eql(u8, call.version, version));
        return total;
    }
};

pub fn write(arena: std.mem.Allocator, root: []const u8, path: []const u8, data: []const u8) !void {
    const whole = try std.fs.path.join(arena, &.{ root, path });
    try Dir.cwd().createDirPath(io, std.fs.path.dirname(whole).?);
    try Dir.cwd().writeFile(io, .{ .sub_path = whole, .data = data });
}

pub fn read(arena: std.mem.Allocator, root: []const u8, path: []const u8) ![]const u8 {
    return Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ root, path }), arena, .limited(1 << 20));
}

/// A session on a small project that runs on 1.0.0, with the fixture's store
/// behind it and this zigame calling itself 1.2.0.
pub const Bench = struct {
    fixture: testing.Fixture = undefined,
    session: *ops_mod.Session = undefined,
    fake: Fake = .{},
    root: []u8 = &.{},
    folder: []u8 = &.{},

    pub fn init(self: *Bench, options: struct { old_engine_here: bool = true, git: bool = false, engine: []const u8 = "\"1.0.0\"" }) !void {
        try self.fixture.init();
        errdefer self.fixture.deinit();
        if (options.old_engine_here) _ = try self.fixture.fetch("1.0.0");
        self.root = try self.fixture.sandbox.join(&.{"proj"});
        self.folder = try self.fixture.sandbox.join(&.{"upgrades"});
        {
            var project = try ops_mod.Project.createWithOptions(allocator, self.root, "empty", "Old", .{ .git = options.git });
            defer project.deinit();
            try project.setManifestKey(allocator, "engine", options.engine);
        }
        self.session = try ops_mod.Session.open(allocator, io, self.root);
        self.session.engine_versions_host = .{ .store = self.fixture.store(), .ours = "1.2.0" };
        self.session.upgrade_host = .{ .folder = self.folder, .player = self.fake.player(), .own_program = "/opt/zigame-1.2.0/zigame" };
        if (options.git) {
            const done = try self.session.ops().checkpoint(allocator, .{ .summary = "on 1.0.0", .kind = .direct_edit });
            ops_mod.Session.freeCheckpointResult(allocator, done);
        }
    }

    pub fn deinit(self: *Bench) void {
        self.session.deinit();
        self.fake.deinit();
        allocator.free(self.root);
        allocator.free(self.folder);
        self.fixture.deinit();
    }

    pub fn call(self: *Bench, request: api.UpgradeRequest) ![]u8 {
        return self.session.ops().upgradeProject(allocator, request);
    }

    /// Start or play again, wait for it, and answer the report.
    pub fn tryAndWait(self: *Bench, request: api.UpgradeRequest) ![]u8 {
        const started = try self.call(request);
        defer allocator.free(started);
        try expectSays(started, "\"state\": \"started\"");
        while (upgrade_ops.progress(self.session) != null) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
        return self.call(.{ .action = .report, .detail = true });
    }

    /// Everything in the project as it is now, as one checkpoint.
    pub fn checkpoint(self: *Bench) !void {
        const done = try self.session.ops().checkpoint(allocator, .{ .summary = "as it is", .kind = .direct_edit });
        ops_mod.Session.freeCheckpointResult(allocator, done);
    }

    /// The copy under way.
    pub fn copy(self: *Bench) ![]const u8 {
        const arena = self.fixture.arena.allocator();
        return upgrade_ops.copyPath(arena, upgrade_ops.tryFolder(self.session, arena).?);
    }

    /// What `git` says in the project, in `arena`.
    pub fn git(self: *Bench, arena: std.mem.Allocator, words: []const []const u8) ![]const u8 {
        var runner: @import("../history/git.zig").Runner = .{ .io = io, .root = self.root };
        return std.mem.trim(u8, try runner.output(arena, words), "\n");
    }

    pub fn engineOnDisk(self: *Bench, arena: std.mem.Allocator) ![]const u8 {
        const path = try std.fs.path.join(arena, &.{ self.root, "project.json" });
        const bytes = try Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
        const parsed = try std.json.parseFromSliceLeaky(struct { engine: []const u8 }, arena, bytes, .{ .ignore_unknown_fields = true });
        return parsed.engine;
    }
};

test "upgrade project: a try plays a copy on the project's own engine and on this one, names the differences worst first, and leaves the project as it was" {
    var bench: Bench = .{};
    try bench.init(.{});
    defer bench.deinit();
    const before = try testing.treeDigest(bench.root);

    const answer = try bench.tryAndWait(.{});
    defer allocator.free(answer);
    try expectSays(answer, "\"state\": \"reported\"");
    try expectSays(answer, "\"one_sided\": false");
    try expectSays(answer, "\"severity\": \"broken\"");
    try expectSays(answer, "passed on 1.0.0, fails on 1.2.0: the player stays on the ground");
    try expectSays(answer, "\"from\": \"1.0.0\"");
    try expectSays(answer, "\"to\": \"1.2.0\"");

    // The old engine was the store's checked program and saw the copy as it
    // was; this one saw it brought forward. Neither saw the project itself.
    try expectEqual(2, bench.fake.calls.items.len);
    const old = bench.fake.calls.items[0];
    try expectEqualStrings("1.0.0", old.version);
    try expectEqualStrings("1.0.0", old.named);
    try expect(std.mem.indexOf(u8, old.program, "engines") != null);
    const new = bench.fake.calls.items[1];
    try expectEqualStrings("/opt/zigame-1.2.0/zigame", new.program);
    try expectEqualStrings("1.2.0", new.named);
    try expect(!std.mem.startsWith(u8, new.dir, bench.root));
    try expect(std.mem.startsWith(u8, new.dir, bench.folder));

    try expectEqualStrings(&before, &(try testing.treeDigest(bench.root)));
    try expectEqual(0, bench.fixture.net.asked.items.len - 1); // the fixture's own fetch of 1.0.0, nothing since
}

test "upgrade project: taken, it is one upgrade checkpoint, and Undo of it brings back the files and the old engine" {
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const reported = try bench.tryAndWait(.{});
    allocator.free(reported);
    const taken = try bench.call(.{ .action = .take });
    defer allocator.free(taken);
    try expectSays(taken, "\"state\": \"taken\"");
    try expectEqualStrings("1.2.0", try bench.engineOnDisk(arena));
    try expectEqualStrings("1.2.0", bench.session.project.manifest().engine);

    var runner: @import("../history/git.zig").Runner = .{ .io = io, .root = bench.root };
    const subject = try runner.output(arena, &.{ "log", "-1", "--format=%s" });
    try expectEqualStrings("upgrade: 1.0.0 → 1.2.0", std.mem.trim(u8, subject, "\n"));
    const status = try runner.output(arena, &.{ "status", "--porcelain" });
    try expectEqualStrings("", std.mem.trim(u8, status, "\n"));
    // The copy is gone with the try.
    const none = try bench.call(.{ .action = .report });
    defer allocator.free(none);
    try expectSays(none, "\"state\": \"none\"");

    const undone = try bench.session.undoLastCheckpoint(allocator);
    defer ops_mod.Session.freeUndoResult(allocator, undone);
    try expectEqualStrings("upgrade: 1.0.0 → 1.2.0", undone.subject);
    try expectEqualStrings("1.0.0", try bench.engineOnDisk(arena));
}

test "upgrade project: what the game writes while it is played is no part of the upgrade, and each engine starts from the project's own saves" {
    var bench: Bench = .{};
    bench.fake.saves = true;
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try write(arena, bench.root, "saves/auto.json", "the person's\n");
    try bench.checkpoint();

    const first = try bench.tryAndWait(.{});
    allocator.free(first);
    try write(arena, try bench.copy(), "fixed.txt", "the jump is higher\n");
    const second = try bench.tryAndWait(.{ .action = .again });
    defer allocator.free(second);
    try expectSays(second, "\"name\": \"fixed.txt\"");
    try expect(std.mem.indexOf(u8, second, "saves/") == null);
    try expect(std.mem.indexOf(u8, second, "snapshots/") == null);
    try expectEqual(3, bench.fake.calls.items.len);
    for (bench.fake.calls.items) |call| try expectEqualStrings("the person's\n", call.save);

    const taken = try bench.call(.{ .action = .take });
    defer allocator.free(taken);
    try expectSays(taken, "\"state\": \"taken\"");
    try expectEqualStrings("the person's\n", try read(arena, bench.root, "saves/auto.json"));
    try expectEqualStrings("fixed.txt\nproject.json", try bench.git(arena, &.{ "show", "--format=", "--name-only", "HEAD" }));
    try expectEqualStrings("", try bench.git(arena, &.{ "status", "--porcelain" }));
}

test "upgrade project: a play that was cut short leaves the copy's saves to be put back when it is played again" {
    var bench: Bench = .{};
    bench.fake.saves = true;
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try write(arena, bench.root, "saves/auto.json", "the person's\n");
    try bench.checkpoint();
    const first = try bench.tryAndWait(.{});
    allocator.free(first);

    // zigame was closed while the game played: what it had is beside the copy.
    const copy = try bench.copy();
    const aside = try std.fs.path.join(arena, &.{ std.fs.path.dirname(copy).?, upgrade_ops.aside_dir });
    try write(arena, aside, "saves/auto.json", "the person's\n");
    try write(arena, copy, "saves/auto.json", "half a game\n");
    try write(arena, copy, "snapshots/start.json", "half a game\n");
    const second = try bench.tryAndWait(.{ .action = .again });
    allocator.free(second);
    try expectEqualStrings("the person's\n", bench.fake.calls.items[2].save);
    const taken = try bench.call(.{ .action = .take });
    defer allocator.free(taken);
    try expectEqualStrings("project.json", try bench.git(arena, &.{ "show", "--format=", "--name-only", "HEAD" }));
}

/// Start or play again, and close the editor while `phase` plays: the engine
/// ends at once, with whatever it had. Answers the report after it.
fn closedDuring(bench: *Bench, go_on: *std.atomic.Value(bool), phase: upgrade_ops.Phase, request: api.UpgradeRequest) ![]u8 {
    go_on.store(false, .release);
    bench.fake.hold = go_on;
    child_run.open();
    defer child_run.reset();
    const started = try bench.call(request);
    defer allocator.free(started);
    try expectSays(started, "\"state\": \"started\"");
    while (upgrade_ops.progress(bench.session)) |now| {
        if (now == phase and !go_on.load(.acquire)) {
            child_run.endAll();
            go_on.store(true, .release);
        }
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    return bench.call(.{ .action = .report });
}

test "upgrade project: a play the editor's closing cuts short leaves no report, and says how to go on" {
    var go_on: std.atomic.Value(bool) = .init(false);
    var bench: Bench = .{};
    try bench.init(.{ .old_engine_here = false });
    defer bench.deinit();

    // The new side: the files are forward, so the copy is played again.
    const late = try closedDuring(&bench, &go_on, .new_engine, .{});
    defer allocator.free(late);
    try expectSays(late, "\"state\": \"failed\"");
    try expectSays(late, "zigame closed before the try was done; the copy can be played again");
    const whole = try bench.tryAndWait(.{ .action = .again });
    defer allocator.free(whole);
    try expectSays(whole, "\"state\": \"reported\"");

    // The old side, before any file was brought forward.
    _ = try bench.fixture.fetch("1.0.0");
    allocator.free(try bench.call(.{ .action = .leave }));
    const early = try closedDuring(&bench, &go_on, .old_engine, .{});
    defer allocator.free(early);
    try expectSays(early, "\"state\": \"failed\"");
    try expectSays(early, "zigame closed before the try was done: it can be tried again");
    // No file was brought forward yet, so there is no copy to play: it starts anew.
    try expect(std.mem.indexOf(u8, early, "\"copy\": \"\"") != null);
    const anew = try bench.tryAndWait(.{ .action = .again });
    defer allocator.free(anew);
    try expectSays(anew, "\"state\": \"reported\"");
    try expectSays(anew, "\"one_sided\": false");
}

test "upgrade project: an old side that was cut short is played anew, and its half is never taken for the engine's answer" {
    var go_on: std.atomic.Value(bool) = .init(false);
    var bench: Bench = .{};
    try bench.init(.{ .old_engine_here = false });
    defer bench.deinit();
    allocator.free(try bench.tryAndWait(.{}));

    // Its engine is here now, and the editor closes while it plays.
    _ = try bench.fixture.fetch("1.0.0");
    allocator.free(try closedDuring(&bench, &go_on, .old_engine, .{ .action = .again }));
    const answer = try bench.tryAndWait(.{ .action = .again });
    defer allocator.free(answer);
    try expectSays(answer, "\"one_sided\": false");
    try expectEqual(2, bench.fake.count("1.0.0"));
}

test "upgrade project: a play that ended while it pictured a scene leaves the copy the project's own start scene" {
    var bench: Bench = .{};
    bench.fake.scenes = true;
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    allocator.free(try bench.tryAndWait(.{}));
    const copy = try bench.copy();
    const own = try read(arena, copy, "project.json");
    try expectSays(own, "\"default_scene\": \"scenes/main.json\"");

    // zigame was closed meanwhile: what the copy had is beside it.
    const aside = try std.fs.path.join(arena, &.{ std.fs.path.dirname(copy).?, upgrade_ops.aside_dir });
    try write(arena, aside, "project.json", own);
    try write(arena, copy, "project.json", try std.mem.replaceOwned(u8, arena, own, "scenes/main.json", "scenes/other.json"));
    bench.fake.scenes = false;
    allocator.free(try bench.tryAndWait(.{ .action = .again }));
    try expectEqualStrings(own, try read(arena, copy, "project.json"));
    const taken = try bench.call(.{ .action = .take });
    defer allocator.free(taken);
    try expectEqualStrings(own, try read(arena, bench.root, "project.json"));
}

test "upgrade project: a key that is in project.json twice is named, with its lines, before anything is copied" {
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try write(arena, bench.root, "project.json", "{\n  \"//\": \"the game\",\n  \"//\": \"and its window\",\n  \"name\": \"Old\",\n  \"engine\": \"1.0.0\"\n}\n");
    const refused = try bench.call(.{});
    defer allocator.free(refused);
    try expectSays(refused, "\"state\": \"refused\"");
    try expectSays(refused, "project.json says \\\"//\\\" twice, on lines 2 and 3");
    try expect(upgrade_ops.readState(arena, io, upgrade_ops.tryFolder(bench.session, arena).?) == null);
    try expectEqual(@as(usize, 0), bench.fake.calls.items.len);
}

test "upgrade project: a file git ignores stays as it is, since no checkpoint could bring it back, and the answer names it" {
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ignored = try read(arena, bench.root, ".gitignore");
    try write(arena, bench.root, ".gitignore", try std.mem.concat(arena, u8, &.{ ignored, "\nprivate/\n*.local.json\n" }));
    const notes = struct {
        const private = [_][]const u8{
            "data/mine.local.json",
            // git says such a name in quotes; Windows has none.
            if (builtin.os.tag == .windows) "private/note two.json" else "private/note \"two\".json",
            "private/notes.json",
        };
        fn run(context: migrate.Context) migrate.Error!void {
            for (private ++ .{ "data/shared.json", "private/added.json" }) |path| write(context.arena, context.root, path, "after\n") catch return error.IoFailed;
        }
    };
    for (notes.private ++ .{"data/shared.json"}) |path| try write(arena, bench.root, path, "before\n");
    try bench.checkpoint();
    const migrations = [_]migrate.Migration{.{ .to = "1.2.0", .what = "a note is written anew", .run = notes.run }};
    bench.session.upgrade_host.chain.migrations = &migrations;
    const reported = try bench.tryAndWait(.{});
    allocator.free(reported);

    const taken = try bench.call(.{ .action = .take });
    defer allocator.free(taken);
    try expectSays(taken, "\"state\": \"taken\"");
    try expectSays(taken, "Left as they were, as git ignores them and Undo could not bring them back: data/mine.local.json, private/added.json, private/note ");
    for (notes.private) |path| try expectEqualStrings("before\n", try read(arena, bench.root, path));
    try std.testing.expectError(error.FileNotFound, read(arena, bench.root, "private/added.json"));
    try expectEqualStrings("after\n", try read(arena, bench.root, "data/shared.json"));
    try expectEqualStrings("data/shared.json\nproject.json", try bench.git(arena, &.{ "show", "--format=", "--name-only", "HEAD" }));
}

test "upgrade project: a linked folder, which a copy would be without, stops it before anything is copied; a linked file is played and stays a link" {
    // A link there takes a right that few accounts have.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root = try Dir.cwd().openDir(io, bench.root, .{});
    defer root.close(io);
    try root.createDirPath(io, "../shared/art");
    try root.symLink(io, "../shared/art", "assets", .{ .is_directory = true });
    const refused = try bench.call(.{ .action = .start });
    defer allocator.free(refused);
    try expectSays(refused, "\"state\": \"refused\"");
    try expectSays(refused, "assets is a link to a folder, and an upgrade is tried on a copy of the project, which would be without it");
    try root.deleteFile(io, "assets");
    // The one file every upgrade writes.
    try root.rename("project.json", root, "../shared/project.json", io);
    try root.symLink(io, "../shared/project.json", "project.json", .{});
    const linked = try bench.call(.{ .action = .start });
    defer allocator.free(linked);
    try expectSays(linked, "\"state\": \"refused\"");
    try expectSays(linked, "project.json is a link here");
    try root.rename("../shared/project.json", root, "project.json", io);
    try expectEqual(@as(usize, 0), bench.fake.calls.items.len);
    try expectError(error.FileNotFound, Dir.cwd().access(io, upgrade_ops.tryFolder(bench.session, arena).?, .{}));

    try write(arena, bench.root, "../shared/fixed.txt", "everybody's\n");
    try root.symLink(io, "../shared/fixed.txt", "fixed.txt", .{});
    try bench.checkpoint();
    allocator.free(try bench.tryAndWait(.{}));
    try expectEqualStrings("everybody's\n", try read(arena, try bench.copy(), "fixed.txt"));
    try write(arena, try bench.copy(), "fixed.txt", "changed in the copy\n");
    const taken = try bench.call(.{ .action = .take });
    defer allocator.free(taken);
    try expectSays(taken, "\"state\": \"taken\"");
    try expectSays(taken, "Left as it was, as it is a link here: fixed.txt");
    try expectEqualStrings("1.2.0", try bench.engineOnDisk(arena));
    try expectEqualStrings("everybody's\n", try read(arena, bench.root, "../shared/fixed.txt"));
    try expectEqual(.sym_link, (try root.statFile(io, "fixed.txt", .{ .follow_symlinks = false })).kind);
}

test "upgrade project: a file it adds is taken beside a change nobody saved yet, which is a checkpoint of its own" {
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try write(arena, bench.root, "data/shared.json", "before\n");
    try bench.checkpoint();
    try write(arena, bench.root, "data/shared.json", "before, and a change\n");
    const migrations = [_]migrate.Migration{.{ .to = "1.2.0", .what = "a note more, and a note written anew", .run = struct {
        fn run(context: migrate.Context) migrate.Error!void {
            for ([_][]const u8{ "data/shared.json", "data/more.json" }) |path| write(context.arena, context.root, path, "after\n") catch return error.IoFailed;
        }
    }.run }};
    bench.session.upgrade_host.chain.migrations = &migrations;
    const reported = try bench.tryAndWait(.{});
    allocator.free(reported);
    const taken = try bench.call(.{ .action = .take });
    defer allocator.free(taken);
    try expectSays(taken, "\"state\": \"taken\"");
    try expectEqualStrings("data/more.json\ndata/shared.json\nproject.json", try bench.git(arena, &.{ "show", "--format=", "--name-only", "HEAD" }));
    try expectEqualStrings("before, and a change", try bench.git(arena, &.{ "show", "HEAD~1:data/shared.json" }));
}

test "upgrade project: hundreds of files are taken as one checkpoint, on no command line longer than Windows takes" {
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const files = struct {
        const count = 300;
        fn path(buffer: []u8, index: usize) []const u8 {
            return std.fmt.bufPrint(buffer, "data/{s}/{d}.json", .{ "a_folder_with_a_name_as_long_as_a_careful_person_gives_one/" ++ "and_another_one_in_it_with_a_long_name_too", index }) catch unreachable;
        }
        fn writeAll(all_arena: std.mem.Allocator, root: []const u8, data: []const u8) !void {
            var buffer: [256]u8 = undefined;
            for (0..count) |index| try write(all_arena, root, path(&buffer, index), data);
        }
        fn run(context: migrate.Context) migrate.Error!void {
            writeAll(context.arena, context.root, "after\n") catch return error.IoFailed;
        }
    };
    try files.writeAll(arena, bench.root, "before\n");
    try bench.checkpoint();
    // One of them has a change nobody saved.
    var buffer: [256]u8 = undefined;
    try write(arena, bench.root, files.path(&buffer, 7), "before, and a change\n");
    const migrations = [_]migrate.Migration{.{ .to = "1.2.0", .what = "every note is written anew", .run = files.run }};
    bench.session.upgrade_host.chain.migrations = &migrations;
    const reported = try bench.tryAndWait(.{});
    allocator.free(reported);
    const taken = try bench.call(.{ .action = .take });
    defer allocator.free(taken);
    try expectSays(taken, "\"state\": \"taken\"");
    const names = try bench.git(arena, &.{ "show", "--format=", "--name-only", "HEAD" });
    try expectEqual(files.count + 1, std.mem.countScalar(u8, names, '\n') + 1);
    try expectEqualStrings(files.path(&buffer, 7), try bench.git(arena, &.{ "show", "--format=", "--name-only", "HEAD~1" }));
}

test "upgrade project: with the project's engine not on this computer nothing is fetched, and the new side is reported alone" {
    var bench: Bench = .{};
    try bench.init(.{ .old_engine_here = false });
    defer bench.deinit();
    const answer = try bench.tryAndWait(.{});
    defer allocator.free(answer);
    try expectSays(answer, "\"one_sided\": true");
    try expectSays(answer, "zigame 1.0.0 is not on this computer: `zigame engine fetch 1.0.0` gets it");
    try expectSays(answer, "fails on 1.2.0: the player stays on the ground");
    try expectEqual(0, bench.fixture.net.asked.items.len);
    try expectEqual(1, bench.fake.calls.items.len);
}

test "upgrade project: whatever a project calls its engine, the command that is suggested for it has one word there" {
    // As they stand in project.json.
    for ([_][2][]const u8{
        .{ "\"0.9.0\"", "`zigame engine fetch 0.9.0`" },
        .{ "\"1.0.0; echo met\"", "`zigame engine fetch \\\"1.0.0; echo met\\\"`" },
        .{ "\"1.0.0`; echo met; `\"", "`zigame engine fetch <version>`" },
        .{ "\"$(echo met)\"", "`zigame engine fetch <version>`" },
        .{ "\"1.0.0\\\" & echo met & \\\"\"", "`zigame engine fetch <version>`" },
    }) |case| {
        errdefer std.debug.print("with \"engine\": {s}\n", .{case[0]});
        var bench: Bench = .{};
        try bench.init(.{ .old_engine_here = false, .engine = case[0] });
        defer bench.deinit();
        const answer = try bench.tryAndWait(.{});
        defer allocator.free(answer);
        errdefer std.debug.print("answered: {s}\n", .{answer});
        var from: usize = 0;
        var said: usize = 0;
        while (std.mem.indexOfPos(u8, answer, from, "`zigame engine fetch ")) |at| : (from = at + 1) {
            said += 1;
            try expect(std.mem.startsWith(u8, answer[at..], case[1]));
        }
        try expect(said > 0);
    }
}

test "upgrade project: where another version runs the project's own, the report names that one as missing, and says why" {
    var bench: Bench = .{};
    try bench.init(.{ .old_engine_here = false });
    defer bench.deinit();
    try bench.fixture.standIn();
    bench.session.engine_versions_host.store = bench.fixture.store();
    const answer = try bench.tryAndWait(.{});
    defer allocator.free(answer);
    try expectSays(answer, "zigame 1.0.1 (the same version as 1.0.0, built for every computer) is not on this computer: `zigame engine fetch 1.0.1` gets it");
    try expectSays(answer, "then play the try again");
}

test "upgrade project: a fix made in the copy is played again without starting over, and the old side is not played twice" {
    var bench: Bench = .{};
    try bench.init(.{});
    defer bench.deinit();
    const first = try bench.tryAndWait(.{});
    defer allocator.free(first);
    try expectSays(first, "\"severity\": \"broken\"");

    const folder = upgrade_ops.tryFolder(bench.session, bench.fixture.arena.allocator()).?;
    const copy = try upgrade_ops.copyPath(bench.fixture.arena.allocator(), folder);
    const fix = try std.fs.path.join(bench.fixture.arena.allocator(), &.{ copy, "fixed.txt" });
    try Dir.cwd().writeFile(io, .{ .sub_path = fix, .data = "the jump is higher\n" });

    const second = try bench.tryAndWait(.{ .action = .again });
    defer allocator.free(second);
    try expect(std.mem.indexOf(u8, second, "\"severity\": \"broken\"") == null);
    try expectSays(second, "\"name\": \"fixed.txt\"");
    try expectSays(second, "added in the copy since it was brought forward");
    try expectEqual(1, bench.fake.count("1.0.0"));
    try expectEqual(2, bench.fake.count("1.2.0"));
}

test "upgrade project: take refuses, writing nothing, while the game plays and when a file it changes was changed in the project since the copy" {
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const reported = try bench.tryAndWait(.{});
    allocator.free(reported);
    // Taking it rewrites files under a game that plays: not until it stops.
    bench.session.play_state = .playing;
    const playing = try bench.call(.{ .action = .take });
    defer allocator.free(playing);
    try expectSays(playing, "the game is playing");
    try expectEqualStrings("1.0.0", try bench.engineOnDisk(arena));
    bench.session.play_state = .stopped;

    try bench.session.project.setManifestKey(allocator, "name", "\"Renamed\"");
    const before = try testing.treeDigest(bench.root);
    const refused = try bench.call(.{ .action = .take });
    defer allocator.free(refused);
    try expectSays(refused, "\"state\": \"refused\"");
    try expectSays(refused, "changed in the project since the copy was made: project.json");
    try expectEqualStrings(&before, &(try testing.treeDigest(bench.root)));
    try expectEqualStrings("1.0.0", try bench.engineOnDisk(arena));

    const left = try bench.call(.{ .action = .leave });
    defer allocator.free(left);
    try expectSays(left, "\"state\": \"left\"");
    try expect(upgrade_ops.readState(arena, io, upgrade_ops.tryFolder(bench.session, arena).?) == null);
}

/// The project's own files, without what git keeps of them.
pub fn filesOf(arena: std.mem.Allocator, bench: *Bench) ![]const files_mod.File {
    return files_mod.files(arena, io, bench.root);
}

/// Nothing in the project is other than `was`, git has nothing to say of it,
/// and the session runs on the project's own engine.
pub fn expectAsItWas(arena: std.mem.Allocator, bench: *Bench, was: []const files_mod.File) !void {
    const changed = try files_mod.changes(arena, was, try filesOf(arena, bench));
    for (changed) |change| std.debug.print("{s} was {t}\n", .{ change.path, change.how });
    try expectEqual(@as(usize, 0), changed.len);
    try expectEqualStrings("", try bench.git(arena, &.{ "status", "--porcelain" }));
    try expectEqualStrings("1.0.0", bench.session.project.manifest().engine);
}

/// Taken now, as one checkpoint with `files` in it, and Undo brings back `was`.
pub fn expectTaken(arena: std.mem.Allocator, bench: *Bench, files: []const u8, was: []const files_mod.File) !void {
    const taken = try bench.call(.{ .action = .take });
    defer allocator.free(taken);
    try expectSays(taken, "\"state\": \"taken\"");
    try expectEqualStrings(files, try bench.git(arena, &.{ "show", "--format=", "--name-only", "HEAD" }));
    try expectEqualStrings("", try bench.git(arena, &.{ "status", "--porcelain" }));
    try expectEqualStrings("1.2.0", bench.session.project.manifest().engine);
    const undone = try bench.session.undoLastCheckpoint(allocator);
    defer ops_mod.Session.freeUndoResult(allocator, undone);
    // As the editor's watch of the project's files does after an Undo.
    try bench.session.project.reloadManifest(allocator);
    try expectAsItWas(arena, bench, was);
}

test "upgrade project: a take git makes no checkpoint of leaves the project as it was, says why, and goes through once the cause is gone" {
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    allocator.free(try bench.tryAndWait(.{}));
    try write(arena, try bench.copy(), "fixed.txt", "the jump is higher\n");
    const was = try filesOf(arena, &bench);

    // A git that stopped midway leaves its lock behind.
    try write(arena, bench.root, ".git/index.lock", "");
    const refused = try bench.call(.{ .action = .take });
    defer allocator.free(refused);
    try expectSays(refused, "\"state\": \"refused\"");
    try expectSays(refused, "index.lock");
    try expectSays(refused, "The project is as it was");
    try Dir.cwd().deleteFile(io, try std.fs.path.join(arena, &.{ bench.root, ".git/index.lock" }));
    try expectAsItWas(arena, &bench, was);

    // Git takes the files and then not the checkpoint: a signature it cannot make.
    _ = try bench.git(arena, &.{ "config", "commit.gpgSign", "true" });
    _ = try bench.git(arena, &.{ "config", "gpg.program", "no-such-program" });
    const unsigned = try bench.call(.{ .action = .take });
    defer allocator.free(unsigned);
    try expectSays(unsigned, "\"state\": \"refused\"");
    try expectSays(unsigned, "no-such-program");
    try expectAsItWas(arena, &bench, was);
    _ = try bench.git(arena, &.{ "config", "--unset", "commit.gpgSign" });

    try expectTaken(arena, &bench, "fixed.txt\nproject.json", was);
}

test "upgrade project: a file that cannot be written takes the ones before it back, and the answer names it" {
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try write(arena, bench.root, "scripts/gone.lua", "-- not needed since\n");
    try write(arena, bench.root, "scripts/kept.lua", "-- before\n");
    try bench.checkpoint();
    allocator.free(try bench.tryAndWait(.{}));
    const copy = try bench.copy();
    try write(arena, copy, "scripts/kept.lua", "-- after\n");
    try write(arena, copy, "scripts/new/one.lua", "-- new\n");
    try write(arena, copy, "zzz.txt", "the last one\n");
    try Dir.cwd().deleteFile(io, try std.fs.path.join(arena, &.{ copy, "scripts/gone.lua" }));
    const was = try filesOf(arena, &bench);

    // A folder is in its place: no file goes there on any system.
    try write(arena, bench.root, "zzz.txt/inside.txt", "the person's\n");
    try bench.checkpoint();
    const with_folder = try filesOf(arena, &bench);
    const refused = try bench.call(.{ .action = .take });
    defer allocator.free(refused);
    try expectSays(refused, "\"state\": \"refused\"");
    try expectSays(refused, "zzz.txt could not be written: there is a folder of that name");
    try expectSays(refused, "The project is as it was");
    try expectAsItWas(arena, &bench, with_folder);

    try Dir.cwd().deleteTree(io, try std.fs.path.join(arena, &.{ bench.root, "zzz.txt" }));
    try bench.checkpoint();
    try expectTaken(arena, &bench, "project.json\nscripts/gone.lua\nscripts/kept.lua\nscripts/new/one.lua\nzzz.txt", was);
}

/// What a zigame leaves that was ended while it wrote the files of a take:
/// some of them, and its notes of them all.
pub fn cutShort(arena: std.mem.Allocator, bench: *Bench, written: []const []const u8) !void {
    return cutShortOf(arena, bench.session, written);
}

/// `cutShort`, of the try `session`'s project has.
pub fn cutShortOf(arena: std.mem.Allocator, session: *ops_mod.Session, written: []const []const u8) !void {
    const folder = upgrade_ops.tryFolder(session, arena).?;
    const state = upgrade_ops.readState(arena, io, folder).?;
    const copy = try std.fs.path.join(arena, &.{ folder, "copy" });
    const changes = try files_mod.changes(arena, state.files, try files_mod.files(arena, io, copy));
    var files = try upgrade_ops.takeFiles(session, arena, folder, state, changes);
    _ = try upgrade_ops.beginTaking(&files, state, .{});
    for (written) |path| try write(arena, session.project.root, path, try read(arena, files.copy, path));
}

test "upgrade project: what a zigame left that was ended while it wrote is put back before anything else is said or done" {
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try write(arena, bench.root, "scripts/kept.lua", "-- before\n");
    try bench.checkpoint();
    allocator.free(try bench.tryAndWait(.{}));
    try write(arena, try bench.copy(), "fixed.txt", "the jump is higher\n");
    try write(arena, try bench.copy(), "scripts/kept.lua", "-- after\n");
    const was = try filesOf(arena, &bench);
    const every = [_][]const u8{ "fixed.txt", "project.json", "scripts/kept.lua" };

    // Ended after none of them, some and all.
    for (0..every.len + 1) |count| {
        try cutShort(arena, &bench, every[0..count]);
        const said = try bench.call(.{ .action = .report });
        defer allocator.free(said);
        try expectSays(said, "\"state\": \"reported\"");
        try expectAsItWas(arena, &bench, was);
    }
    try cutShort(arena, &bench, every[1..]);
    try expectTaken(arena, &bench, "fixed.txt\nproject.json\nscripts/kept.lua", was);

    // A file somebody changed since is theirs, and `leave` says so.
    allocator.free(try bench.tryAndWait(.{}));
    try write(arena, try bench.copy(), "fixed.txt", "the jump is higher\n");
    try cutShort(arena, &bench, every[0..2]);
    try write(arena, bench.root, "fixed.txt", "changed since\n");
    const left = try bench.call(.{ .action = .leave });
    defer allocator.free(left);
    try expectSays(left, "\"state\": \"left\"");
    try expectSays(left, "the project is as it was but for fixed.txt");
    try expectEqualStrings("changed since\n", try read(arena, bench.root, "fixed.txt"));
    try expectEqualStrings("1.0.0", try bench.engineOnDisk(arena));
}

test "upgrade project: while another zigame writes it into the project, this one puts nothing back, takes nothing and leaves nothing" {
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    allocator.free(try bench.tryAndWait(.{}));
    try write(arena, try bench.copy(), "fixed.txt", "the jump is higher\n");
    const was = try filesOf(arena, &bench);

    var other = (try upgrade_ops.take_mod.Turn.begin(io, arena, upgrade_ops.tryFolder(bench.session, arena).?, .some)).?;
    try cutShort(arena, &bench, &.{"fixed.txt"});
    for ([_]@FieldType(api.UpgradeRequest, "action"){ .report, .take, .leave, .again }) |action| {
        const said = try bench.call(.{ .action = action });
        defer allocator.free(said);
        try expectSays(said, "\"state\": \"refused\"");
        try expectSays(said, "another zigame is writing this upgrade into the project right now");
        try expectEqualStrings("the jump is higher\n", try read(arena, bench.root, "fixed.txt"));
    }
    // It ended without getting through.
    other.end(io);
    const said = try bench.call(.{ .action = .report });
    defer allocator.free(said);
    try expectSays(said, "\"state\": \"reported\"");
    try expectAsItWas(arena, &bench, was);
}

test "upgrade project: one ended right after its checkpoint was made is taken, and nothing of it is put back" {
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    allocator.free(try bench.tryAndWait(.{}));
    try write(arena, try bench.copy(), "fixed.txt", "the jump is higher\n");
    try cutShort(arena, &bench, &.{ "fixed.txt", "project.json" });
    try bench.session.project.reloadManifest(allocator);
    _ = try bench.git(arena, &.{ "add", "fixed.txt", "project.json" });
    _ = try bench.git(arena, &.{ "commit", "-q", "-m", "upgrade: 1.0.0 → 1.2.0" });

    // Leaving it is too late, and the answer says so once.
    const left = try bench.call(.{ .action = .leave });
    defer allocator.free(left);
    try expectSays(left, "\"state\": \"taken\"");
    try expectSays(left, try bench.git(arena, &.{ "rev-parse", "HEAD" }));
    const none = try bench.call(.{ .action = .leave });
    defer allocator.free(none);
    try expectSays(none, "\"state\": \"none\"");
    try expectEqualStrings("1.2.0", try bench.engineOnDisk(arena));
    try expectEqualStrings("the jump is higher\n", try read(arena, bench.root, "fixed.txt"));
    try expectEqualStrings("", try bench.git(arena, &.{ "status", "--porcelain" }));
}

test "upgrade project: a file taken from the copy, and one the upgrade wrote anew, keeps being a program" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    allocator.free(try bench.tryAndWait(.{}));
    const copy = try bench.copy();
    const tool = try std.fs.path.join(arena, &.{ copy, "tools/build.sh" });
    try write(arena, copy, "tools/build.sh", "#!/bin/sh\n");
    try Dir.cwd().setFilePermissions(io, tool, .executable_file, .{});
    // As a step of the upgrade writes a file.
    try @import("../util/whole_file.zig").replace(io, tool, "#!/bin/sh\necho built\n", .{});
    const taken = try bench.call(.{ .action = .take });
    defer allocator.free(taken);
    try expectSays(taken, "\"state\": \"taken\"");
    const stat = try Dir.cwd().statFile(io, try std.fs.path.join(arena, &.{ bench.root, "tools/build.sh" }), .{});
    try expect(stat.permissions.toMode() & 0o111 == 0o111);
    try expectEqualStrings("100755", (try bench.git(arena, &.{ "ls-tree", "HEAD", "tools/build.sh" }))[0..6]);
}

test "upgrade project: refused for a project already on this version, a version older than its own, and an untrusted project" {
    var bench: Bench = .{};
    try bench.init(.{});
    defer bench.deinit();
    const older = try bench.call(.{ .to = "0.9.0" });
    defer allocator.free(older);
    try expectSays(older, "an upgrade never goes back");
    const newer = try bench.call(.{ .to = "2.0.0" });
    defer allocator.free(newer);
    try expectSays(newer, "is newer than this one (1.2.0)");
    const word = try bench.call(.{ .to = "latest" });
    defer allocator.free(word);
    try expectSays(word, "that is not a version");

    bench.session.trusted = false;
    const untrusted = try bench.call(.{});
    defer allocator.free(untrusted);
    try expectSays(untrusted, "the project is not trusted");
    bench.session.trusted = true;

    try bench.session.project.setManifestKey(allocator, "engine", "\"1.2.0\"");
    const same = try bench.call(.{});
    defer allocator.free(same);
    try expectSays(same, "already on zigame 1.2.0");
    try expectEqual(0, bench.fake.calls.items.len);
}

test "upgrade project: on this version already, it goes on when something is written the way an older zigame wrote it" {
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try bench.session.project.setManifestKey(allocator, "engine", "\"1.2.0\"");
    try bench.session.registry.register(renamed_fixture.grip);
    bench.session.upgrade_host.chain.registry = &bench.session.registry;
    const path = try std.fs.path.join(arena, &.{ bench.root, "scripts", "hand.lua" });
    try Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    // A name nobody can be sure of is no reason to go on.
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "bag = {}\nfunction bag:get(name) end\nfunction hold(thing) return thing:get(\"Clasp\") end\n" });
    const same = try bench.call(.{});
    try expectSays(same, "already on zigame 1.2.0, and nothing in it is written the way an older one wrote it");
    allocator.free(same);

    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "function on_start(self) self:get(\"Clasp\").range = 1 end\n" });
    const answer = try bench.tryAndWait(.{});
    defer allocator.free(answer);
    try expectSays(answer, "Grip.range is called Grip.reach since zigame 1.2.0: 1 place in 1 file");
    // Both sides are this zigame's, before and after.
    try expectEqual(2, bench.fake.count("1.2.0"));
    const taken = try bench.call(.{ .action = .take });
    defer allocator.free(taken);
    try expectSays(taken, "every old name is written anew");
    try std.testing.expectEqualStrings("function on_start(self) self:get(\"Grip\").reach = 1 end\n", try Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 16)));
}

test "upgrade project: what zigame does otherwise since stays as it was, and the report says what turning it on would change" {
    const made_up = [_]behaviour.Change{
        .{ .name = "soft_landing", .title = "A soft landing", .since = "1.1.0", .now = "a fall ends softly", .before = "a fall ends hard" },
        .{ .name = "loud_rain", .title = "Rain indoors", .since = "1.3.0", .now = "rain is heard indoors", .before = "rain is heard outside" },
    };
    behaviour.pretended = &made_up;
    defer behaviour.pretended = &.{};
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const answer = try bench.tryAndWait(.{});
    defer allocator.free(answer);
    try expectSays(answer, "the project still behaves as on zigame 1.0.0: soft_landing");
    try expectSays(answer, "\"now\": \"a fall ends softly\"");
    // 1.2.0 knows nothing of what came after it.
    try expect(std.mem.indexOf(u8, answer, "loud_rain") == null);

    const taken = try bench.call(.{ .action = .take });
    defer allocator.free(taken);
    const said: behaviour.Said = .in(bench.session.project.manifest());
    try expectEqualStrings("1.2.0", said.engine);
    try expectEqualStrings("1.0.0", said.version());
    try expect(!said.isOn(made_up[0]));

    // Turned on, it is one checkpoint, and nothing of it stays in the file.
    const turned = try bench.session.ops().behaviour(allocator, .{ .turn = "soft_landing" });
    defer allocator.free(turned);
    const path = try std.fs.path.join(arena, &.{ bench.root, "project.json" });
    const now = try Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 16));
    try expect(std.mem.indexOf(u8, now, behaviour.key) == null);
}

test "upgrade project: the chain the copy is brought forward by runs, and the report names what it changed" {
    var bench: Bench = .{};
    try bench.init(.{});
    defer bench.deinit();
    const migrations = [_]migrate.Migration{.{ .to = "1.2.0", .what = "a file every 1.2 project has", .run = struct {
        fn run(context: migrate.Context) migrate.Error!void {
            const path = std.fs.path.join(context.arena, &.{ context.root, "notes.txt" }) catch return error.OutOfMemory;
            Dir.cwd().writeFile(context.io, .{ .sub_path = path, .data = "1.2\n" }) catch return error.IoFailed;
        }
    }.run }};
    bench.session.upgrade_host.chain.migrations = &migrations;
    const answer = try bench.tryAndWait(.{});
    defer allocator.free(answer);
    try expectSays(answer, "\"did\": [\n");
    try expectSays(answer, "a file every 1.2 project has");
    try expectSays(answer, "\"path\": \"notes.txt\"");
    try expectSays(answer, "\"path\": \"project.json\"");
}
