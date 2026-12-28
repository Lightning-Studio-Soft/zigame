//! **An upgrade, tried on a copy before it is taken** (docs/PACKAGING.md →
//! "Upgrading a project"; D57 step 2): `zigame upgrade`, the agent's
//! `upgrade_project` and `upgrade_report`, and the editor's card all come here.
//!
//! 1. **A copy** of the project is made outside it, in the person's cache
//!    (`<cache>/zigame/upgrades/<name>-<id>/copy`). The project is not touched
//!    until the person takes the result.
//! 2. **The project's own engine** (`package/engine_store.zig` finds it)
//!    plays the copy and records it (`upgrade_ops_play.zig`). When that
//!    version is not on this machine nothing is fetched: the report says how
//!    to get it, and the new side still runs alone (one-sided).
//! 3. **The files are brought forward** one version at a time
//!    (`project/upgrade_migrate.zig`), and `engine` becomes the new version.
//! 4. **The new engine plays the same things**, and the two records are put
//!    side by side (`project/upgrade.zig`): every difference, the worst first.
//! 5. **Taking it** writes the copy's changes into the project as ONE
//!    checkpoint, `upgrade: <old> → <new>`; Undo of it brings back the files,
//!    the old `engine` with them. It is written whole or not at all
//!    (`upgrade_ops_take.zig`). Leaving it deletes the copy.
//!
//! Between 4 and 5 the agent may fix what the report names, in the copy, and
//! play it again (`again`) without starting over. What the game itself writes
//! while an engine plays it (`written_in_play`) is no part of the upgrade: it
//! is put back as it was after each play. The playing runs on a thread of its
//! own; every door asks `report` how far it is. Nothing here starts an agent's
//! turn.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const upgrade = @import("../project/upgrade.zig");
const migrate = @import("../project/upgrade_migrate.zig");
const files_mod = @import("../project/upgrade_files.zig");
const old_ways = @import("../project/old_ways.zig");
const manifest_mod = @import("../project/manifest.zig");
const engine_store = @import("../package/engine_store.zig");
const runtimes = @import("../package/runtimes.zig");
const engine_versions_ops = @import("engine_versions_ops.zig");
const harness_ops = @import("harness_ops.zig");
const scene_edited = @import("scene_edited.zig");
const save_mod = @import("../save/save.zig");
const answer_budget = @import("../mcp/answer_budget.zig");
const blocking_io = @import("../util/blocking_io.zig");
const child_run = @import("../util/child_run.zig");
const shell_word = @import("../util/shell_word.zig");
const whole_file = @import("../util/whole_file.zig");
const git = @import("../history/git.zig");
const history_mod = @import("../history/history.zig");
const left_out = @import("../history/left_out.zig");
pub const play = @import("upgrade_ops_play.zig");
pub const take_mod = @import("upgrade_ops_take.zig");
const end_mod = @import("upgrade_ops_end.zig");
const git_words = @import("upgrade_ops_git.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Dir = std.Io.Dir;
const log = @import("../util/log.zig").scoped(.ops);

/// Whether this build can try one: the browser's has no threads and no programs.
pub const possible = !builtin.single_threaded and builtin.os.tag != .wasi and builtin.os.tag != .freestanding;

/// The folder of every try, beside `runtimes/` and `engines/` in the cache.
pub const dir_name = "upgrades";

/// The Session's side: the seams a test fills, and the try under way.
pub const Host = struct {
    /// Where the tries are kept; null is the person's cache.
    folder: ?[]const u8 = null,
    /// How each side plays; null is the engine's own program.
    player: ?play.Player = null,
    /// What starts the program a recording needs (`replay_engine.zig`); null
    /// starts it.
    runner: ?play.Runner = null,
    /// This zigame's program; null asks the system.
    own_program: ?[]const u8 = null,
    /// What the copy is brought forward by.
    chain: migrate.Chain = .{},
    job: ?*Job = null,

    pub fn deinit(self: *Host) void {
        if (self.job) |job| job.destroy();
        self.job = null;
    }
};

/// How far a try is.
pub const Phase = enum(u8) {
    copying,
    old_engine,
    bringing_forward,
    new_engine,
    comparing,
    done,
    failed,

    pub fn words(self: Phase) []const u8 {
        return switch (self) {
            .copying => "copying the project",
            .old_engine => "playing it on the project's own engine",
            .bringing_forward => "bringing the files forward",
            .new_engine => "playing it on the new engine",
            .comparing => "comparing the two",
            .done => "done",
            .failed => "failed",
        };
    }
};

/// What the try folder keeps between calls, and between processes.
pub const State = struct {
    /// The project's folder, absolute.
    project: []const u8,
    from: []const u8,
    to: []const u8,
    /// The project's files as they were copied.
    files: []const files_mod.File = &.{},
    /// The copy's, right after the upgrade's steps.
    migrated: []const files_mod.File = &.{},
    steps: []const upgrade.Step = &.{},
    /// Why the old side did not play, when it did not.
    one_sided_reason: []const u8 = "",
    /// Why the last run stopped, when it could not finish.
    failure: []const u8 = "",
    /// What a take writes into the project, from before the first file until
    /// the checkpoint is made: a zigame ended meanwhile left some of it there
    /// (`upgrade_ops_end.zig`).
    taking: []const upgrade.Change = &.{},
    /// Those files as that take writes them.
    wrote: []const files_mod.File = &.{},
    /// The commit the project was on when it began.
    taken_on: []const u8 = "",
};

/// What every door shows.
pub const Answer = struct {
    /// `started`, `running`, `reported`, `failed`, `taken`, `left`, `none` or
    /// `refused`.
    state: []const u8,
    /// One sentence for a person, or the agent.
    note: []const u8,
    from: []const u8 = "",
    to: []const u8 = "",
    /// The copy, absolute: fix what the report names here, then `again`.
    copy: []const u8 = "",
    /// How far a try that runs is.
    phase: []const u8 = "",
    /// The comparison, once there is one. Its differences are the worst
    /// `shown_differences` unless `detail` was asked.
    report: ?upgrade.Report = null,
    /// How many differences there are in all (the report may show fewer).
    differences: usize = 0,
    /// The checkpoint `take` made.
    checkpoint: []const u8 = "",
    /// What was put back into the project before anything else, for a person: a
    /// zigame was ended while it took the upgrade.
    put_back: ?[]const u8 = null,
};

/// The differences an answer shows at most unless every one is asked for.
pub const shown_differences = 12;
/// And the changes the project was kept from (`get_behaviour` lists them all).
const shown_kept = 3;
/// Where a difference's words and name are cut in that answer: a project's
/// own test can fail with a message of any length.
const what_chars = 300;
const name_chars = 160;

/// The try folder's files.
pub const state_file = "state.json";
pub const report_file = "report.json";
const record_file = "record.json";
/// Where the copy's `written_in_play` are kept while an engine plays it.
pub const aside_dir = "aside";
/// Where the copy's `players_own` are kept until the try ends.
const own_dir = "own";

/// What an engine writes of the project while it plays it: the game's saves
/// with the player's progress, the snapshots a play test takes, and
/// `project.json`, where the scene that is pictured is the start scene.
const written_in_play = players_own ++ .{manifest_mod.file_name};
/// The player's of it. Somebody may play the copy too, to see the game on the
/// new version, and what that game saves is not the project's either.
const players_own = [_][]const u8{ save_mod.dir_name, harness_ops.snapshot_dir };

// ─── The doors ───────────────────────────────────────────────────────────

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// `upgrade_project` / `upgrade_report` (the vtable entry): JSON, caller frees.
pub fn opUpgradeProject(ctx: *anyopaque, allocator: Allocator, request: api.UpgradeRequest) api.Error![]u8 {
    const session = from(ctx);
    var arena_state: std.heap.ArenaAllocator = .init(session.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const answer = try act(session, arena, request);
    return answerJson(allocator, answer);
}

/// The answer as JSON. Caller frees.
pub fn answerJson(allocator: Allocator, answer: Answer) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(allocator, answer, json_options);
}

const json_options: std.json.Stringify.Options = .{ .whitespace = .indent_2, .emit_null_optional_fields = false };

/// **One call**: what `request` asks of this Session's project. Lives in `arena`.
pub fn act(session: *Session, arena: Allocator, request: api.UpgradeRequest) api.Error!Answer {
    const host = &session.upgrade_host;
    const folder = tryFolder(session, arena) orelse return refused("this machine has no folder for an upgrade's copy");
    // What runs has the turn until it ends, and `leave` ends it.
    const was_running = running(host);
    if (was_running and request.action != .leave) return underWay(arena, host.job.?, folder, request.action);
    if (request.action != .report) host.deinit();
    var turn: take_mod.Turn = .{};
    defer turn.end(session.io);
    var left: take_mod.Files.Left = .{};
    // A report only looks, unless the try is not through.
    if (request.action != .report or unfinished(arena, session.io, folder)) {
        turn = try take_mod.Turn.begin(session.io, arena, folder, if (request.action == .report) .none else .some) orelse
            return elsewhere(arena, session.io, folder, request.action);
        switch (try settle(session, arena, folder, request.action)) {
            .settled => |done| left = done,
            .answer => |answer| return answer,
        }
    }
    var answer = switch (request.action) {
        .start => try start(session, host, arena, folder, request.to, &turn),
        .again => try again(session, host, arena, folder, &turn),
        .report => try report(host, arena, folder, request.detail),
        .take => try take(session, arena, folder),
        .leave => try leave(session.io, arena, folder, was_running, left.changed),
    };
    answer.put_back = try end_mod.putBackWords(arena, left);
    return answer;
}

/// Whether the try in `folder` has no report yet, or a take of it is not through.
fn unfinished(arena: Allocator, io: std.Io, folder: []const u8) bool {
    const state = readState(arena, io, folder) orelse return false;
    if (state.taking.len > 0 or state.failure.len > 0) return true;
    return !files_mod.isThere(io, std.fs.path.join(arena, &.{ folder, report_file }) catch return false);
}

/// This zigame's own try, while it runs.
fn underWay(arena: Allocator, job: *const Job, folder: []const u8, action: api.UpgradeAction) Allocator.Error!Answer {
    const phase: Phase = @fromBackingInt(@intCast(job.phase.load(.acquire)));
    return .{
        .state = "running",
        .note = switch (action) {
            .start => "an upgrade is already being tried: upgrade_report says how far it is",
            .again => "the try is still running: upgrade_report says how far it is",
            .take => "the try is still running: take it once it reported",
            .report, .leave => "the try is still running",
        },
        .phase = phase.words(),
        .from = try arena.dupe(u8, job.options.from),
        .to = try arena.dupe(u8, job.options.to),
        .copy = try copyPath(arena, folder),
    };
}

/// Another zigame has the turn: a second window, or a command line beside one.
fn elsewhere(arena: Allocator, io: std.Io, folder: []const u8, action: api.UpgradeAction) Allocator.Error!Answer {
    const state = readState(arena, io, folder) orelse return refused("another zigame is at this project's upgrade right now: ask again once it is done");
    if (state.taking.len > 0) return refused("another zigame is writing this upgrade into the project right now: ask again once it is done");
    if (action != .report) return refused("another zigame is playing this project's try right now: ask again once it is done, or stop it there");
    return .{
        .state = "running",
        .note = "another zigame is playing it: ask again once it is done",
        .phase = played_elsewhere,
        .from = state.from,
        .to = state.to,
        .copy = try copyPath(arena, folder),
    };
}

/// The phase of a try that runs in another zigame, which does not say how far
/// it is.
pub const played_elsewhere = "another zigame is playing it";

fn refused(note: []const u8) Answer {
    return .{ .state = "refused", .note = note };
}

/// The folder of this project's try: `<folder>/<name>-<16 hex of its path>`.
pub fn tryFolder(session: *Session, arena: Allocator) ?[]const u8 {
    const root = session.project.root;
    const base = session.upgrade_host.folder orelse personFolder(arena) orelse return null;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(root, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..8].*, .lower);
    const name = std.fs.path.basename(root);
    var slug: std.ArrayList(u8) = .empty;
    for (name[0..@min(name.len, 40)]) |byte| slug.append(arena, if (std.ascii.isAlphanumeric(byte)) std.ascii.toLower(byte) else '-') catch return null;
    const leaf = std.fmt.allocPrint(arena, "{s}-{s}", .{ slug.items, hex }) catch return null;
    return std.fs.path.join(arena, &.{ base, leaf }) catch null;
}

/// The person's folder of tries: `upgrades` beside the runtime cache. None
/// in a test build, which never touches the machine's own folders.
fn personFolder(arena: Allocator) ?[]const u8 {
    if (builtin.is_test) return null;
    const runtimes_dir = runtimes.cacheDir(arena) orelse return null;
    const parent = std.fs.path.dirname(runtimes_dir) orelse return null;
    return std.fs.path.join(arena, &.{ parent, dir_name }) catch null;
}

// ─── Start ───────────────────────────────────────────────────────────────

/// `turn` goes to the try once it runs.
fn start(session: *Session, host: *Host, arena: Allocator, folder: []const u8, wanted: ?[]const u8, turn: *take_mod.Turn) api.Error!Answer {
    if (comptime !possible) return refused("this build cannot try an upgrade");
    // One that stopped before its files were forward has nothing to lose.
    if (readState(arena, session.io, folder)) |state| if (state.migrated.len > 0) return .{
        .state = "refused",
        .note = "an upgrade of this project was tried already: take it, leave it, or play it again",
        .copy = try copyPath(arena, folder),
    };
    if (!session.trusted) return refused("the project is not trusted, and an upgrade plays its own code: trust it first");
    if (try twiceIn(session, arena)) |twice| return refused(try std.fmt.allocPrint(arena, "project.json says {s}, and an upgrade, which writes it anew, could keep only one of the two: give one another name, then start again", .{twice}));
    if (try files_mod.isLink(arena, session.io, session.project.root, manifest_mod.file_name)) return refused("project.json is a link here, and an upgrade writes it anew: put the file itself in its place, then start again");
    if (try files_mod.linkedFolder(arena, session.io, session.project.root)) |link| return refused(try std.fmt.allocPrint(
        arena,
        "{s} is a link to a folder, and an upgrade is tried on a copy of the project, which would be without it: put the folder itself in its place, then start again. The link can go back once the upgrade is taken",
        .{link},
    ));
    const old = session.project.manifest().engine;
    const ours = session.engine_versions_host.ours;
    const to = wanted orelse ours;
    if (std.SemanticVersion.parse(to)) |_| {} else |_| return refused("that is not a version: give one such as 1.1.0");
    if (try nothingFor(session, arena, to)) |why| return refused(why);
    if (engine_store.versionOrder(to, ours) == .gt) return refused(try std.fmt.allocPrint(arena, "zigame {s} is newer than this one ({s}): upgrade with that zigame", .{ to, ours }));

    const store = engine_versions_ops.storeOf(session, arena);
    var new_program: []const u8 = undefined;
    if (std.mem.eql(u8, to, ours)) {
        new_program = host.own_program orelse ownProgram(arena, session.io) orelse return refused("this zigame could not find its own program");
    } else switch (try store.locate(arena, session.project.root, to)) {
        .ready => |engine| new_program = engine.path,
        else => return refused(try std.fmt.allocPrint(arena, "zigame {s} is not on this computer: `zigame engine fetch {f}` gets it", .{ to, shell_word.of(to) })),
    }
    var known: std.ArrayList([]const u8) = .empty;
    for (try store.releases(arena)) |release| try known.append(arena, release.version);
    try known.append(arena, ours);
    const road = try migrate.road(arena, known.items, old, to);

    host.job = Job.start(session.allocator, .{
        .kind = .start,
        .store = store,
        .project = session.project.root,
        .folder = folder,
        .from = old,
        .to = to,
        .road = road,
        .new_program = new_program,
        .trusted = session.trusted,
        .player = host.player,
        .chain = host.chain,
        .turn = turn.*,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotStarted => return refused("the try could not be started"),
    };
    turn.* = .{};
    return .{
        .state = "started",
        .note = "copying the project and playing it on both engines; upgrade_report says how far it is and what it found",
        .from = old,
        .to = to,
        .copy = try copyPath(arena, folder),
        .phase = Phase.copying.words(),
    };
}

/// Why an upgrade of the project to the version `to` has nothing to do; null when
/// it has. `start` refuses with it, and the editor's card says it where its
/// button would be.
pub fn nothingFor(session: *Session, arena: Allocator, to: []const u8) error{OutOfMemory}!?[]const u8 {
    const old = session.project.manifest().engine;
    if (old.len == 0) return "project.json names no engine version to upgrade from";
    return switch (engine_store.versionOrder(to, old)) {
        // `zigame check` says this writes the new names, on any version.
        .eq => if (try old_ways.anyToWrite(session.allocator, session.project.root, session.upgrade_host.chain.registry orelse &session.registry))
            null
        else
            try std.fmt.allocPrint(arena, "the project is already on zigame {s}, and nothing in it is written the way an older one wrote it", .{old}),
        .lt => try std.fmt.allocPrint(arena, "zigame {s} is older than the project's {s}: an upgrade never goes back (Undo of an upgrade does)", .{ to, old }),
        .gt => null,
    };
}

/// The key `project.json` has twice, in words (`manifest.repeatedKey`).
fn twiceIn(session: *Session, arena: Allocator) error{OutOfMemory}!?[]const u8 {
    const path = try std.fs.path.join(arena, &.{ session.project.root, manifest_mod.file_name });
    const bytes = Dir.cwd().readFileAlloc(session.io, path, arena, .limited(manifest_mod.max_bytes)) catch return null;
    return manifest_mod.repeatedKey(arena, bytes);
}

/// This program, absolute; null when the system does not say.
fn ownProgram(arena: Allocator, io: std.Io) ?[]const u8 {
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const length = std.process.executablePath(io, &buffer) catch return null;
    return arena.dupe(u8, buffer[0..length]) catch null;
}

// ─── Again ───────────────────────────────────────────────────────────────

fn again(session: *Session, host: *Host, arena: Allocator, folder: []const u8, turn: *take_mod.Turn) api.Error!Answer {
    if (comptime !possible) return refused("this build cannot try an upgrade");
    const state = readState(arena, session.io, folder) orelse return .{ .state = "none", .note = "no upgrade of this project is being tried: start one first" };
    // It stopped before its files were forward: there is no copy to play yet.
    if (state.migrated.len == 0) return start(session, host, arena, folder, state.to, turn);
    if (!session.trusted) return refused("the project is not trusted, and an upgrade plays its own code: trust it first");
    const ours = session.engine_versions_host.ours;
    const store = engine_versions_ops.storeOf(session, arena);
    const new_program = if (std.mem.eql(u8, state.to, ours))
        host.own_program orelse ownProgram(arena, session.io) orelse return refused("this zigame could not find its own program")
    else switch (try store.locate(arena, session.project.root, state.to)) {
        .ready => |engine| engine.path,
        else => return refused(try std.fmt.allocPrint(arena, "zigame {s} is not on this computer any more", .{state.to})),
    };
    host.job = Job.start(session.allocator, .{
        .kind = .again,
        .store = store,
        .project = session.project.root,
        .folder = folder,
        .from = state.from,
        .to = state.to,
        .road = &.{},
        .new_program = new_program,
        .trusted = session.trusted,
        .player = host.player,
        .chain = host.chain,
        .turn = turn.*,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotStarted => return refused("the try could not be started"),
    };
    turn.* = .{};
    return .{
        .state = "started",
        .note = "playing the copy again; upgrade_report says what it found",
        .from = state.from,
        .to = state.to,
        .copy = try copyPath(arena, folder),
        .phase = Phase.new_engine.words(),
    };
}

// ─── Report ──────────────────────────────────────────────────────────────

fn report(host: *Host, arena: Allocator, folder: []const u8, detail: bool) api.Error!Answer {
    const io = blocking_io.io();
    if (host.job) |job| if (job.untold.len > 0) return .{
        .state = "failed",
        .note = try arena.dupe(u8, job.untold),
        .from = try arena.dupe(u8, job.options.from),
        .to = try arena.dupe(u8, job.options.to),
    };
    reap(host);
    const state = readState(arena, io, folder) orelse return .{ .state = "none", .note = "no upgrade of this project is being tried" };
    const copy = try copyPath(arena, folder);
    const found = readReport(arena, io, folder, state) orelse return .{
        .state = "failed",
        .note = if (state.failure.len > 0) state.failure else if (state.migrated.len == 0) closed_early else closed_late,
        .from = state.from,
        .to = state.to,
        // Before its files are forward there is nothing in it to fix or to play.
        .copy = if (state.migrated.len == 0) "" else copy,
    };
    if (detail) return reported(arena, state, found, found, copy);
    // `lean` measures each row alone; the copy's path, the pictures' paths and
    // the nesting grow with the machine's folders, so the whole answer is
    // measured as it goes out and the last row dropped while it is over: first a
    // difference, then, in a very deep folder, a change the project was kept from.
    var shown = try lean(arena, found);
    while (true) {
        const answer = try reported(arena, state, found, shown, copy);
        if ((try answerJson(arena, answer)).len <= answer_budget.ceiling) return answer;
        if (shown.differences.len > 1) {
            shown.differences = shown.differences[0 .. shown.differences.len - 1];
        } else if (shown.kept.len > 0) {
            shown.kept = shown.kept[0 .. shown.kept.len - 1];
        } else return answer;
    }
}

/// The answer for a finished try: `shown` is the report as given, `found` the
/// whole one.
fn reported(arena: Allocator, state: State, found: upgrade.Report, shown: upgrade.Report, copy: []const u8) Allocator.Error!Answer {
    const real = found.real();
    const missed = found.compared.missed;
    const rest = found.differences.len - shown.differences.len;
    return .{
        .state = "reported",
        .note = try std.fmt.allocPrint(arena, "{d} difference{s}{s}{s}, the worst first; take it, leave it, or fix the copy and play it again{s}", .{
            real,
            if (real == 1) "" else "s",
            if (found.one_sided) " on the new side alone (one-sided)" else "",
            if (missed > 0) try std.fmt.allocPrint(arena, " in what was compared ({d} thing{s} could not be: the rows with severity missed say why)", .{ missed, if (missed == 1) "" else "s" }) else "",
            if (rest > 0) try std.fmt.allocPrint(arena, ". {d} more, and each file brought forward, with detail: true", .{rest}) else "",
        }),
        .from = state.from,
        .to = state.to,
        .copy = copy,
        .report = shown,
        .differences = found.differences.len,
    };
}

/// **The report as the agent reads it by default** (`answer_budget`): the
/// worst differences while they fit `rows_chars`, `shown_differences` at most,
/// each one's words and name cut, and no lists of files. Each file brought
/// forward or fixed in the copy is a note among the differences already, so
/// `detail` gives them all.
fn lean(arena: Allocator, found: upgrade.Report) Allocator.Error!upgrade.Report {
    var shown: std.ArrayList(upgrade.Difference) = .empty;
    var used: usize = 0;
    const kept = try arena.dupe(upgrade.Kept, found.kept[0..@min(found.kept.len, shown_kept)]);
    for (kept) |*change| {
        change.now = answer_budget.cut(change.now, what_chars);
        change.before = answer_budget.cut(change.before, what_chars);
        used += (try std.json.Stringify.valueAlloc(arena, change.*, json_options)).len;
    }
    for (found.differences) |difference| {
        if (shown.items.len == shown_differences) break;
        var row = difference;
        row.what = answer_budget.cut(row.what, what_chars);
        row.name = answer_budget.cut(row.name, name_chars);
        const size = (try std.json.Stringify.valueAlloc(arena, row, json_options)).len;
        if (shown.items.len > 0 and used + size > answer_budget.rows_chars) break;
        used += size;
        try shown.append(arena, row);
    }
    const steps = try arena.alloc(upgrade.Step, found.steps.len);
    for (found.steps, steps) |step, *bare| bare.* = .{ .from = step.from, .to = step.to, .did = step.did };
    var compact = found;
    compact.differences = shown.items;
    compact.steps = steps;
    compact.fixed = &.{};
    compact.kept = kept;
    return compact;
}

/// The report the try wrote, read back into `arena`. What lies there beside a
/// run that stopped is an earlier one's, which another program kept from being
/// deleted.
fn readReport(arena: Allocator, io: std.Io, folder: []const u8, state: State) ?upgrade.Report {
    if (state.failure.len > 0) return null;
    const path = std.fs.path.join(arena, &.{ folder, report_file }) catch return null;
    const bytes = Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 20)) catch return null;
    return upgrade.parseReport(arena, bytes);
}

/// The try's state, read back into `arena`; null when there is no try.
pub fn readState(arena: Allocator, io: std.Io, folder: []const u8) ?State {
    const path = std.fs.path.join(arena, &.{ folder, state_file }) catch return null;
    const bytes = Dir.cwd().readFileAlloc(io, path, arena, .limited(256 << 20)) catch return null;
    return std.json.parseFromSliceLeaky(State, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
}

fn writeJson(arena: Allocator, io: std.Io, folder: []const u8, name: []const u8, value: anytype) !void {
    const path = try std.fs.path.join(arena, &.{ folder, name });
    const bytes = try std.json.Stringify.valueAlloc(arena, value, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    try whole_file.replace(io, path, bytes, .{});
}

pub fn copyPath(arena: Allocator, folder: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(arena, &.{ folder, "copy" });
}

// ─── Take and leave ──────────────────────────────────────────────────────

/// `changed`: files a take that was cut short wrote and somebody changed since.
fn leave(io: std.Io, arena: Allocator, folder: []const u8, was_running: bool, changed: []const []const u8) Allocator.Error!Answer {
    const there = readState(arena, io, folder) != null or was_running;
    if (!forgetTry(io, arena, folder)) return refused(try std.fmt.allocPrint(arena, "the try could not be left: {s} in {s} could not be deleted, as another program has it open. Ask again once it is closed", .{ state_file, folder }));
    if (!there) return .{ .state = "none", .note = "no upgrade of this project was being tried" };
    const copy = if (files_mod.isThere(io, folder))
        try std.fmt.allocPrint(arena, "the try is over; {s} could not be deleted yet, as another program has a file of it open, and the next upgrade deletes it", .{folder})
    else
        "the copy is deleted";
    if (changed.len == 0) return .{ .state = "left", .note = try std.fmt.allocPrint(arena, "{s}; the project is as it was", .{copy}) };
    return .{ .state = "left", .note = try std.fmt.allocPrint(
        arena,
        "{s}; the project is as it was but for {s}, changed since the upgrade wrote it: the last checkpoint has what it was",
        .{ copy, try someOf(arena, changed) },
    ) };
}

/// **A take that did not get through, seen to before anything else**
/// (`upgrade_ops_end.zig`): a zigame that was ended while it wrote left some of
/// the files, or it was ended right after its checkpoint. `answer` is the whole
/// answer to `action` then.
fn settle(session: *Session, arena: Allocator, folder: []const u8, action: api.UpgradeAction) api.Error!union(enum) { settled: take_mod.Files.Left, answer: Answer } {
    // Read in this zigame's turn: the one before may have got through.
    const state = readState(arena, session.io, folder) orelse return .{ .settled = .{} };
    if (state.taking.len == 0) return .{ .settled = .{} };
    const files = try takeFiles(session, arena, folder, state, state.taking);
    var runner: git.Runner = .{ .io = session.io, .root = session.project.root };
    switch (try end_mod.end(&files, state, &runner, if (action == .report) .none else .some)) {
        .back => |left| {
            if (left.back.len > 0) log.warn("upgrade: zigame was closed while it took one; put back as before it: {s}", .{try someOf(arena, left.back)});
            return .{ .settled = left };
        },
        .not_yet => |why| return .{ .answer = refused(try std.fmt.allocPrint(arena, "taking the upgrade was cut short, and {s}", .{why})) },
        .in_checkpoint => |commit| {
            log.info("upgrade: the one taken last is in the checkpoint {s}", .{commit[0..@min(commit.len, 7)]});
            if (!forgetTry(session.io, arena, folder)) log.warn("upgrade: {s} could not be deleted yet", .{folder});
            // Undone since, or left for the next one: there is no try any more.
            if (action == .start or !std.mem.eql(u8, session.project.manifest().engine, state.to)) return .{ .settled = .{} };
            return .{ .answer = try takenAnswer(arena, state, commit, "") };
        },
    }
}

/// The files of a take of the try in `folder`.
pub fn takeFiles(session: *Session, arena: Allocator, folder: []const u8, state: State, changes: []const upgrade.Change) Allocator.Error!take_mod.Files {
    return .{ .session = session, .arena = arena, .folder = folder, .copy = try copyPath(arena, folder), .changes = changes, .before = state.files, .wrote = state.wrote };
}

/// Keep what the project has of `files`, and note that they are being written
/// and on which commit. Answers the note.
pub fn beginTaking(files: *take_mod.Files, state: State, watch: files_mod.Watch) files_mod.Error!State {
    const arena = files.arena;
    const io = files.session.io;
    try files.keep(watch);
    var wrote: std.ArrayList(files_mod.File) = .empty;
    for (files.changes) |change| {
        const digest = try files_mod.digestAt(arena, io, files.copy, change.path, watch) orelse continue;
        try wrote.append(arena, .{ .path = change.path, .sha256 = digest });
    }
    files.wrote = wrote.items;
    var runner: git.Runner = .{ .io = io, .root = files.session.project.root };
    var taking = state;
    taking.taking = files.changes;
    taking.wrote = files.wrote;
    taking.taken_on = switch (try git_words.headOf(arena, &runner)) {
        .commit => |commit| commit,
        .refused => return watch.failed(".git", .read, error.GitFailed),
    };
    writeJson(arena, io, files.folder, state_file, taking) catch |err| return watch.failed(try std.fs.path.join(arena, &.{ files.folder, state_file }), .written, err);
    return taking;
}

/// The note that `files` are being written, gone. False when it could not be
/// written: the next look asks again.
pub fn clearNote(files: *const take_mod.Files, state: State) bool {
    var settled = state;
    settled.taking = &.{};
    settled.wrote = &.{};
    settled.taken_on = "";
    writeJson(files.arena, files.session.io, files.folder, state_file, settled) catch |err| {
        log.warn("upgrade: the note in {s} could not be written: {s}", .{ files.folder, @errorName(err) });
        return false;
    };
    return true;
}

/// The try and its copy, gone: its note first, so that what a system does not
/// delete yet is no try. False when the note stays.
fn forgetTry(io: std.Io, arena: Allocator, folder: []const u8) bool {
    const note = std.fs.path.join(arena, &.{ folder, state_file }) catch return false;
    files_mod.deleteOne(io, note) catch |err| {
        // No folder is no note.
        if (files_mod.isThere(io, note)) {
            log.warn("upgrade: could not delete {s}: {s}", .{ note, @errorName(err) });
            return false;
        }
    };
    files_mod.removeTree(io, folder);
    return true;
}

/// `paths` for a sentence, five of them at most.
pub fn someOf(arena: Allocator, paths: []const []const u8) Allocator.Error![]const u8 {
    const named = @min(paths.len, 5);
    const names = try std.mem.join(arena, ", ", paths[0..named]);
    return if (paths.len > named) std.fmt.allocPrint(arena, "{s} and {d} more", .{ names, paths.len - named }) else names;
}

pub fn pathsOf(arena: Allocator, changes: []const upgrade.Change) Allocator.Error![]const []const u8 {
    const paths = try arena.alloc([]const u8, changes.len);
    for (changes, paths) |change, *path| path.* = change.path;
    return paths;
}

/// The first line of the upgrade's checkpoint.
pub fn subjectOf(arena: Allocator, state: State) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, state.from, state.to)) return std.fmt.allocPrint(arena, "{s}written as zigame {s} writes it", .{ history_mod.prefix.upgrade, state.to });
    return std.fmt.allocPrint(arena, "{s}{s} → {s}", .{ history_mod.prefix.upgrade, state.from, state.to });
}

/// `left` is what stays as it is of what the copy changed, in words.
fn takenAnswer(arena: Allocator, state: State, commit: []const u8, left: []const u8) Allocator.Error!Answer {
    return .{
        .state = "taken",
        .note = if (std.mem.eql(u8, state.from, state.to))
            try std.fmt.allocPrint(arena, "every old name is written anew, as one checkpoint; Undo brings the old ones back{s}", .{left})
        else
            try std.fmt.allocPrint(arena, "the project runs on zigame {s} now, as one checkpoint; Undo brings back {s}{s}", .{ state.to, state.from, left }),
        .from = state.from,
        .to = state.to,
        .checkpoint = commit,
    };
}

/// A take that stopped before the first file of the project was touched.
fn nothingWritten(arena: Allocator, err: files_mod.Error, trouble: files_mod.Trouble) Allocator.Error!Answer {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return refused(try std.fmt.allocPrint(arena, "{s}. Nothing was written: take it again once that is seen to", .{try trouble.words(arena)}));
}

/// **Take it**: the copy's changes, written into the project as one
/// checkpoint. Refused when a file the upgrade changes was changed in the
/// project since the copy was made. Whatever fails, the project is as it was.
fn take(session: *Session, arena: Allocator, folder: []const u8) api.Error!Answer {
    const io = session.io;
    const state = readState(arena, io, folder) orelse return .{ .state = "none", .note = "no upgrade of this project is being tried: start one first" };
    const found = readReport(arena, io, folder, state) orelse return refused("the try has not compared the two yet: play it again, or leave it");
    const root = session.project.root;
    if (!std.mem.eql(u8, root, state.project)) return refused("that try was made from another folder");
    if (session.play_state != .stopped) return refused("the game is playing, and taking it rewrites files under it: stop it first");
    const copy = try copyPath(arena, folder);
    var trouble: files_mod.Trouble = .{};
    const watch: files_mod.Watch = .{ .trouble = &trouble };
    putPlayersOwn(arena, io, folder, watch) catch |err| return nothingWritten(arena, err, trouble);
    const copied = files_mod.filesWith(arena, io, copy, watch) catch |err| return nothingWritten(arena, err, trouble);
    const every = try files_mod.changes(arena, state.files, copied);
    if (every.len == 0) return refused("the copy changes nothing in the project");
    const own, const linked = try withoutLinks(arena, io, root, every);
    if (own.len == 0) return refused(try std.fmt.allocPrint(arena, "all that the copy changes are links here, which an upgrade leaves as they are: {s}", .{try someOf(arena, linked)}));

    var runner: git.Runner = .{ .io = io, .root = root };
    switch (try git_words.headOf(arena, &runner)) {
        .refused => return refused(git_words.git_away ++ ", so no checkpoint could be made. Nothing was written"),
        .commit => |commit| if (commit.len == 0) return refused(try std.fmt.allocPrint(
            arena,
            "the project has no history yet, so an upgrade could not be undone: begin one with `zigame start-history {f}`, then take it",
            .{shell_word.of(root)},
        )),
    }
    // The upgrade's checkpoint takes no new `.env` either.
    left_out.ensure(arena, io, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitFailed, error.IoFailed => log.warn(left_out.not_told, .{@errorName(err)}),
    };
    const can, const ignored = git_words.checkpointable(arena, &runner, own) catch |err| return if (err == error.GitFailed) refused("git could not say which of the files it ignores (the log says why). Nothing was written") else err;
    // One that somebody made or changed in the copy would be gone with the copy.
    for (ignored) |path| if (left_out.envIn(path)) |env| if (files_mod.digestIn(copied, path) != null) return refused(try std.fmt.allocPrint(
        arena,
        "the copy has a .env of its own, which no checkpoint takes and which would be gone with the copy: move {s} out of {s} first, then take it. Nothing was written",
        .{ env, copy },
    ));
    if (can.len == 0 or contains(ignored, manifest_mod.file_name)) return refused(try std.fmt.allocPrint(
        arena,
        "git ignores {s} here, so no checkpoint has what the upgrade writes and Undo could not bring it back: take it out of .gitignore and make a checkpoint first",
        .{if (can.len == 0) ignored[0] else manifest_mod.file_name},
    ));

    // A file the upgrade writes that was changed in the project meanwhile
    // would be lost: say which, and write nothing. One that both have alike
    // needs no writing: zigame's own guides, written anew in the two.
    var due: std.ArrayList(upgrade.Change) = .empty;
    var moved: std.ArrayList([]const u8) = .empty;
    for (can) |change| {
        const now = files_mod.digestAt(arena, io, root, change.path, watch) catch |err| return nothingWritten(arena, err, trouble);
        if (take_mod.same(now, files_mod.digestIn(state.files, change.path))) {
            try due.append(arena, change);
        } else if (!take_mod.same(now, files_mod.digestIn(copied, change.path))) try moved.append(arena, change.path);
    }
    const changes = due.items;
    const paths = try pathsOf(arena, changes);
    // And one that is open here with an edit no file has yet.
    const edited = try scene_edited.among(session, arena, paths);
    if (moved.items.len + edited.len > 0) return .{
        .state = "refused",
        .note = if (moved.items.len > 0)
            try std.fmt.allocPrint(arena, "changed in the project since the copy was made: {s}. Leave this try and start again", .{try std.mem.join(arena, ", ", moved.items)})
        else
            try std.fmt.allocPrint(arena, "open here with changes that are not saved yet: {s}. Save it, leave this try and start again", .{try std.mem.join(arena, ", ", edited)}),
        .from = state.from,
        .to = state.to,
        .copy = copy,
    };
    if (changes.len == 0) return refused("the project has all that the copy changes already: leave this try");

    const saved_first = try std.fmt.allocPrint(arena, "{s}saved before upgrading {s} → {s}", .{ history_mod.prefix.direct_edit, state.from, state.to });
    if (try git_words.saveFirst(arena, &runner, folder, paths, saved_first)) |why| return refused(try std.fmt.allocPrint(
        arena,
        "what the project has not saved yet could not be made a checkpoint first: {s}. Nothing was written: take it again once that is seen to",
        .{why},
    ));
    const commit = git_words.Commit.of(arena, io, folder, changes, &trouble) catch |err| return nothingWritten(arena, err, trouble);
    var files = try takeFiles(session, arena, folder, state, changes);
    const noted = beginTaking(&files, state, watch) catch |err| return nothingWritten(arena, err, trouble);

    const scene = session.scene_path;
    const scene_changed = if (scene) |open| contains(paths, open) else false;
    if (scene_changed) if (session.watcher) |watcher| watcher.expectWrite(scene.?) catch {};
    // Written or put back, the scene's file is as zigame left it.
    defer if (scene_changed) if (session.watcher) |watcher| watcher.confirmWrite(scene.?) catch {};

    const missed = found.compared.missed;
    const body = try std.fmt.allocPrint(arena, "Tried on a copy first: {d} difference{s}{s}{s}.", .{
        found.real(),
        if (found.real() == 1) "" else "s",
        if (found.one_sided) ", the new side alone" else "",
        if (missed > 0) try std.fmt.allocPrint(arena, ", {d} thing{s} not compared", .{ missed, if (missed == 1) "" else "s" }) else "",
    });
    const stopped = if (try files.write()) |why|
        why
    else if (try commit.make(arena, &runner, try subjectOf(arena, state), body)) |why|
        try std.fmt.allocPrint(arena, "git made no checkpoint of it: {s}", .{why})
    else
        null;
    const checkpoint = if (stopped) |why| switch (try end_mod.end(&files, noted, &runner, .some)) {
        // It said no after it had made it.
        .in_checkpoint => |made| made,
        .not_yet => |more| return refused(try std.fmt.allocPrint(arena, "{s}. And {s}", .{ why, more })),
        .back => |left| return refused(try std.fmt.allocPrint(arena, "{s}. The project is as it was{s}, and the try is still here: take it again once that is seen to", .{ why, try butFor(arena, left) })),
    } else switch (try git_words.headOf(arena, &runner)) {
        .commit => |made| made,
        .refused => "",
    };
    // What is left of it says the upgrade is in a checkpoint, whoever asks.
    if (!forgetTry(io, arena, folder)) log.warn("upgrade: it is taken, and {s} could not be deleted yet", .{folder});
    if (scene_changed) session.reloadScene() catch {};
    session.noteHistoryChanged();
    log.info("upgrade: took {s} → {s} as {s} ({d} files)", .{ state.from, state.to, checkpoint[0..@min(checkpoint.len, 7)], paths.len });
    return takenAnswer(arena, state, checkpoint, try leftAsTheyWere(arena, ignored, linked));
}

/// What of the project is not as it was, after `the project is as it was`.
fn butFor(arena: Allocator, left: take_mod.Files.Left) Allocator.Error![]const u8 {
    const others = try std.mem.concat(arena, []const u8, &.{ left.changed, left.saved });
    return if (others.len == 0) "" else std.fmt.allocPrint(arena, " but for {s}, changed meanwhile", .{try someOf(arena, others)});
}

/// The copy's `players_own` as the upgrade's steps left them, whatever a game
/// that somebody played in the copy wrote since.
fn putPlayersOwn(arena: Allocator, io: std.Io, folder: []const u8, watch: files_mod.Watch) files_mod.Error!void {
    try files_mod.restore(arena, io, try copyPath(arena, folder), &players_own, try std.fs.path.join(arena, &.{ folder, own_dir }), watch);
}

/// `changes` without the files that are links in the project, and those: what
/// they lead to may be others' too, so they stay links.
fn withoutLinks(arena: Allocator, io: std.Io, root: []const u8, changes: []const upgrade.Change) Allocator.Error!struct { []const upgrade.Change, []const []const u8 } {
    var own: std.ArrayList(upgrade.Change) = .empty;
    var linked: std.ArrayList([]const u8) = .empty;
    for (changes) |change| {
        if (try files_mod.isLink(arena, io, root, change.path)) try linked.append(arena, change.path) else try own.append(arena, change);
    }
    return .{ own.items, linked.items };
}

/// What an answer says of the files `checkpointable` and `withoutLinks` left
/// out; "" for none.
fn leftAsTheyWere(arena: Allocator, ignored: []const []const u8, linked: []const []const u8) Allocator.Error![]const u8 {
    const by_git = if (ignored.len == 0) "" else try std.fmt.allocPrint(arena, ". Left as they were, as git ignores them and Undo could not bring them back: {s}", .{try someOf(arena, ignored)});
    if (linked.len == 0) return by_git;
    return std.fmt.allocPrint(arena, "{s}. Left as {s} here: {s}", .{ by_git, if (linked.len == 1) "it was, as it is a link" else "they were, as they are links", try someOf(arena, linked) });
}

fn contains(list: []const []const u8, wanted: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, wanted)) return true;
    return false;
}

// ─── The job ─────────────────────────────────────────────────────────────

fn running(host: *Host) bool {
    const job = host.job orelse return false;
    return !job.finished.load(.acquire);
}

fn phaseOf(host: *Host) Phase {
    const job = host.job orelse return .done;
    return @fromBackingInt(@intCast(job.phase.load(.acquire)));
}

/// A finished job is let go; what it found is on disk.
fn reap(host: *Host) void {
    const job = host.job orelse return;
    if (!job.finished.load(.acquire)) return;
    job.destroy();
    host.job = null;
}

/// How far the try under way is, for the editor's card: null when none runs.
pub fn progress(session: *Session) ?Phase {
    if (!running(&session.upgrade_host)) return null;
    return phaseOf(&session.upgrade_host);
}

/// **A try running off the frame**, on its own thread with its own `Io`
/// and memory. Everything it finds is written to the try's folder.
pub const Job = struct {
    gpa: Allocator,
    arena_state: std.heap.ArenaAllocator,
    options: Options,
    phase: std.atomic.Value(u8) = .init(@backingInt(Phase.copying)),
    finished: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    /// Which file stopped it, when one did.
    trouble: files_mod.Trouble = .{},
    /// Why it stopped, where its folder takes no file that says so. Read once
    /// it is `finished`.
    untold: []const u8 = "",
    thread: if (possible) ?std.Thread else void = if (possible) null else {},

    pub const Kind = enum { start, again };

    pub const Options = struct {
        kind: Kind,
        store: engine_store.Store,
        project: []const u8,
        folder: []const u8,
        from: []const u8,
        to: []const u8,
        road: []const []const u8,
        new_program: []const u8,
        trusted: bool,
        player: ?play.Player,
        chain: migrate.Chain,
        /// This zigame's turn at the try, let go when it ends.
        turn: take_mod.Turn = .{},
    };

    /// Start it. Every string is copied; whoever starts it calls `destroy`.
    /// `options.turn` is the caller's still when it did not start.
    pub fn start(gpa: Allocator, options: Options) error{ OutOfMemory, NotStarted }!*Job {
        if (comptime !possible) return error.NotStarted;
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.* = .{ .gpa = gpa, .arena_state = .init(gpa), .options = options };
        errdefer job.arena_state.deinit();
        const arena = job.arena_state.allocator();
        var owned = options;
        owned.project = try arena.dupe(u8, options.project);
        owned.folder = try arena.dupe(u8, options.folder);
        owned.from = try arena.dupe(u8, options.from);
        owned.to = try arena.dupe(u8, options.to);
        owned.new_program = try arena.dupe(u8, options.new_program);
        const road = try arena.alloc([]const u8, options.road.len);
        for (options.road, road) |version, *copy| copy.* = try arena.dupe(u8, version);
        owned.road = road;
        if (options.store.dir) |dir| owned.store.dir = try arena.dupe(u8, dir);
        job.options = owned;
        job.thread = std.Thread.spawn(.{}, run, .{job}) catch |err| {
            log.warn("upgrade: the try was not started: {s}", .{@errorName(err)});
            return error.NotStarted;
        };
        return job;
    }

    /// Stop it at its next command and wait for it.
    pub fn destroy(self: *Job) void {
        if (comptime possible) {
            self.cancelled.store(true, .release);
            if (self.thread) |thread| thread.join();
        }
        self.arena_state.deinit();
        const gpa = self.gpa;
        self.* = undefined;
        gpa.destroy(self);
    }

    fn enter(self: *Job, phase: Phase) void {
        self.phase.store(@backingInt(phase), .release);
    }

    /// Whoever holds it lets it go, or the editor closes, which ends the engine
    /// that plays before that (`util/child_run.zig`).
    fn stopped(self: *const Job) bool {
        return self.cancelled.load(.acquire) or child_run.closing();
    }

    fn run(self: *Job) void {
        const gpa = std.heap.page_allocator;
        var threaded: std.Io.Threaded = .init(gpa, .{});
        defer threaded.deinit();
        blocking_io.inheritProcessEnviron(&threaded);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const io = threaded.io();
        const arena = arena_state.allocator();
        const ended = switch (self.options.kind) {
            .start => self.tryIt(arena, io),
            .again => self.playAgain(arena, io),
        };
        if (ended) |_| self.enter(.done) else |err| self.fail(arena, io, err);
        self.options.turn.end(io);
        self.finished.store(true, .release);
    }

    /// It stopped: `report` says why, in the try's folder or, where that takes
    /// no file, from `untold`.
    fn fail(self: *Job, arena: Allocator, io: std.Io, err: anyerror) void {
        const options = self.options;
        self.enter(.failed);
        var state = readState(arena, io, options.folder) orelse State{ .project = options.project, .from = options.from, .to = options.to };
        state.failure = if (self.stopped())
            if (state.migrated.len == 0) closed_early else closed_late
        else if (self.trouble.path.len > 0)
            std.fmt.allocPrint(arena, "the try stopped: {s}", .{self.trouble.words(arena) catch "a file of it could not be read or written"}) catch "the try stopped"
        else
            std.fmt.allocPrint(arena, "the try stopped: {s}", .{@errorName(err)}) catch "the try stopped";
        log.warn("upgrade: {s}", .{state.failure});
        writeJson(arena, io, options.folder, state_file, state) catch {
            self.untold = self.arena_state.allocator().dupe(u8, state.failure) catch "the try stopped";
        };
    }

    /// Who stops its copying, and where it says which file it stopped at.
    fn watch(self: *Job) files_mod.Watch {
        return .{ .stop = &self.cancelled, .trouble = &self.trouble };
    }

    fn player(self: *Job, program: *play.ProgramPlayer) play.Player {
        return self.options.player orelse program.player();
    }

    fn side(self: *Job, arena: Allocator, io: std.Io, program: []const u8, version: []const u8, dir: []const u8, name: []const u8) !upgrade.Record {
        var real: play.ProgramPlayer = .{};
        const out = try std.fs.path.join(arena, &.{ self.options.folder, name });
        files_mod.removeTree(io, out);
        try Dir.cwd().createDirPath(io, out);
        const record = try self.player(&real).record(arena, io, .{
            .program = program,
            .version = version,
            .dir = dir,
            .out = out,
            .trusted = self.options.trusted,
            .cancelled = &self.cancelled,
        });
        // Cut short, it is no record: `again` would take it for the engine's answer.
        if (self.stopped()) return error.Cancelled;
        const path = try std.fs.path.join(arena, &.{ out, record_file });
        try whole_file.replace(io, path, try upgrade.recordJson(arena, record), .{});
        return record;
    }

    /// `side`, for the copy that may be taken: what the game writes meanwhile
    /// is put back as it was. So the next engine starts from the same saves,
    /// and the project never gets those of a game nobody played.
    fn sideOfCopy(self: *Job, arena: Allocator, io: std.Io, program: []const u8, version: []const u8, name: []const u8) !upgrade.Record {
        const copy = try copyPath(arena, self.options.folder);
        const aside = try std.fs.path.join(arena, &.{ self.options.folder, aside_dir });
        try files_mod.setAside(arena, io, copy, &written_in_play, aside, self.watch());
        const record = self.side(arena, io, program, version, copy, name);
        try files_mod.putBack(arena, io, copy, &written_in_play, aside, self.watch());
        return record;
    }

    /// The old engine's program, or why there is none.
    fn oldEngine(self: *Job, arena: Allocator, io: std.Io) !union(enum) { ready: []const u8, missing: []const u8 } {
        var store = self.options.store;
        store.allocator = arena;
        store.io = io;
        const version = self.options.from;
        if (std.mem.eql(u8, version, self.options.to)) return .{ .ready = self.options.new_program };
        return switch (try engine_versions_ops.needed(arena, &store, self.options.project, version)) {
            .ready => |engine| .{ .ready = engine.path },
            .away => |why| .{ .missing = if (std.mem.indexOf(u8, why, "engine fetch") != null) try std.fmt.allocPrint(arena, "{s}, then play the try again", .{why}) else why },
        };
    }

    fn tryIt(self: *Job, arena: Allocator, io: std.Io) anyerror!void {
        const options = self.options;
        files_mod.deleteFolder(io, options.folder) catch |err| return self.watch().failed(options.folder, .deleted, err);
        Dir.cwd().createDirPath(io, options.folder) catch |err| return self.watch().failed(options.folder, .written, err);
        const copy = try copyPath(arena, options.folder);
        // Before the copy, which can fail: there is a try to say so of.
        var state: State = .{ .project = options.project, .from = options.from, .to = options.to };
        try self.note(arena, io, state_file, state);
        state.files = try files_mod.copyProject(arena, io, options.project, copy, self.watch());
        try self.note(arena, io, state_file, state);

        self.enter(.old_engine);
        var old: ?upgrade.Record = null;
        switch (try self.oldEngine(arena, io)) {
            .ready => |program| old = try self.sideOfCopy(arena, io, program, options.from, "old"),
            .missing => |reason| state.one_sided_reason = reason,
        }

        self.enter(.bringing_forward);
        var chain = options.chain;
        chain.trouble = &self.trouble;
        state.steps = try migrate.bringForward(arena, io, copy, options.from, options.road, chain);
        try files_mod.setAside(arena, io, copy, &players_own, try std.fs.path.join(arena, &.{ options.folder, own_dir }), self.watch());
        state.migrated = try files_mod.filesWith(arena, io, copy, self.watch());
        try self.note(arena, io, state_file, state);

        self.enter(.new_engine);
        const new = try self.sideOfCopy(arena, io, options.new_program, options.to, "new");

        self.enter(.comparing);
        try self.compareAndWrite(arena, io, state, old, new, &.{});
    }

    fn playAgain(self: *Job, arena: Allocator, io: std.Io) anyerror!void {
        const options = self.options;
        var state = readState(arena, io, options.folder) orelse return error.NoTry;
        const copy = try copyPath(arena, options.folder);
        const report_path = try std.fs.path.join(arena, &.{ options.folder, report_file });
        files_mod.deleteOne(io, report_path) catch |err| return self.watch().failed(report_path, .deleted, err);
        state.failure = "";
        // A play that was cut short left the copy as the game had it then, and
        // so did a game that somebody played in it.
        try files_mod.putBack(arena, io, copy, &written_in_play, try std.fs.path.join(arena, &.{ options.folder, aside_dir }), self.watch());
        try putPlayersOwn(arena, io, options.folder, self.watch());

        self.enter(.old_engine);
        var old = readRecord(arena, io, options.folder, "old");
        // What kept it from starting may be gone.
        if (old) |record| if (record.nothingRan() != null) {
            old = null;
        };
        if (old == null) old_side: {
            // Its engine may be here now. It plays the project as it was
            // copied, which is the project still when nothing moved since.
            const program = switch (try self.oldEngine(arena, io)) {
                .ready => |path| path,
                .missing => |reason| {
                    state.one_sided_reason = reason;
                    break :old_side;
                },
            };
            const now = try files_mod.filesWith(arena, io, options.project, self.watch());
            if ((try files_mod.changes(arena, state.files, now)).len != 0) {
                state.one_sided_reason = "the project changed since the copy was made, so its own engine cannot play it as it was: leave this try and start again";
                break :old_side;
            }
            const before = try std.fs.path.join(arena, &.{ options.folder, "before" });
            files_mod.removeTree(io, before);
            try files_mod.copyToPlay(arena, io, options.project, before, self.watch());
            defer files_mod.removeTree(io, before);
            old = try self.side(arena, io, program, options.from, before, "old");
            state.one_sided_reason = "";
        }

        self.enter(.new_engine);
        const new = try self.sideOfCopy(arena, io, options.new_program, options.to, "new");

        self.enter(.comparing);
        const fixed = try files_mod.changes(arena, state.migrated, try files_mod.filesWith(arena, io, copy, self.watch()));
        try self.compareAndWrite(arena, io, state, old, new, fixed);
    }

    fn compareAndWrite(self: *Job, arena: Allocator, io: std.Io, state: State, old: ?upgrade.Record, new: upgrade.Record, fixed: []const upgrade.Change) !void {
        // A copy whose `project.json` a fix broke did not play: that is in the report.
        const kept = if (migrate.behaviourAt(arena, io, try copyPath(arena, self.options.folder))) |said|
            try migrate.behaviourKept(arena, said)
        else |err| if (err == error.OutOfMemory) return err else &.{};
        const found = try upgrade.compare(arena, io, state.from, old, new, .{
            .one_sided_reason = state.one_sided_reason,
            .steps = state.steps,
            .fixed = fixed,
            .kept = kept,
        });
        try self.note(arena, io, state_file, state);
        try self.note(arena, io, report_file, found);
    }

    /// `writeJson`, for a try that says which file it could not write.
    fn note(self: *Job, arena: Allocator, io: std.Io, name: []const u8, value: anytype) !void {
        const folder = self.options.folder;
        writeJson(arena, io, folder, name, value) catch |err| return self.watch().failed(try std.fs.path.join(arena, &.{ folder, name }), .written, err);
    }
};

/// What a try says that ended with its zigame: before its files were forward,
/// and after.
const closed_early = "zigame closed before the try was done: it can be tried again";
const closed_late = "zigame closed before the try was done; the copy can be played again";

fn readRecord(arena: Allocator, io: std.Io, folder: []const u8, name: []const u8) ?upgrade.Record {
    const path = std.fs.path.join(arena, &.{ folder, name, record_file }) catch return null;
    const bytes = Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 20)) catch return null;
    return upgrade.parseRecord(arena, bytes);
}

test {
    _ = @import("upgrade_ops_tests.zig");
    _ = @import("upgrade_ops_take_tests.zig");
    _ = @import("upgrade_ops_end_tests.zig");
    _ = @import("upgrade_ops_try_tests.zig");
    _ = play;
}
