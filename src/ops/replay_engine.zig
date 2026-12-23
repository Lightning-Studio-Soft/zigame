//! **A recording plays on the zigame that made it** (docs/TESTING.md →
//! "Replays"). A `.replay` is input and the digests it led to, and another
//! version may lead somewhere else with the same input. So the `replay` op
//! asks here first, by the version the recording names:
//!
//! - this one, or none: it plays here, as ever;
//! - another one that is on this machine plays it itself. Its program runs in
//!   a copy of the project (`<cache>/zigame/replays/`), as it writes its own
//!   schemas and the game's saves where it plays, and it is not told that the
//!   project is trusted. The copy is deleted after, or by the next recording
//!   when the program was stopped before it could (`util/scratch_dir.zig`);
//! - another one that is not here: this one plays it, and the answer says
//!   which version plays it as it was recorded, and what fetches that.
//!
//! This one also plays it when it is asked to (`this_engine`), when it is a
//! development build, when the project has native code, whose library was
//! built for this version (a replay starts no build), and when the project has
//! a link to a folder, which a copy would be without.
//!
//! What happened in the run goes where this host's events go, whoever played
//! it (`handOn`).
//!
//! All of it but the answer works on a copy of what it needs of the Session
//! (`Place`), so a host with a window does it on a thread of its own
//! (`replay_background.zig`).
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const engine_versions_ops = @import("engine_versions_ops.zig");
const upgrade_ops = @import("upgrade_ops.zig");
const files_mod = @import("../project/upgrade_files.zig");
const runtimes = @import("../package/runtimes.zig");
const engine_store = @import("../package/engine_store.zig");
const engine_release = @import("../package/engine_release.zig");
const engine_start = @import("../package/engine_store_start.zig");
const compiler = @import("../native/compiler.zig");
const replay_file = @import("../harness/replay.zig");
const output_file = @import("../harness/output_file.zig");
const player_settings = @import("../runtime/player_settings.zig");
const scratch_dir = @import("../util/scratch_dir.zig");
const log = @import("../util/log.zig").scoped(.ops);

const play = upgrade_ops.play;
const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;

/// Whether this build can start another program: the browser's cannot.
pub const possible = upgrade_ops.possible;
/// The folder of the copies, beside `upgrades/` in the cache.
pub const dir_name = "replays";
/// What such a folder is called before its time.
const copy_kind = "replay";
/// How long another version may take over one recording.
const max_seconds = 600;
/// The most of a recording that is read for its first line, which also holds
/// what its players had changed for themselves.
pub const first_line_bytes = 16 * 1024 + player_settings.max_bytes;

/// **What playing a recording on another version needs of a Session**, copied
/// from it.
pub const Place = struct {
    io: std.Io,
    /// The project, absolute.
    root: []const u8,
    /// The version this zigame is, and whether it is a release.
    ours: []const u8,
    released: bool,
    /// This host keeps the events of a run.
    keeps_events: bool,
    /// The versions on this machine, in a build that can start one.
    store: ?engine_store.Store = null,
    /// The folder of the copies; null when this machine has none for them.
    copies: ?[]const u8 = null,
    /// A test's stand-in for the program.
    runner: ?play.Runner = null,
    stop: play.Stop = null,

    /// `session`'s, its words in `arena`.
    pub fn of(session: *Session, arena: Allocator) Allocator.Error!Place {
        const host = &session.engine_versions_host;
        var place: Place = .{
            .io = session.io,
            .root = try arena.dupe(u8, session.project.root),
            .ours = host.ours,
            .released = host.released,
            .keeps_events = session.event_log.sink != null,
        };
        if (comptime !possible) return place;
        var store = engine_versions_ops.storeOf(session, arena);
        if (store.dir) |dir| store.dir = try arena.dupe(u8, dir);
        place.store = store;
        if (session.upgrade_host.folder orelse personFolder(arena)) |folder| place.copies = try arena.dupe(u8, folder);
        place.runner = session.upgrade_host.runner;
        return place;
    }

    /// For a thread of its own: its `Io`, and what stops it there.
    pub fn onThread(self: *Place, io: std.Io, stop: *const std.atomic.Value(bool)) void {
        self.io = io;
        self.stop = stop;
        if (self.store) |*store| {
            store.io = io;
            store.allocator = std.heap.page_allocator;
        }
    }

    fn stopped(self: *const Place) bool {
        const stop = self.stop orelse return false;
        return stop.load(.acquire);
    }
};

/// Who plays a recording, and why it is not the version that made it.
pub const Choice = struct {
    /// The version that made it, when that is another one than this.
    made_by: []const u8 = "",
    /// Its program; null when this one plays the recording.
    engine: ?engine_store.Engine = null,
    /// Why its own version does not play it, with what gets it when that is
    /// missing; "" when nobody needs to be told.
    away: []const u8 = "",
};

/// **Who plays a recording made by `made_by`** ("" when it does not say).
/// Reads the whole program of the version that made it, to check it; starts
/// nothing. Lives in `arena`.
pub fn choose(place: *const Place, arena: Allocator, made_by: []const u8, this_engine: bool) Allocator.Error!Choice {
    if (playedHere(place, made_by, this_engine)) |choice| return choice;
    if (comptime !possible) unreachable;
    return switch (try engine_versions_ops.needed(arena, &place.store.?, place.root, made_by)) {
        .ready => |engine| .{ .made_by = made_by, .engine = engine },
        .away => |why| .{ .made_by = made_by, .away = why },
    };
}

/// The answer of `choose` when this version plays the recording wherever the
/// other one is; null when that has to be looked for.
pub fn playedHere(place: *const Place, made_by: []const u8, this_engine: bool) ?Choice {
    if (another(made_by, place.ours).len == 0) return .{};
    if (comptime !possible) return .{ .made_by = made_by };
    if (this_engine) return .{ .made_by = made_by };
    if (!place.released) return .{ .made_by = made_by, .away = "a development build plays every recording itself" };
    if (compiler.hasSource(place.io, place.root)) return .{ .made_by = made_by, .away = "the project has native code, which was built for this version" };
    return null;
}

/// `made_by` when that is another zigame than `ours`, this one; "" when it is
/// this one, or nobody.
pub fn another(made_by: []const u8, ours: []const u8) []const u8 {
    return if (!engine_release.validVersion(made_by) or std.mem.eql(u8, made_by, ours)) "" else made_by;
}

/// **The zigame that recorded the file at `absolute`**, when that is another
/// one than `session`'s; else "", also when the file does not say. It reads the
/// file, so not in every frame of a window. Lives in `arena`.
pub fn recorderOf(session: *const Session, arena: Allocator, absolute: []const u8) Allocator.Error![]const u8 {
    const buffer = try arena.alloc(u8, first_line_bytes);
    const text = std.Io.Dir.cwd().readFile(session.io, absolute, buffer) catch return "";
    return another(try replay_file.madeBy(arena, text), session.engine_versions_host.ours);
}

/// What `zigame capture <dir> --replay <path>` says of the recording, which
/// this zigame draws whoever made it, with how to see it on the one that did;
/// "" for one of its own. `dir` and `path` are as they were typed. Lives in
/// `arena`.
pub fn drawnHere(session: *Session, arena: Allocator, dir: []const u8, path: []const u8, this_engine: bool) Allocator.Error![]const u8 {
    const absolute = output_file.resolvePath(arena, session.project.root, path) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else "";
    const recorder = try recorderOf(session, arena, absolute);
    if (recorder.len == 0) return "";
    const place: Place = try .of(session, arena);
    const choice = try choose(&place, arena, recorder, this_engine);
    const next = if (choice.engine) |engine|
        try std.fmt.allocPrint(arena, ": `zigame run {s} --replay {s} --watch` plays it on {s}{s}", .{
            try engine_start.typed(arena, dir), try engine_start.typed(arena, path),
            engine.version,                     try engine_versions_ops.inPlaceOf(arena, recorder, engine.version),
        })
    else if (choice.away.len > 0)
        try std.fmt.allocPrint(arena, ": {s}", .{choice.away})
    else
        "";
    return std.fmt.allocPrint(arena, "recorded on zigame {s} and drawn on {s}, where it can come out differently{s}", .{ recorder, place.ours, next });
}

/// What came of asking another version, in the arena that was given.
pub const Played = union(enum) {
    there: There,
    /// It did not play it: why, in words.
    not: []const u8,
};

/// What another version said of a recording, for `answer`.
pub const There = struct {
    result: api.ReplayResult,
    /// What is left of its copy, with the events of its run; null without any.
    events: ?Copy = null,
};

/// A copy of the project for another version to play, outside it.
pub const Copy = struct {
    folder: []const u8,
    /// The project in it, absolute.
    path: []const u8,
    /// Where the other version writes the events of its run (`--trace`), for
    /// `handOn`; null when this host keeps none.
    trace: ?[]const u8,

    pub fn delete(self: Copy, io: std.Io) void {
        files_mod.removeTree(io, self.folder);
    }
};

pub const Copied = union(enum) {
    made: Copy,
    /// Why there is none, in words.
    not: []const u8,
};

/// Copy the project into the cache; the caller deletes it.
pub fn copyOf(place: *const Place, arena: Allocator) Allocator.Error!Copied {
    const base = place.copies orelse return .{ .not = "this machine has no folder for a copy of the project" };
    const no_copy: Copied = .{ .not = "the project could not be copied for the version that recorded it" };
    const linked = files_mod.linkedFolder(arena, place.io, place.root) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else no_copy;
    if (linked) |link| return .{ .not = try std.fmt.allocPrint(arena, "{s} is a link to a folder, which a copy of the project would be without", .{link}) };
    scratch_dir.clearLeft(place.io, base, copy_kind);
    const folder = try std.fs.path.join(arena, &.{ base, try scratch_dir.newName(arena, place.io, copy_kind) });
    const copy: Copy = .{
        .folder = folder,
        .path = try std.fs.path.join(arena, &.{ folder, "copy" }),
        .trace = if (!place.keeps_events) null else try std.fs.path.join(arena, &.{ folder, "events.jsonl" }),
    };
    var trouble: files_mod.Trouble = .{};
    files_mod.copyToPlay(arena, place.io, place.root, copy.path, .{ .stop = place.stop, .trouble = &trouble }) catch |err| {
        copy.delete(place.io);
        if (place.stopped()) return .{ .not = "stopped" };
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .not = try std.fmt.allocPrint(arena, "{s}: {s}", .{ no_copy.not, try trouble.words(arena) }) };
    };
    return .{ .made = copy };
}

/// The events the other version wrote of its run, to where this host's go.
/// What is no line of them, or a longer one than any version writes, stays out.
pub fn handOn(session: *Session, copy: Copy) void {
    const sink = session.event_log.sink orelse return;
    const file = std.Io.Dir.cwd().openFile(session.io, copy.trace orelse return, .{}) catch return;
    defer file.close(session.io);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.reader(session.io, &buffer);
    while (reader.interface.takeDelimiterInclusive('\n') catch null) |line| sink.write(sink.ctx, line);
}

/// **The version that made it plays it**, in a copy of the project that is
/// deleted after. `recording` is the file, absolute. Lives in `arena`; what it
/// answers goes to `answer`, or to `forget`.
pub fn playThere(place: *const Place, arena: Allocator, engine: engine_store.Engine, recording: []const u8, request: api.ReplayRequest) Allocator.Error!Played {
    if (comptime !possible) return .{ .not = "this build starts no other program" };
    const copy = switch (try copyOf(place, arena)) {
        .made => |copy| copy,
        .not => |why| return .{ .not = why },
    };
    var events: ?Copy = null;
    defer if (events == null) copy.delete(place.io);

    var words: std.ArrayList([]const u8) = .empty;
    try words.appendSlice(arena, &.{ engine.path, "run", copy.path, "--headless", "--replay", recording });
    if (request.until) |frame| try words.appendSlice(arena, &.{ "--until", try std.fmt.allocPrint(arena, "{d}", .{frame}) });
    if (request.digests) try words.append(arena, "--digest");
    if (copy.trace) |path| try words.appendSlice(arena, &.{ "--trace", path });
    // A recording that comes out differently ends the command with 1; what it
    // printed is the answer.
    const environ = try play.environFor(arena, false);
    const ran = if (place.runner) |runner|
        try runner.runFn(runner.context, arena, words.items, copy.path, &environ, place.stop)
    else
        try play.runProgram(arena, place.io, words.items, copy.path, &environ, max_seconds, place.stop);
    const said = play.readReplay(arena, ran.stdout) orelse return .{ .not = try std.fmt.allocPrint(arena, "zigame {s} could not play it: {s}", .{
        engine.version, if (ran.problem.len > 0) ran.problem else "its answer did not parse",
    }) };
    const note = try std.fmt.allocPrint(arena, "recorded on zigame {s}, which played it, in a copy of the project", .{engine.version});
    if (copy.trace != null) {
        files_mod.removeTree(place.io, copy.path);
        events = copy;
    }
    return .{ .there = .{
        .result = .{
            .frames = said.frames,
            .diverged_frame = said.left_at,
            .diverged_digest = said.computed,
            .expected_digest = said.recorded,
            .final_digest = said.final_digest,
            .digests = said.digests,
            .project_changed = said.project_changed,
            .skipped_inputs = said.skipped_inputs,
            .recorded_on = engine.version,
            .played_on = engine.version,
            .note = note,
        },
        .events = events,
    } };
}

/// **What `playThere` heard, as `session`'s answer**: the events of the run
/// handed on, and everything in it `allocator`'s. `path` is the recording as
/// it was asked for.
pub fn answer(session: *Session, allocator: Allocator, path: []const u8, there: There) Allocator.Error!api.ReplayResult {
    if (there.events) |copy| {
        handOn(session, copy);
        copy.delete(session.io);
    }
    var result = there.result;
    result.digests = try allocator.dupe(u64, result.digests);
    errdefer allocator.free(result.digests);
    result.recorded_on = try allocator.dupe(u8, result.recorded_on);
    errdefer allocator.free(result.recorded_on);
    result.played_on = try allocator.dupe(u8, result.played_on);
    errdefer allocator.free(result.played_on);
    result.note = try allocator.dupe(u8, result.note);
    log.info("replayed {d} frames of {s} on zigame {s}; final digest {x:0>16}{s}", .{
        result.frames, path, result.played_on, result.final_digest, if (result.reproduced()) "" else " (DIVERGED)",
    });
    return result;
}

/// Nobody asks for `played` any more: what it left on the disk goes.
pub fn forget(io: std.Io, played: Played) void {
    switch (played) {
        .there => |there| if (there.events) |copy| copy.delete(io),
        .not => {},
    }
}

/// What `result`, played here, says of a recording another version made:
/// nothing when `choice` is this version's own. Strings are `allocator`'s.
pub fn tell(allocator: Allocator, choice: Choice, ours: []const u8, had_digests: bool, result: *api.ReplayResult) Allocator.Error!void {
    if (choice.made_by.len == 0) return;
    const same = had_digests and result.reproduced();
    const note = if (same)
        try std.fmt.allocPrint(allocator, "recorded on zigame {s} and played on {s}, where every digest matched", .{ choice.made_by, ours })
    else if (choice.away.len == 0)
        try std.fmt.allocPrint(allocator, "recorded on zigame {s} and played on {s}, where it can come out differently", .{ choice.made_by, ours })
    else
        try std.fmt.allocPrint(allocator, "recorded on zigame {s} and played on {s}, where it can come out differently: {s}", .{ choice.made_by, ours, choice.away });
    errdefer allocator.free(note);
    const recorded_on = try allocator.dupe(u8, choice.made_by);
    errdefer allocator.free(recorded_on);
    result.played_on = try allocator.dupe(u8, ours);
    result.recorded_on = recorded_on;
    result.note = note;
}

/// The person's folder of copies. None in a test build, which never touches
/// the machine's own folders.
fn personFolder(arena: Allocator) ?[]const u8 {
    if (@import("builtin").is_test) return null;
    const runtimes_dir = runtimes.cacheDir(arena) orelse return null;
    const parent = std.fs.path.dirname(runtimes_dir) orelse return null;
    return std.fs.path.join(arena, &.{ parent, dir_name }) catch null;
}

test {
    _ = @import("replay_engine_tests.zig");
}
