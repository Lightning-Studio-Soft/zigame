//! An upgrade tried on a copy, through the op every door calls: a store in a
//! temp folder with step 1's fake engines, a player that starts nothing and
//! writes down what it was asked, and a real project history for take and
//! undo (docs/PACKAGING.md → "Upgrading a project").
const std = @import("std");
const ops_mod = @import("ops.zig");
const upgrade_ops = @import("upgrade_ops.zig");
const upgrade = @import("../project/upgrade.zig");
const migrate = @import("../project/upgrade_migrate.zig");
const testing = @import("../package/engine_store_testing.zig");
const png = @import("../image/png.zig");
const api = @import("api.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const Dir = std.Io.Dir;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn expectSays(text: []const u8, wanted: []const u8) !void {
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

    const Call = struct { program: []u8, version: []u8, dir: []u8, named: []u8 };

    pub fn player(self: *Fake) upgrade_ops.play.Player {
        return .{ .ctx = self, .recordFn = recordFn };
    }

    pub fn deinit(self: *Fake) void {
        for (self.calls.items) |call| {
            allocator.free(call.program);
            allocator.free(call.version);
            allocator.free(call.dir);
            allocator.free(call.named);
        }
        self.calls.deinit(allocator);
    }

    fn recordFn(ctx: *anyopaque, arena: std.mem.Allocator, record_io: std.Io, request: upgrade_ops.play.Request) std.mem.Allocator.Error!upgrade.Record {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        const manifest_path = try std.fs.path.join(arena, &.{ request.dir, "project.json" });
        const manifest = Dir.cwd().readFileAlloc(record_io, manifest_path, arena, .limited(1 << 20)) catch "{}";
        const parsed = std.json.parseFromSliceLeaky(struct { engine: []const u8 = "" }, arena, manifest, .{ .ignore_unknown_fields = true }) catch return error.OutOfMemory;
        {
            self.mutex.lockUncancelable(record_io);
            defer self.mutex.unlock(record_io);
            self.calls.append(allocator, .{
                .program = try allocator.dupe(u8, request.program),
                .version = try allocator.dupe(u8, request.version),
                .dir = try allocator.dupe(u8, request.dir),
                .named = try allocator.dupe(u8, parsed.engine),
            }) catch return error.OutOfMemory;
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

    fn count(self: *Fake, version: []const u8) usize {
        var total: usize = 0;
        for (self.calls.items) |call| total += @intFromBool(std.mem.eql(u8, call.version, version));
        return total;
    }
};

/// A session on a small project that runs on 1.0.0, with the fixture's store
/// behind it and this zigame calling itself 1.2.0.
pub const Bench = struct {
    fixture: testing.Fixture = undefined,
    session: *ops_mod.Session = undefined,
    fake: Fake = .{},
    root: []u8 = &.{},
    folder: []u8 = &.{},

    pub fn init(self: *Bench, options: struct { old_engine_here: bool = true, git: bool = false }) !void {
        try self.fixture.init();
        errdefer self.fixture.deinit();
        if (options.old_engine_here) _ = try self.fixture.fetch("1.0.0");
        self.root = try self.fixture.sandbox.join(&.{"proj"});
        self.folder = try self.fixture.sandbox.join(&.{"upgrades"});
        {
            var project = try ops_mod.Project.createWithOptions(allocator, self.root, "empty", "Old", .{ .git = options.git });
            defer project.deinit();
            try project.setManifestKey(allocator, "engine", "\"1.0.0\"");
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

test "upgrade project: where another version runs the project's own, the report names that one as missing, and says why" {
    var bench: Bench = .{};
    try bench.init(.{ .old_engine_here = false });
    defer bench.deinit();
    try bench.fixture.standIn();
    bench.session.engine_versions_host.store = bench.fixture.store();
    const answer = try bench.tryAndWait(.{});
    defer allocator.free(answer);
    try expectSays(answer, "zigame 1.0.1 is not on this computer: `zigame engine fetch 1.0.1` gets it");
    try expectSays(answer, "This project names zigame 1.0.0");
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
    bench.session.upgrade_host.migrations = &migrations;
    const answer = try bench.tryAndWait(.{});
    defer allocator.free(answer);
    try expectSays(answer, "\"did\": [\n");
    try expectSays(answer, "a file every 1.2 project has");
    try expectSays(answer, "\"path\": \"notes.txt\"");
    try expectSays(answer, "\"path\": \"project.json\"");
}
