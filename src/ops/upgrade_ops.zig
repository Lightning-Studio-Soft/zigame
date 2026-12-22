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
const checkpoint_ops = @import("checkpoint_ops.zig");
const harness_ops = @import("harness_ops.zig");
const save_mod = @import("../save/save.zig");
const answer_budget = @import("../mcp/answer_budget.zig");
const blocking_io = @import("../util/blocking_io.zig");
const child_run = @import("../util/child_run.zig");
const git = @import("../history/git.zig");
const history_mod = @import("../history/history.zig");
const merge = @import("../history/merge.zig");
pub const play = @import("upgrade_ops_play.zig");
pub const take_mod = @import("upgrade_ops_take.zig");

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
    /// the checkpoint is made: a zigame ended meanwhile left some of it there.
    taking: []const upgrade.Change = &.{},
};

/// What every door shows.
pub const Answer = struct {
    /// `started`, `running`, `reported`, `taken`, `left`, `none` or `refused`.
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

/// What an engine writes of the project while it plays it: the game's saves
/// with the player's progress, the snapshots a play test takes, and
/// `project.json`, where the scene that is pictured is the start scene.
const written_in_play = [_][]const u8{ save_mod.dir_name, harness_ops.snapshot_dir, manifest_mod.file_name };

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
    // A report only looks, unless there is something to put back first.
    const cut_short = !running(host) and wasCutShort(arena, session.io, folder);
    const turn: take_mod.Turn = if (cut_short or request.action != .report)
        try take_mod.Turn.begin(session.io, arena, folder) orelse return refused("another zigame is writing this upgrade into the project right now: ask again once it is done")
    else
        .{};
    defer turn.end(session.io);
    var changed: []const []const u8 = &.{};
    if (cut_short) switch (try settle(session, arena, folder)) {
        .settled => |since| changed = since,
        .refused => |answer| return answer,
    };
    return switch (request.action) {
        .start => start(session, host, arena, folder, request.to),
        .again => again(session, host, arena, folder),
        .report => report(host, arena, folder, request.detail),
        .take => take(session, host, arena, folder),
        .leave => leave(session, host, arena, folder, changed),
    };
}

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

fn start(session: *Session, host: *Host, arena: Allocator, folder: []const u8, wanted: ?[]const u8) api.Error!Answer {
    if (comptime !possible) return refused("this build cannot try an upgrade");
    if (running(host)) return .{ .state = "running", .note = "an upgrade is already being tried: upgrade_report says how far it is", .phase = phaseOf(host).words() };
    if (readState(arena, session.io, folder) != null) return .{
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
        else => return refused(try std.fmt.allocPrint(arena, "zigame {s} is not on this computer: `zigame engine fetch {s}` gets it", .{ to, to })),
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
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotStarted => return refused("the try could not be started"),
    };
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

fn again(session: *Session, host: *Host, arena: Allocator, folder: []const u8) api.Error!Answer {
    if (comptime !possible) return refused("this build cannot try an upgrade");
    if (running(host)) return .{ .state = "running", .note = "the try is still running: upgrade_report says how far it is", .phase = phaseOf(host).words() };
    const state = readState(arena, session.io, folder) orelse return .{ .state = "none", .note = "no upgrade of this project is being tried: start one first" };
    if (state.migrated.len == 0) return refused("this try never finished bringing the files forward: leave it and start again");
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
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotStarted => return refused("the try could not be started"),
    };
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
    if (running(host)) {
        const state = readState(arena, io, folder);
        return .{
            .state = "running",
            .note = "the try is still running",
            .phase = phaseOf(host).words(),
            .from = if (state) |known| known.from else "",
            .to = if (state) |known| known.to else "",
            .copy = try copyPath(arena, folder),
        };
    }
    reap(host);
    const state = readState(arena, io, folder) orelse return .{ .state = "none", .note = "no upgrade of this project is being tried" };
    const copy = try copyPath(arena, folder);
    const found = readReport(arena, io, folder) orelse return .{
        .state = "failed",
        .note = if (state.failure.len > 0) state.failure else "the try stopped before it compared the two: leave it and start again",
        .from = state.from,
        .to = state.to,
        .copy = copy,
    };
    if (detail) return reported(arena, state, found, found, copy);
    // `lean` measures each row alone; the copy's path, the pictures' paths and
    // the nesting grow with the machine's folders, so the whole answer is
    // measured as it goes out and the last row dropped while it is over.
    var shown = try lean(arena, found);
    while (true) {
        const answer = try reported(arena, state, found, shown, copy);
        if (shown.differences.len <= 1) return answer;
        if ((try answerJson(arena, answer)).len <= answer_budget.ceiling) return answer;
        shown.differences = shown.differences[0 .. shown.differences.len - 1];
    }
}

/// The answer for a finished try: `shown` is the report as given, `found` the
/// whole one.
fn reported(arena: Allocator, state: State, found: upgrade.Report, shown: upgrade.Report, copy: []const u8) Allocator.Error!Answer {
    const real = found.real();
    const rest = found.differences.len - shown.differences.len;
    return .{
        .state = "reported",
        .note = try std.fmt.allocPrint(arena, "{d} difference{s}{s}, the worst first; take it, leave it, or fix the copy and play it again{s}", .{
            real,
            if (real == 1) "" else "s",
            if (found.one_sided) " on the new side alone (one-sided)" else "",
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

/// The report the try wrote, read back into `arena`.
pub fn readReport(arena: Allocator, io: std.Io, folder: []const u8) ?upgrade.Report {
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
    try engine_store.writeWhole(arena, io, path, bytes);
}

pub fn copyPath(arena: Allocator, folder: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(arena, &.{ folder, "copy" });
}

// ─── Take and leave ──────────────────────────────────────────────────────

/// `changed`: files a take that was cut short wrote and somebody changed since.
fn leave(session: *Session, host: *Host, arena: Allocator, folder: []const u8, changed: []const []const u8) api.Error!Answer {
    const was_running = running(host);
    host.deinit();
    const there = readState(arena, session.io, folder) != null or was_running;
    files_mod.removeTree(session.io, folder);
    if (!there) return .{ .state = "none", .note = "no upgrade of this project was being tried" };
    if (changed.len == 0) return .{ .state = "left", .note = "the copy is deleted; the project is as it was" };
    return .{ .state = "left", .note = try std.fmt.allocPrint(
        arena,
        "the copy is deleted; the project is as it was but for {s}, changed since the upgrade wrote it: the last checkpoint has what it was",
        .{try someOf(arena, changed)},
    ) };
}

/// Whether a take of the try in `folder` was begun and is not through.
fn wasCutShort(arena: Allocator, io: std.Io, folder: []const u8) bool {
    const state = readState(arena, io, folder) orelse return false;
    return state.taking.len > 0;
}

/// **A take that was cut short, seen to before anything else**: a zigame that
/// was ended while it wrote left some of the files, and the project gets its
/// own back. `settled` names those somebody changed since: they stay.
fn settle(session: *Session, arena: Allocator, folder: []const u8) api.Error!union(enum) { settled: []const []const u8, refused: Answer } {
    // Read in this zigame's turn: the one before may have got through.
    const state = readState(arena, session.io, folder) orelse return .{ .settled = &.{} };
    if (state.taking.len == 0) return .{ .settled = &.{} };
    const files = try takeFiles(session, arena, folder, state, state.taking);
    var runner: git.Runner = .{ .io = session.io, .root = session.project.root };
    if (try files.allWritten()) {
        // Ended after the checkpoint and before the copy was deleted?
        const unsaved = switch (try unsavedOf(arena, &runner, try pathsOf(arena, state.taking))) {
            .paths => |paths| paths,
            .refused => |why| return .{ .refused = refused(try std.fmt.allocPrint(arena, "taking the upgrade was cut short, and git cannot say how far it came: {s}", .{why})) },
        };
        if (unsaved.len == 0) {
            forgetTry(session.io, arena, folder);
            log.info("upgrade: the one taken last has its checkpoint", .{});
            return .{ .settled = &.{} };
        }
    }
    const left = try putBack(&files, state, &runner);
    if (left.stuck.len > 0) return .{ .refused = refused(try stuckWords(&files, left.stuck)) };
    return .{ .settled = left.changed };
}

/// The files of a take of the try in `folder`.
pub fn takeFiles(session: *Session, arena: Allocator, folder: []const u8, state: State, changes: []const upgrade.Change) Allocator.Error!take_mod.Files {
    return .{ .session = session, .arena = arena, .folder = folder, .copy = try copyPath(arena, folder), .changes = changes, .before = state.files };
}

/// Keep what the project has of `files`, and note that they are being written.
pub fn beginTaking(files: *const take_mod.Files, state: State) !void {
    try files.keep();
    var taking = state;
    taking.taking = files.changes;
    try writeJson(files.arena, files.session.io, files.folder, state_file, taking);
}

/// The project's own files again, for git too. The note that they are being
/// written goes once every one of them is back.
fn putBack(files: *const take_mod.Files, state: State, runner: *git.Runner) api.Error!take_mod.Files.Left {
    const arena = files.arena;
    const left = try files.putBack();
    // What git had taken of them already. It refuses where its own lock is
    // left behind, and then it had taken nothing.
    if (pathsFile(arena, runner.io, files.folder, try pathsOf(arena, files.changes))) |list| {
        _ = runner.run(arena, &.{ "reset", "-q", "--pathspec-from-file", list, "--pathspec-file-nul" }) catch {};
    } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
    if (left.changed.len + left.stuck.len > 0) return left;
    var settled = state;
    settled.taking = &.{};
    writeJson(arena, runner.io, files.folder, state_file, settled) catch return error.IoFailed;
    try files.forget();
    return left;
}

/// Why a take did not get through, once the project has its own files again.
fn undone(files: *const take_mod.Files, state: State, runner: *git.Runner, why: []const u8) api.Error!Answer {
    const left = try putBack(files, state, runner);
    if (left.stuck.len > 0) return refused(try std.fmt.allocPrint(files.arena, "{s}. And {s}", .{ why, try stuckWords(files, left.stuck) }));
    return refused(try std.fmt.allocPrint(files.arena, "{s}. The project is as it was, and the try is still here: take it again once that is seen to", .{why}));
}

fn stuckWords(files: *const take_mod.Files, stuck: []const []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(files.arena, "{s} could not be put back as it was before the upgrade. Ask again once the project's files may be written to; what they were is kept in {s}", .{ try someOf(files.arena, stuck), try files.keptPath() });
}

/// The try and its copy, gone: its notes first, so that what a system does not
/// delete yet is no try.
fn forgetTry(io: std.Io, arena: Allocator, folder: []const u8) void {
    const notes = std.fs.path.join(arena, &.{ folder, state_file }) catch return;
    Dir.cwd().deleteFile(io, notes) catch {};
    files_mod.removeTree(io, folder);
}

/// `paths` for a sentence, five of them at most.
fn someOf(arena: Allocator, paths: []const []const u8) Allocator.Error![]const u8 {
    const named = @min(paths.len, 5);
    const names = try std.mem.join(arena, ", ", paths[0..named]);
    return if (paths.len > named) std.fmt.allocPrint(arena, "{s} and {d} more", .{ names, paths.len - named }) else names;
}

fn pathsOf(arena: Allocator, changes: []const upgrade.Change) Allocator.Error![]const []const u8 {
    const paths = try arena.alloc([]const u8, changes.len);
    for (changes, paths) |change, *path| path.* = change.path;
    return paths;
}

/// **Take it**: the copy's changes, written into the project as one
/// checkpoint. Refused when a file the upgrade changes was changed in the
/// project since the copy was made. Whatever fails, the project is as it was.
fn take(session: *Session, host: *Host, arena: Allocator, folder: []const u8) api.Error!Answer {
    if (running(host)) return .{ .state = "running", .note = "the try is still running: take it once it reported", .phase = phaseOf(host).words() };
    reap(host);
    const io = session.io;
    const state = readState(arena, io, folder) orelse return .{ .state = "none", .note = "no upgrade of this project is being tried: start one first" };
    const found = readReport(arena, io, folder) orelse return refused("the try has not compared the two yet: play it again, or leave it");
    const root = session.project.root;
    if (!std.mem.eql(u8, root, state.project)) return refused("that try was made from another folder");
    if (session.play_state != .stopped) return refused("the game is playing, and taking it rewrites files under it: stop it first");
    // The live world is on disk before it is compared, as a checkpoint has it:
    // an edit not saved yet is a change made in the project since the copy.
    _ = try checkpoint_ops.saveOpenScene(session);
    const copy = try copyPath(arena, folder);
    const copied = files_mod.files(arena, io, copy) catch return refused("the copy could not be read");
    const every = try files_mod.changes(arena, state.files, copied);
    if (every.len == 0) return refused("the copy changes nothing in the project");
    const own, const linked = try withoutLinks(arena, io, root, every);
    if (own.len == 0) return refused(try std.fmt.allocPrint(arena, "all that the copy changes are links here, which an upgrade leaves as they are: {s}", .{try someOf(arena, linked)}));

    var runner: git.Runner = .{ .io = io, .root = root };
    const head = runner.probe(arena, &.{ "rev-parse", "--verify", "HEAD" }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else refused(git_away ++ ", so no checkpoint could be made. Nothing was written");
    if (head == null) return refused("the project has no checkpoint history, so an upgrade could not be undone: make a checkpoint first");
    const changes, const ignored = checkpointable(arena, &runner, own) catch |err| return if (err == error.GitFailed) refused("git could not say which of the files it ignores (the log says why). Nothing was written") else err;
    if (changes.len == 0 or contains(ignored, manifest_mod.file_name)) return refused(try std.fmt.allocPrint(
        arena,
        "git ignores {s} here, so no checkpoint has what the upgrade writes and Undo could not bring it back: take it out of .gitignore and make a checkpoint first",
        .{if (changes.len == 0) ignored[0] else manifest_mod.file_name},
    ));

    // A file the upgrade writes that was changed in the project meanwhile
    // would be lost: say which, and write nothing.
    var moved: std.ArrayList([]const u8) = .empty;
    for (changes) |change| {
        const now = files_mod.digestAt(arena, io, root, change.path) catch return error.IoFailed;
        const then = files_mod.digestIn(state.files, change.path);
        const same = if (now) |digest| (then != null and std.mem.eql(u8, digest, then.?)) else then == null;
        if (!same) try moved.append(arena, change.path);
    }
    if (moved.items.len > 0) return .{
        .state = "refused",
        .note = try std.fmt.allocPrint(arena, "changed in the project since the copy was made: {s}. Leave this try and start again", .{try std.mem.join(arena, ", ", moved.items)}),
        .from = state.from,
        .to = state.to,
        .copy = copy,
    };

    const paths = try pathsOf(arena, changes);
    if (try saveFirst(arena, &runner, folder, paths, state.from, state.to)) |why| return refused(try std.fmt.allocPrint(
        arena,
        "what the project has not saved yet could not be made a checkpoint first: {s}. Nothing was written: take it again once that is seen to",
        .{why},
    ));

    const files = try takeFiles(session, arena, folder, state, changes);
    beginTaking(&files, state) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else refused(try std.fmt.allocPrint(
        arena,
        "what the project has now could not be kept in {s} first ({s}). Nothing was written: take it again once that is seen to",
        .{ folder, @errorName(err) },
    ));
    const scene = session.scene_path;
    const scene_changed = if (scene) |open| contains(paths, open) else false;
    if (scene_changed) if (session.watcher) |watcher| watcher.expectWrite(scene.?) catch {};
    // Written or put back, the scene's file is as zigame left it.
    defer if (scene_changed) if (session.watcher) |watcher| watcher.confirmWrite(scene.?) catch {};
    if (try files.write()) |why| return undone(&files, state, &runner, why);

    const same = std.mem.eql(u8, state.from, state.to);
    const subject = if (same)
        try std.fmt.allocPrint(arena, "{s}written as zigame {s} writes it", .{ history_mod.prefix.upgrade, state.to })
    else
        try std.fmt.allocPrint(arena, "{s}{s} → {s}", .{ history_mod.prefix.upgrade, state.from, state.to });
    const body = try std.fmt.allocPrint(arena, "Tried on a copy first: {d} difference{s}{s}.", .{
        found.real(), if (found.real() == 1) "" else "s", if (found.one_sided) ", the new side alone" else "",
    });
    const commit = switch (try commitOnly(arena, &runner, folder, changes, subject, body)) {
        .made => |made| made,
        .refused => |why| return undone(&files, state, &runner, try std.fmt.allocPrint(arena, "git made no checkpoint of it: {s}", .{why})),
    };
    forgetTry(io, arena, folder);
    if (scene_changed) session.reloadScene() catch {};
    session.noteHistoryChanged();
    log.info("upgrade: took {s} → {s} as {s} ({d} files)", .{ state.from, state.to, commit[0..@min(commit.len, 7)], paths.len });
    const left = try leftAsTheyWere(arena, ignored, linked);
    return .{
        .state = "taken",
        .note = if (same)
            try std.fmt.allocPrint(arena, "every old name is written anew, as one checkpoint; Undo brings the old ones back{s}", .{left})
        else
            try std.fmt.allocPrint(arena, "the project runs on zigame {s} now, as one checkpoint; Undo brings back {s}{s}", .{ state.to, state.from, left }),
        .from = state.from,
        .to = state.to,
        .checkpoint = commit,
    };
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

/// What a checkpoint can hold of `changes`, and the paths it cannot: a file git
/// ignores is in none, so Undo could not bring it back. It stays as it is, and
/// zigame reads it as it is.
fn checkpointable(arena: Allocator, runner: *git.Runner, changes: []const upgrade.Change) api.Error!struct { []const upgrade.Change, []const []const u8 } {
    // As git takes them here and says them again: a name that begins with a
    // colon would be more than a name to it.
    const paths = try arena.alloc([]const u8, changes.len);
    for (changes, paths) |change, *path| path.* = try std.mem.concat(arena, u8, &.{ "./", change.path });
    var kept: std.ArrayList(upgrade.Change) = .empty;
    var ignored: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (at < paths.len) {
        const some = paths[at..][0..onOneLine(paths[at..])];
        const words = try std.mem.concat(arena, []const u8, &.{ &.{ "check-ignore", "--" }, some });
        const asked = runner.run(arena, words) catch return error.GitFailed;
        // It exits 1 when git ignores none of them.
        if (!asked.ok and !(asked.term == .exited and asked.term.exited == 1)) return error.GitFailed;
        for (some, changes[at..][0..some.len]) |path, change| {
            const is_ignored = if (some.len == 1) asked.ok else hasLine(asked.stdout, path);
            if (is_ignored) try ignored.append(arena, change.path) else try kept.append(arena, change);
        }
        at += some.len;
    }
    return .{ kept.items, ignored.items };
}

/// How many of `paths` go on one command line, one at least: Windows refuses a
/// line past 32,767 characters. One whose name git answers in quotes goes
/// alone, and then the exit code is the answer.
fn onOneLine(paths: []const []const u8) usize {
    var length: usize = 0;
    for (paths, 0..) |path, count| {
        const quoted = for (path) |byte| {
            if (byte == '"' or byte == '\\' or std.ascii.isControl(byte)) break true;
        } else false;
        length += path.len + "\"\" ".len;
        if (count > 0 and (quoted or length > 24_000)) return count;
        if (quoted) return 1;
    }
    return paths.len;
}

fn hasLine(text: []const u8, wanted: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (std.mem.eql(u8, line, wanted)) return true;
    return false;
}

/// What an answer says of the files `checkpointable` and `withoutLinks` left
/// out; "" for none.
fn leftAsTheyWere(arena: Allocator, ignored: []const []const u8, linked: []const []const u8) Allocator.Error![]const u8 {
    const by_git = if (ignored.len == 0) "" else try std.fmt.allocPrint(arena, ". Left as they were, as git ignores them and Undo could not bring them back: {s}", .{try someOf(arena, ignored)});
    if (linked.len == 0) return by_git;
    return std.fmt.allocPrint(arena, "{s}. Left as {s} here: {s}", .{ by_git, if (linked.len == 1) "it was, as it is a link" else "they were, as they are links", try someOf(arena, linked) });
}

const git_away = "git could not be run (the log says why)";

/// Why git did not do `words`, on one line and in its own; null when it did.
fn refusedBy(arena: Allocator, runner: *git.Runner, words: []const []const u8) Allocator.Error!?[]const u8 {
    const result = runner.run(arena, words) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else git_away;
    return if (result.ok) null else try itsWords(arena, result);
}

fn itsWords(arena: Allocator, result: git.Output) Allocator.Error![]const u8 {
    var exit_buffer: [48]u8 = undefined;
    const said = if (result.trimmedErr().len > 0) result.trimmedErr() else if (result.trimmedOut().len > 0) result.trimmedOut() else result.exitText(&exit_buffer);
    const line = try arena.dupe(u8, said[0..@min(said.len, 400)]);
    for (line) |*byte| if (std.ascii.isControl(byte.*)) {
        byte.* = ' ';
    };
    return std.mem.trimEnd(u8, line, ". ");
}

/// Those of `paths` whose content no checkpoint has, or why git does not say.
fn unsavedOf(arena: Allocator, runner: *git.Runner, paths: []const []const u8) Allocator.Error!union(enum) { paths: []const []const u8, refused: []const u8 } {
    var unsaved: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (at < paths.len) {
        const some = paths[at..][0..onOneLine(paths[at..])];
        const words = try std.mem.concat(arena, []const u8, &.{ &.{ git.only_look, "--literal-pathspecs", "status", "--porcelain", "-z", "--no-renames", "--untracked-files=all", "--" }, some });
        const status = runner.run(arena, words) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else .{ .refused = git_away };
        if (!status.ok) return .{ .refused = try itsWords(arena, status) };
        var entries = std.mem.splitScalar(u8, status.stdout, 0);
        while (entries.next()) |entry| if (entry.len > "XY ".len) try unsaved.append(arena, entry["XY ".len..]);
        at += some.len;
    }
    return .{ .paths = unsaved.items };
}

/// The project's unsaved changes to `paths` made a checkpoint of their own
/// first, so the upgrade's holds only the upgrade and Undo of it leaves them.
/// Why not, when git does not.
fn saveFirst(arena: Allocator, runner: *git.Runner, folder: []const u8, paths: []const []const u8, old: []const u8, new: []const u8) api.Error!?[]const u8 {
    // Only those: git adds no path that is not there yet.
    const unsaved = switch (try unsavedOf(arena, runner, paths)) {
        .paths => |some| some,
        .refused => |why| return why,
    };
    if (unsaved.len == 0) return null;
    const list = try pathsFile(arena, runner.io, folder, unsaved);
    if (try refusedBy(arena, runner, &.{ "add", "-A", "--pathspec-from-file", list, "--pathspec-file-nul" })) |why| return why;
    const subject = try std.fmt.allocPrint(arena, "{s}saved before upgrading {s} → {s}", .{ history_mod.prefix.direct_edit, old, new });
    return refusedBy(arena, runner, &.{ "commit", "-q", "--no-verify", "-m", subject, "--pathspec-from-file", list, "--pathspec-file-nul" });
}

/// Stage `changes` and commit only them, whatever else the project has
/// unsaved: the commit's sha, in `arena`, or why git made none.
fn commitOnly(arena: Allocator, runner: *git.Runner, folder: []const u8, changes: []const upgrade.Change, subject: []const u8, body: []const u8) api.Error!union(enum) { made: []const u8, refused: []const u8 } {
    var written: std.ArrayList([]const u8) = .empty;
    var removed: std.ArrayList([]const u8) = .empty;
    for (changes) |change| try (if (change.how == .removed) &removed else &written).append(arena, change.path);
    if (written.items.len > 0) {
        const list = try pathsFile(arena, runner.io, folder, written.items);
        if (try refusedBy(arena, runner, &.{ "add", "--pathspec-from-file", list, "--pathspec-file-nul" })) |why| return .{ .refused = why };
    }
    if (removed.items.len > 0) {
        const list = try pathsFile(arena, runner.io, folder, removed.items);
        if (try refusedBy(arena, runner, &.{ "rm", "-q", "--cached", "--ignore-unmatch", "--pathspec-from-file", list, "--pathspec-file-nul" })) |why| return .{ .refused = why };
    }
    const list = try pathsFile(arena, runner.io, folder, try pathsOf(arena, changes));
    if (try refusedBy(arena, runner, &.{ "commit", "-q", "--no-verify", "-m", subject, "-m", body, "--pathspec-from-file", list, "--pathspec-file-nul" })) |why| return .{ .refused = why };
    return .{ .made = runner.output(arena, &.{ "rev-parse", "HEAD" }) catch return error.GitFailed };
}

/// `paths` in a file of the try's folder, as `--pathspec-from-file` reads
/// them, so a thousand of them are no command line Windows refuses. Good until
/// the next call.
fn pathsFile(arena: Allocator, io: std.Io, folder: []const u8, paths: []const []const u8) api.Error![]const u8 {
    var list: std.Io.Writer.Allocating = .init(arena);
    for (paths) |path| list.writer.print("{s}{s}\x00", .{ merge.literal_magic, path }) catch return error.OutOfMemory;
    const path = try std.fs.path.join(arena, &.{ folder, "paths" });
    engine_store.writeWhole(arena, io, path, list.written()) catch return error.IoFailed;
    return path;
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
    };

    /// Start it. Every string is copied; whoever starts it calls `destroy`.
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
        if (ended) |_| self.enter(.done) else |err| {
            self.enter(.failed);
            log.warn("upgrade: the try stopped: {s}", .{@errorName(err)});
            if (readState(arena, io, self.options.folder)) |state| {
                var failed = state;
                failed.failure = if (!self.stopped())
                    std.fmt.allocPrint(arena, "the try stopped: {s}", .{@errorName(err)}) catch "the try stopped"
                else if (state.migrated.len == 0)
                    "zigame closed before the try was done: leave it and start again"
                else
                    "zigame closed before the try was done; the copy can be played again";
                writeJson(arena, io, self.options.folder, state_file, failed) catch {};
            }
        }
        self.finished.store(true, .release);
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
        try engine_store.writeWhole(arena, io, path, try upgrade.recordJson(arena, record));
        return record;
    }

    /// `side`, for the copy that may be taken: what the game writes meanwhile
    /// is put back as it was. So the next engine starts from the same saves,
    /// and the project never gets those of a game nobody played.
    fn sideOfCopy(self: *Job, arena: Allocator, io: std.Io, program: []const u8, version: []const u8, name: []const u8) !upgrade.Record {
        const copy = try copyPath(arena, self.options.folder);
        const aside = try std.fs.path.join(arena, &.{ self.options.folder, aside_dir });
        try files_mod.setAside(arena, io, copy, &written_in_play, aside);
        const record = self.side(arena, io, program, version, copy, name);
        try files_mod.putBack(arena, io, copy, &written_in_play, aside);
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
        files_mod.removeTree(io, options.folder);
        try Dir.cwd().createDirPath(io, options.folder);
        const copy = try copyPath(arena, options.folder);
        var state: State = .{ .project = options.project, .from = options.from, .to = options.to };
        state.files = try files_mod.copyProject(arena, io, options.project, copy, &self.cancelled);
        try writeJson(arena, io, options.folder, state_file, state);

        self.enter(.old_engine);
        var old: ?upgrade.Record = null;
        switch (try self.oldEngine(arena, io)) {
            .ready => |program| old = try self.sideOfCopy(arena, io, program, options.from, "old"),
            .missing => |reason| state.one_sided_reason = reason,
        }

        self.enter(.bringing_forward);
        state.steps = try migrate.bringForward(arena, io, copy, options.from, options.road, options.chain);
        state.migrated = try files_mod.files(arena, io, copy);
        try writeJson(arena, io, options.folder, state_file, state);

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
        Dir.cwd().deleteFile(io, report_path) catch {};
        state.failure = "";
        // A play that was cut short left the copy as the game had it then.
        try files_mod.putBack(arena, io, copy, &written_in_play, try std.fs.path.join(arena, &.{ options.folder, aside_dir }));

        self.enter(.old_engine);
        var old = readRecord(arena, io, options.folder, "old");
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
            const now = try files_mod.files(arena, io, options.project);
            if ((try files_mod.changes(arena, state.files, now)).len != 0) {
                state.one_sided_reason = "the project changed since the copy was made, so its own engine cannot play it as it was: leave this try and start again";
                break :old_side;
            }
            const before = try std.fs.path.join(arena, &.{ options.folder, "before" });
            files_mod.removeTree(io, before);
            try files_mod.copyToPlay(arena, io, options.project, before, &self.cancelled);
            defer files_mod.removeTree(io, before);
            old = try self.side(arena, io, program, options.from, before, "old");
            state.one_sided_reason = "";
        }

        self.enter(.new_engine);
        const new = try self.sideOfCopy(arena, io, options.new_program, options.to, "new");

        self.enter(.comparing);
        const fixed = try files_mod.changes(arena, state.migrated, try files_mod.files(arena, io, copy));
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
        try writeJson(arena, io, self.options.folder, state_file, state);
        try writeJson(arena, io, self.options.folder, report_file, found);
    }
};

fn readRecord(arena: Allocator, io: std.Io, folder: []const u8, name: []const u8) ?upgrade.Record {
    const path = std.fs.path.join(arena, &.{ folder, name, record_file }) catch return null;
    const bytes = Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 20)) catch return null;
    return upgrade.parseRecord(arena, bytes);
}

test {
    _ = @import("upgrade_ops_tests.zig");
    _ = play;
}
