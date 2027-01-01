//! Who plays a recording (`replay_engine.zig`): the version that made it when
//! it is on this machine, in a copy of the project, and this one otherwise,
//! which then says what gets the other. No engine is started: a stand-in
//! answers with what 1.0.0 prints.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const replay_engine = @import("replay_engine.zig");
const harness = @import("../harness/harness.zig");
const events = @import("../harness/events.zig");
const play = @import("upgrade_ops_play.zig");
const Patience = @import("../harness/patience.zig").Patience;
const engine_start = @import("../package/engine_store_start.zig");
const store_testing = @import("../package/engine_store_testing.zig");
const Game = @import("save_on_load_tests.zig").Game;

const allocator = std.testing.allocator;
const io = std.testing.io;
const Dir = std.Io.Dir;
const Session = ops_mod.Session;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

/// The 1.0.0 of these tests: what it was started with, and what it answers.
pub const Old = struct {
    says: []const u8 = "",
    fails: []const u8 = "",
    calls: std.atomic.Value(usize) = .init(0),
    argv: std.ArrayList([]const u8) = .empty,
    arena: std.heap.ArenaAllocator = .init(allocator),
    /// The copy it was given: its files as they were, and where it was.
    scene: []const u8 = "",
    notes: []const u8 = "",
    had_cache: bool = false,
    cwd: []const u8 = "",
    /// The events of its run, which it writes where `--trace` says.
    trace: []const u8 = "",
    /// What its environment says of the project's trust and of who plays.
    trust: ?[]const u8 = null,
    plays_itself: ?[]const u8 = null,
    /// It plays until this is true, or it is stopped, which closing the session does too. However long that takes: a test on a slow machine
    /// counts frames meanwhile.
    hold: ?*std.atomic.Value(bool) = null,
    playing: std.atomic.Value(bool) = .init(false),
    stopped: std.atomic.Value(bool) = .init(false),

    fn runner(self: *Old) play.Runner {
        return .{ .context = self, .runFn = run };
    }

    fn run(context: *anyopaque, arena: std.mem.Allocator, argv: []const []const u8, cwd: []const u8, environ: *const std.process.Environ.Map, stop: play.Stop) std.mem.Allocator.Error!play.Ran {
        _ = arena;
        const self: *Old = @ptrCast(@alignCast(context));
        const mine = self.arena.allocator();
        _ = self.calls.fetchAdd(1, .acq_rel);
        if (self.hold) |go_on| {
            self.playing.store(true, .release);
            var patience: Patience = .start(io, "the old version to be let go");
            while (!go_on.load(.acquire)) {
                _ = patience.due();
                if (stop) |flag| if (flag.load(.acquire)) {
                    self.stopped.store(true, .release);
                    return .{ .ok = false, .problem = "stopped" };
                };
                std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            }
        }
        self.trust = if (environ.get("ZIGAME_TRUST")) |value| try mine.dupe(u8, value) else null;
        self.plays_itself = if (environ.get(engine_start.this_engine_env)) |value| try mine.dupe(u8, value) else null;
        self.argv = .empty;
        for (argv) |word| try self.argv.append(mine, try mine.dupe(u8, word));
        self.cwd = try mine.dupe(u8, cwd);
        var dir = Dir.cwd().openDir(io, cwd, .{}) catch return .{ .ok = false, .problem = "no folder" };
        defer dir.close(io);
        self.scene = dir.readFileAlloc(io, "scenes/main.json", mine, .limited(1 << 20)) catch "";
        self.notes = dir.readFileAlloc(io, "NOTES.md", mine, .limited(1 << 20)) catch "";
        self.had_cache = if (dir.access(io, ".zigame/marker", .{})) |_| true else |_| false;
        for (argv, 0..) |word, index| if (std.mem.eql(u8, word, "--trace")) {
            Dir.cwd().writeFile(io, .{ .sub_path = argv[index + 1], .data = self.trace }) catch {};
        };
        // What an engine leaves where it plays.
        dir.createDirPath(io, "saves") catch {};
        dir.writeFile(io, .{ .sub_path = "saves/auto.json", .data = "the copy's" }) catch {};
        return .{ .ok = self.fails.len == 0, .stdout = self.says, .problem = self.fails };
    }

    fn deinit(self: *Old) void {
        self.arena.deinit();
    }
};

/// A store that knows 1.0.0, for a session that is then the released 1.1.0.
pub const Older = struct {
    store: *store_testing.Fixture,
    old: *Old,
    copies: []const u8,

    /// `kept`: 1.0.0 is on this machine.
    pub fn init(session: *Session, kept: bool) !Older {
        const store = try allocator.create(store_testing.Fixture);
        errdefer allocator.destroy(store);
        try store.init();
        errdefer store.deinit();
        if (kept) _ = try store.fetch("1.0.0");
        const old = try allocator.create(Old);
        errdefer allocator.destroy(old);
        old.* = .{};
        const copies = try std.fs.path.join(store.arena.allocator(), &.{ store.sandbox.path(), "copies" });
        session.engine_versions_host.store = store.store();
        session.engine_versions_host.ours = "1.1.0";
        session.engine_versions_host.released = true;
        session.upgrade_host.folder = copies;
        session.upgrade_host.runner = old.runner();
        return .{ .store = store, .old = old, .copies = copies };
    }

    /// After the session's.
    pub fn deinit(self: *Older) void {
        self.old.deinit();
        allocator.destroy(self.old);
        self.store.deinit();
        allocator.destroy(self.store);
    }

    /// Whether every copy is gone again.
    pub fn copiesGone(self: *const Older) !bool {
        var dir = Dir.cwd().openDir(io, self.copies, .{ .iterate = true }) catch return true;
        defer dir.close(io);
        var iterator = dir.iterate();
        return try iterator.next(io) == null;
    }
};

/// A game whose zigame is the released 1.1.0, and 1.0.0 beside it.
pub const Bench = struct {
    game: Game,
    older: Older,
    old: *Old,

    pub fn init(kept: bool) !Bench {
        var game = try Game.start("function on_update(self, dt) end", "scenes/main.json");
        errdefer game.deinit();
        const older = try Older.init(game.session, kept);
        return .{ .game = game, .older = older, .old = older.old };
    }

    pub fn deinit(self: *Bench) void {
        self.game.deinit();
        self.older.deinit();
    }

    /// A recording by `engine`, three frames long; its digest at frame 1 is
    /// what this game computes there, or not.
    pub fn record(self: *Bench, engine: []const u8, right: bool) !void {
        try self.game.write("replays/bug.replay", "{\"zigame_replay\":1,\"scene\":\"scenes/main.json\",\"seed\":1}\n{\"frame\":2}\n");
        const measured = try self.game.session.ops().replay(allocator, .{ .path = "replays/bug.replay", .digests = true });
        defer Session.freeReplayResult(allocator, measured);
        try expectEqualStrings("", measured.note);
        const text = try std.fmt.allocPrint(self.game.arena.allocator(),
            \\{{"zigame_replay":1,"scene":"scenes/main.json","seed":1,"engine":"{s}"}}
            \\{{"frame":1,"digest":"{x:0>16}"}}
            \\{{"frame":2}}
        , .{ engine, if (right) measured.digests[1] else measured.digests[1] ^ 1 });
        try self.game.write("replays/bug.replay", text);
    }

    fn replay(self: *Bench, request: api.ReplayRequest) !api.ReplayResult {
        return self.game.session.ops().replay(allocator, request);
    }

    pub fn copiesGone(self: *const Bench) !bool {
        return self.older.copiesGone();
    }
};

pub const old_answer =
    \\note: this replay was recorded against different project bytes; it may not reproduce
    \\note: 2 row(s) could not be injected; the log names each one
    \\0 016e63a8436a15a1
    \\1 b89b11265971b4c0
    \\2 930c87a17e3f8e39
    \\frame 1: digest b89b11265971b4c0, the recording says fdaf3cf7bba8f2d8
    \\replayed 3 frames of /games/it; final digest 0000000000000001/bug.replay; final digest 930c87a17e3f8e39
    \\DIVERGED at frame 1: this run is not the recorded one
    \\
;

test "a recording another version made is played by that version, in a copy of the project" {
    var bench = try Bench.init(true);
    defer bench.deinit();
    try bench.record("1.0.0", true);
    try bench.game.write(".zigame/marker", "a cache of this version's");
    const session = bench.game.session;
    const before = try store_testing.treeDigest(bench.game.root);
    const frame = session.frame;
    bench.old.says = old_answer;
    const result = try bench.replay(.{ .path = "replays/bug.replay", .until = 2, .digests = true });
    defer Session.freeReplayResult(allocator, result);

    // Its answer, line for line.
    try expectEqual(@as(u64, 3), result.frames);
    try expectEqual(@as(?u64, 1), result.diverged_frame);
    try expectEqual(@as(?u64, 0xb89b11265971b4c0), result.diverged_digest);
    try expectEqual(@as(?u64, 0xfdaf3cf7bba8f2d8), result.expected_digest);
    try expectEqual(@as(u64, 0x930c87a17e3f8e39), result.final_digest);
    try std.testing.expectEqualSlices(u64, &.{ 0x016e63a8436a15a1, 0xb89b11265971b4c0, 0x930c87a17e3f8e39 }, result.digests);
    try expect(result.project_changed and !result.reproduced());
    try expectEqual(@as(u32, 2), result.skipped_inputs);
    try expectEqualStrings("1.0.0", result.recorded_on);
    try expectEqualStrings("1.0.0", result.played_on);
    try expectEqualStrings("recorded on zigame 1.0.0, which played it, in a copy of the project", result.note);

    // One program, the store's, on a copy that is outside the project and
    // carries no cache of this version's.
    const argv = bench.old.argv.items;
    try expectEqual(@as(usize, 1), bench.old.calls.load(.acquire));
    try expect(std.mem.indexOf(u8, argv[0], "1.0.0") != null and std.fs.path.isAbsolute(argv[0]));
    const recording = try std.fs.path.join(bench.game.arena.allocator(), &.{ bench.game.root, "replays", "bug.replay" });
    for ([_][]const u8{ "run", bench.old.cwd, "--headless", "--replay", recording, "--until", "2", "--digest" }, argv[1..]) |expected, word| try expectEqualStrings(expected, word);
    try expectEqual(@as(usize, 9), argv.len);
    // It plays the recording itself, and is not told that the project is
    // trusted, whatever this session was.
    try expect(session.trusted);
    try expectEqual(@as(?[]const u8, null), bench.old.trust);
    try expectEqualStrings("1", bench.old.plays_itself.?);
    try expect(!std.mem.startsWith(u8, bench.old.cwd, bench.game.root));
    try expect(bench.old.scene.len > 0 and !bench.old.had_cache);
    // Nothing of it is left, in the project or beside it.
    try expectEqualStrings(&before, &try store_testing.treeDigest(bench.game.root));
    try expect(try bench.copiesGone());
    try expectEqual(frame, session.frame);
}

/// Where a host's events go, kept as text.
const Heard = struct {
    text: std.ArrayList(u8) = .empty,

    fn sink(self: *Heard) events.Sink {
        return .{ .ctx = self, .write = write };
    }

    fn write(ctx: *anyopaque, line: []const u8) void {
        const self: *Heard = @ptrCast(@alignCast(ctx));
        self.text.appendSlice(allocator, line) catch unreachable;
    }
};

test "the events of a run on another version go where this host's events go" {
    var bench = try Bench.init(true);
    defer bench.deinit();
    try bench.record("1.0.0", true);
    var heard: Heard = .{};
    defer heard.text.deinit(allocator);
    bench.game.session.event_log.sink = heard.sink();
    defer bench.game.session.event_log.sink = null;
    bench.old.says = old_answer;
    bench.old.trace =
        \\{"frame":1,"seq":0,"kind":"collision","entity":3,"name":"Coin","detail":{"with":"Hero"}}
        \\{"frame":2,"seq":1,"kind":"event","entity":null,"name":"","detail":"won"}
        \\
    ;
    const result = try bench.replay(.{ .path = "replays/bug.replay" });
    defer Session.freeReplayResult(allocator, result);
    try expectEqualStrings(bench.old.trace, heard.text.items);
    // Through a file of its own, outside the project and the copy it plays.
    const argv = bench.old.argv.items;
    const path = for (argv, 0..) |word, index| {
        if (std.mem.eql(u8, word, "--trace")) break argv[index + 1];
    } else return error.NotTold;
    try expect(std.fs.path.isAbsolute(path) and !std.mem.startsWith(u8, path, bench.game.root) and !std.mem.startsWith(u8, path, bench.old.cwd));
    try expect(try bench.copiesGone());
}

test "a project with a linked folder plays its recording here, as a copy would be without it, and a linked file is in the copy" {
    // A link there takes a right that few accounts have.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var bench = try Bench.init(true);
    defer bench.deinit();
    var root = try Dir.cwd().openDir(io, bench.game.root, .{});
    defer root.close(io);
    try root.createDirPath(io, "../shared/art");
    try root.writeFile(io, .{ .sub_path = "../shared/notes.md", .data = "how the coins work\n" });
    try root.symLink(io, "../shared/notes.md", "NOTES.md", .{});
    // No part of the game: a tool's own folder, and a link that leads nowhere.
    try root.createDirPath(io, ".tool");
    try root.symLink(io, "../../shared/art", ".tool/art", .{ .is_directory = true });
    try root.symLink(io, "../shared/nothing", "gone", .{});
    try bench.record("1.0.0", false);
    bench.old.says = old_answer;
    const there = try bench.replay(.{ .path = "replays/bug.replay" });
    defer Session.freeReplayResult(allocator, there);
    try expectEqualStrings("1.0.0", there.played_on);
    try expectEqual(@as(usize, 1), bench.old.calls.load(.acquire));
    try expectEqualStrings("how the coins work\n", bench.old.notes);

    try root.createDirPath(io, "assets");
    try root.symLink(io, "../../shared/art", "assets/art", .{ .is_directory = true });
    const here = try bench.replay(.{ .path = "replays/bug.replay" });
    defer Session.freeReplayResult(allocator, here);
    try expectEqual(@as(usize, 1), bench.old.calls.load(.acquire));
    try expectEqualStrings("1.1.0", here.played_on);
    try expectEqualStrings("recorded on zigame 1.0.0 and played on 1.1.0, where it can come out differently: assets/art is a link to a folder, which a copy of the project would be without", here.note);
    try expect(try bench.copiesGone());
}

test "a copy that a stopped program left goes with the next one, and a young one and anything else stays" {
    var bench = try Bench.init(true);
    defer bench.deinit();
    try bench.record("1.0.0", true);
    bench.old.says = old_answer;
    const arena = bench.game.arena.allocator();
    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    // Two of a day and more ago, one of a minute ago, a clock that was ahead,
    // and names that no copy has.
    const kept = [_][]const u8{
        try std.fmt.allocPrint(arena, "replay-{d}-0011223344556677", .{now - 60}),
        try std.fmt.allocPrint(arena, "replay-{d}-0011223344556677", .{now + 5000}),
        "replay-mine",
        "replay-1000",
        "platformer-0011223344556677",
    };
    const left = [_][]const u8{
        "replay-1000-0011223344556677",
        try std.fmt.allocPrint(arena, "replay-{d}-8899aabbccddeeff", .{now - 25 * 60 * 60}),
    };
    for (kept ++ left) |name| {
        const folder = try std.fs.path.join(arena, &.{ bench.older.copies, name, "copy" });
        try Dir.cwd().createDirPath(io, folder);
        try Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ folder, "project.json" }), .data = "{}" });
    }
    const result = try bench.replay(.{ .path = "replays/bug.replay" });
    defer Session.freeReplayResult(allocator, result);
    try expectEqual(@as(usize, 1), bench.old.calls.load(.acquire));

    var dir = try Dir.cwd().openDir(io, bench.older.copies, .{ .iterate = true });
    defer dir.close(io);
    var found: usize = 0;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |_| found += 1;
    try expectEqual(kept.len, found);
    for (kept) |name| try dir.access(io, try std.fs.path.join(arena, &.{ name, "copy", "project.json" }), .{});
}

test "a version that is not on this machine: this one plays its recording and says what fetches it" {
    var bench = try Bench.init(false);
    defer bench.deinit();
    try bench.record("1.0.0", false);
    const result = try bench.replay(.{ .path = "replays/bug.replay" });
    defer Session.freeReplayResult(allocator, result);
    try expectEqual(@as(?u64, 1), result.diverged_frame);
    try expectEqualStrings("1.0.0", result.recorded_on);
    try expectEqualStrings("1.1.0", result.played_on);
    try expectEqualStrings("recorded on zigame 1.0.0 and played on 1.1.0, where it can come out differently: zigame 1.0.0 is not on this computer: `zigame engine fetch 1.0.0` gets it (1 MB)", result.note);
    try expectEqual(@as(usize, 0), bench.old.calls.load(.acquire));
    // Nothing was asked of the network.
    try expectEqual(@as(usize, 0), bench.older.store.net.asked.items.len);

    // Where another version runs what this one made, that is the one to get.
    try bench.older.store.standIn();
    bench.game.session.engine_versions_host.store = bench.older.store.store();
    const stands_in = try bench.replay(.{ .path = "replays/bug.replay" });
    defer Session.freeReplayResult(allocator, stands_in);
    try expect(std.mem.endsWith(u8, stands_in.note, "differently: zigame 1.0.1 (the same version as 1.0.0, built for every computer) is not on this computer: `zigame engine fetch 1.0.1` gets it (1 MB)"));
    bench.older.store.both = null;
    bench.game.session.engine_versions_host.store = bench.older.store.store();

    // One that comes out the same has nothing to fetch.
    try bench.record("1.0.0", true);
    const same = try bench.replay(.{ .path = "replays/bug.replay" });
    defer Session.freeReplayResult(allocator, same);
    try expect(same.reproduced());
    try expectEqualStrings("recorded on zigame 1.0.0 and played on 1.1.0, where every digest matched", same.note);
}

test "this version plays its own recordings, one that names nobody, and any other when it is asked to" {
    var bench = try Bench.init(true);
    defer bench.deinit();
    const host = &bench.game.session.engine_versions_host;
    for ([_]struct { by: []const u8, note: []const u8, asked: bool = false, released: bool = true, native: bool = false }{
        .{ .by = "1.1.0", .note = "" },
        .{ .by = "", .note = "" },
        .{ .by = "one point \\u001b[2J", .note = "" },
        .{ .by = "1.0.0", .asked = true, .note = "recorded on zigame 1.0.0 and played on 1.1.0, where it can come out differently" },
        .{ .by = "1.0.0", .released = false, .note = "recorded on zigame 1.0.0 and played on 1.1.0, where it can come out differently: a development build plays every recording itself" },
        .{ .by = "0.9.0", .note = "recorded on zigame 0.9.0 and played on 1.1.0, where it can come out differently: no zigame 0.9.0 was released, as far as this zigame knows (`zigame engine fetch 0.9.0` looks for it in the list of releases)" },
        .{ .by = "1.0.0", .native = true, .note = "recorded on zigame 1.0.0 and played on 1.1.0, where it can come out differently: the project has native code, which was built for this version" },
    }) |case| {
        host.released = case.released;
        if (case.native) try bench.game.write("src/root.zig", "// the game's own components\n");
        try bench.record(case.by, false);
        const result = try bench.replay(.{ .path = "replays/bug.replay", .this_engine = case.asked });
        defer Session.freeReplayResult(allocator, result);
        try expectEqualStrings(case.note, result.note);
        try expectEqualStrings(if (case.note.len > 0) case.by else "", result.recorded_on);
        try expectEqual(@as(?u64, 1), result.diverged_frame);
    }
    try expectEqual(@as(usize, 0), bench.old.calls.load(.acquire));
}

test "a recording played here finds the project's saved games and leaves them as they are, so it plays the same again" {
    var game = try Game.start(
        \\function on_start(self) self:set_position(#zigame.save.list(), 0, 0) end
        \\function on_update(self, dt) zigame.save.write("auto") zigame.save.write("more") end
    , "scenes/title.json");
    defer game.deinit();
    const arena = game.arena.allocator();
    var root = try Dir.cwd().openDir(io, game.root, .{});
    defer root.close(io);
    const mine = "{ \"zigame_save\": 1, \"note\": \"the person's\" }";
    try game.write("saves/auto.json", mine);
    try game.write("replays/bug.replay", "{\"zigame_replay\":1,\"scene\":\"scenes/main.json\",\"seed\":1}\n{\"frame\":2}\n");
    const plays = struct {
        fn digest(played: *Game) !u64 {
            const result = try played.session.ops().replay(allocator, .{ .path = "replays/bug.replay" });
            defer Session.freeReplayResult(allocator, result);
            return result.final_digest;
        }
    };
    const first = try plays.digest(&game);
    try expectEqualStrings(mine, try root.readFileAlloc(io, "saves/auto.json", arena, .limited(1 << 16)));
    try expectError(error.FileNotFound, root.access(io, "saves/more.json", .{}));
    try expectEqual(first, try plays.digest(&game));
    // The game did look: without that save it starts elsewhere.
    try root.deleteTree(io, "saves");
    try expect(first != try plays.digest(&game));
    try expectError(error.FileNotFound, root.access(io, "saves", .{}));
    // What it saved is gone with it.
    var cache = try root.openDir(io, ".zigame", .{ .iterate = true });
    defer cache.close(io);
    var entries = cache.iterate();
    while (try entries.next(io)) |entry| try expect(!std.mem.startsWith(u8, entry.name, "save"));

    // A `saves` that is a link is no reason not to play it.
    if (@import("builtin").os.tag == .windows) return;
    try root.symLink(io, "..", "saves", .{});
    _ = try plays.digest(&game);
}

test "a version that cannot play it leaves the recording to this one, and says so" {
    var bench = try Bench.init(true);
    defer bench.deinit();
    try bench.record("1.0.0", false);
    bench.old.says = "zigame: replays/bug.replay is not a replay this engine reads (see the log above)\n";
    bench.old.fails = "it ended by signal 11";
    const result = try bench.replay(.{ .path = "replays/bug.replay" });
    defer Session.freeReplayResult(allocator, result);
    try expectEqual(@as(usize, 1), bench.old.calls.load(.acquire));
    try expectEqualStrings("1.1.0", result.played_on);
    try expectEqualStrings("recorded on zigame 1.0.0 and played on 1.1.0, where it can come out differently: zigame 1.0.0 could not play it: it ended by signal 11", result.note);
    try expect(try bench.copiesGone());
}

test "a recording a newer zigame wrote in a way of its own is that version's to play, or is refused with its name" {
    var bench = try Bench.init(true);
    defer bench.deinit();
    const newer = "{\"zigame_replay\":99,\"tracks\":[],\"engine\":\"1.0.0\"}\n";
    try bench.game.write("replays/new.replay", newer);
    bench.old.says = "replayed 9 frames of new.replay; final digest 000000000000000a\n";
    const result = try bench.replay(.{ .path = "replays/new.replay" });
    defer Session.freeReplayResult(allocator, result);
    try expectEqual(@as(u64, 9), result.frames);
    try expectEqual(@as(u64, 10), result.final_digest);
    try expect(result.reproduced());

    try bench.game.write("replays/new.replay", "{\"zigame_replay\":99,\"tracks\":[],\"engine\":\"1.3.0\"}\n");
    try expectError(error.NewerFile, bench.replay(.{ .path = "replays/new.replay" }));
    const arena = bench.game.arena.allocator();
    const place: replay_engine.Place = try .of(bench.game.session, arena);
    const choice = try replay_engine.choose(&place, arena, "1.3.0", false);
    try expect(choice.engine == null);
    try expectEqualStrings("no zigame 1.3.0 was released, as far as this zigame knows (`zigame engine fetch 1.3.0` looks for it in the list of releases)", choice.away);
}

test "the list says which zigame made a recording, when that is another one" {
    var bench = try Bench.init(false);
    defer bench.deinit();
    try bench.record("1.0.0", true);
    try bench.game.write("replays/mine.replay", "{\"zigame_replay\":1,\"scene\":\"scenes/main.json\",\"seed\":1,\"engine\":\"1.1.0\"}\n");
    const list = try bench.game.session.ops().listReplays(allocator);
    defer Session.freeReplaySummaries(allocator, list);
    try expectEqual(@as(usize, 2), list.len);
    try expectEqualStrings("1.0.0", list[0].recorded_on);
    try expectEqualStrings("", list[1].recorded_on);
}

test "the zigame that recorded a file is named where this one draws it, with how to see it there" {
    var bench = try Bench.init(false);
    defer bench.deinit();
    const session = bench.game.session;
    const arena = bench.game.arena.allocator();
    const store = bench.older.store;
    // What the players had changed is in the first line too, before its end.
    const settings = try arena.alloc(u8, 40 * 1024);
    @memset(settings, 'a');
    const long = try std.fmt.allocPrint(arena, "{{\"zigame_replay\":2,\"player_settings\":\"{s}\",\"engine\":\"1.0.0\"}}\n{{\"frame\":2}}\n", .{settings});
    for ([_]struct { file: []const u8, text: ?[]const u8, recorder: []const u8 = "" }{
        .{ .file = "replays/old.replay", .text = "{\"zigame_replay\":1,\"engine\":\"1.0.0\"}\n{\"frame\":2}\n", .recorder = "1.0.0" },
        .{ .file = "replays/long.replay", .text = long, .recorder = "1.0.0" },
        .{ .file = "replays/mine.replay", .text = "{\"zigame_replay\":1,\"engine\":\"1.1.0\"}\n" },
        .{ .file = "replays/nobody.replay", .text = "{\"zigame_replay\":1}\n" },
        .{ .file = "replays/odd.replay", .text = "{\"zigame_replay\":1,\"engine\":\"one point \\u001b[2J\"}\n" },
        .{ .file = "replays/gone.replay", .text = null },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.file});
        if (case.text) |text| try bench.game.write(case.file, text);
        try expectEqualStrings(case.recorder, try replay_engine.recorderOf(session, arena, try session.project.resolve(arena, case.file)));
        const note = try replay_engine.drawnHere(session, arena, ".", case.file, false);
        try expectEqualStrings(if (case.recorder.len == 0) "" else "recorded on zigame 1.0.0 and drawn on 1.1.0, where it can come out differently: zigame 1.0.0 is not on this computer: `zigame engine fetch 1.0.0` gets it (1 MB)", note);
    }
    // A path out of the project is the capture's to refuse.
    try expectEqualStrings("", try replay_engine.drawnHere(session, arena, ".", "../elsewhere.replay", false));

    _ = try store.fetch("1.0.0");
    const differently = "recorded on zigame 1.0.0 and drawn on 1.1.0, where it can come out differently";
    const old = "replays/old.replay";
    try expectEqualStrings(differently ++ ": `zigame run \"my game\" --replay replays/old.replay --watch` plays it on 1.0.0", try replay_engine.drawnHere(session, arena, "my game", old, false));
    // Asked for with --this-engine, as the editor's videos are: no more to say.
    try expectEqualStrings(differently, try replay_engine.drawnHere(session, arena, "my game", old, true));
    session.engine_versions_host.released = false;
    try expectEqualStrings(differently ++ ": a development build plays every recording itself", try replay_engine.drawnHere(session, arena, "my game", old, false));
}

test "who made a recording is read from any header, and from nothing else" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{
        .{ "{\"zigame_replay\":1,\"engine\":\"1.0.0\"}\n{\"frame\":1,\"engine\":\"9.9.9\"}", "1.0.0" },
        .{ "\n\n{\"engine\":\"2.0.0\",\"zigame_replay\":7}", "2.0.0" },
        .{ "{\"zigame_replay\":1}\n{\"engine\":\"1.0.0\"}", "" },
        .{ "{\"zigame_replay\":1,\"engine\":100}", "" },
        .{ "[\"engine\",\"1.0.0\"]", "" },
        .{ "not a replay", "" },
        .{ "", "" },
    }) |case| try expectEqualStrings(case[1], try harness.replay.madeBy(arena, case[0]));
}

test "what 1.0.0 prints of a replay is read whole, and half an answer is none" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const said = play.readReplay(arena, old_answer) orelse return error.Unread;
    try expectEqual(@as(u64, 3), said.frames);
    // The file's own name may hold the words before the digest.
    try expectEqual(@as(u64, 0x930c87a17e3f8e39), said.final_digest);
    try expectEqual(@as(usize, 3), said.digests.len);
    // One that ended before its last line answered nothing; the upgrade's
    // record still has the digests it got to.
    const cut = "0 016e63a8436a15a1\n1 b89b11265971b4c0\n";
    try expect(play.readReplay(arena, cut) == null);
    try expectEqual(@as(u64, 2), play.parseReplay(arena, "replays/bug.replay", cut).frames);
    try expect(play.readReplay(arena, "") == null);
    try expect(play.readReplay(arena, "replayed many frames of x; final digest zz\nreplayed 0 frames of x; final digest 1") == null);
}
