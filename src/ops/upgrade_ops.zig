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
//!    the old `engine` with them. Leaving it deletes the copy.
//!
//! Between 4 and 5 the agent may fix what the report names, in the copy, and
//! play it again (`again`) without starting over. The playing runs on a
//! thread of its own; every door asks `report` how far it is. Nothing here
//! starts an agent's turn.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const upgrade = @import("../project/upgrade.zig");
const migrate = @import("../project/upgrade_migrate.zig");
const files_mod = @import("../project/upgrade_files.zig");
const manifest_mod = @import("../project/manifest.zig");
const engine_store = @import("../package/engine_store.zig");
const engine_start = @import("../package/engine_store_start.zig");
const runtimes = @import("../package/runtimes.zig");
const engine_versions_ops = @import("engine_versions_ops.zig");
const checkpoint_ops = @import("checkpoint_ops.zig");
const answer_budget = @import("../mcp/answer_budget.zig");
const blocking_io = @import("../util/blocking_io.zig");
const git = @import("../history/git.zig");
const history_mod = @import("../history/history.zig");
const merge = @import("../history/merge.zig");
pub const play = @import("upgrade_ops_play.zig");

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
    /// This zigame's program; null asks the system.
    own_program: ?[]const u8 = null,
    /// The chain the copy is brought forward by.
    migrations: []const migrate.Migration = &migrate.chain,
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
/// Where a difference's words and name are cut in that answer: a project's
/// own test can fail with a message of any length.
const what_chars = 300;
const name_chars = 160;

/// The try folder's files.
pub const state_file = "state.json";
pub const report_file = "report.json";
const record_file = "record.json";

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
    return switch (request.action) {
        .start => start(session, host, arena, folder, request.to),
        .again => again(session, host, arena, folder),
        .report => report(host, arena, folder, request.detail),
        .take => take(session, host, arena, folder),
        .leave => leave(session, host, arena, folder),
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
    const old = session.project.manifest().engine;
    const ours = session.engine_versions_host.ours;
    const to = wanted orelse ours;
    if (old.len == 0) return refused("project.json names no engine version to upgrade from");
    if (std.SemanticVersion.parse(to)) |_| {} else |_| return refused("that is not a version: give one such as 1.1.0");
    switch (engine_store.versionOrder(to, old)) {
        .eq => return refused(try std.fmt.allocPrint(arena, "the project is already on zigame {s}", .{old})),
        .lt => return refused(try std.fmt.allocPrint(arena, "zigame {s} is older than the project's {s}: an upgrade never goes back (Undo of an upgrade does)", .{ to, old })),
        .gt => {},
    }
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
        .migrations = host.migrations,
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
        .migrations = host.migrations,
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

fn leave(session: *Session, host: *Host, arena: Allocator, folder: []const u8) api.Error!Answer {
    const was_running = running(host);
    host.deinit();
    const there = readState(arena, session.io, folder) != null or was_running;
    files_mod.removeTree(session.io, folder);
    if (!there) return .{ .state = "none", .note = "no upgrade of this project was being tried" };
    return .{ .state = "left", .note = "the copy is deleted; the project is as it was" };
}

/// **Take it**: the copy's changes, written into the project as one
/// checkpoint. Refused when a file the upgrade changes was changed in the
/// project since the copy was made.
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
    const changes = try files_mod.changes(arena, state.files, copied);
    if (changes.len == 0) return refused("the copy changes nothing in the project");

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

    var runner: git.Runner = .{ .io = io, .root = root };
    const head = runner.probe(arena, &.{ "rev-parse", "--verify", "HEAD" }) catch return error.GitFailed;
    if (head == null) return refused("the project has no checkpoint history, so an upgrade could not be undone: make a checkpoint first");
    var paths: std.ArrayList([]const u8) = .empty;
    for (changes) |change| try paths.append(arena, change.path);
    try saveFirst(arena, &runner, paths.items, state.from, state.to);

    const scene = session.scene_path;
    const scene_changed = if (scene) |open| contains(paths.items, open) else false;
    if (scene_changed) if (session.watcher) |watcher| watcher.expectWrite(scene.?) catch {};
    var written: std.ArrayList([]const u8) = .empty;
    var removed: std.ArrayList([]const u8) = .empty;
    for (changes) |change| {
        const native = try files_mod.nativePath(arena, change.path);
        const target = try std.fs.path.join(arena, &.{ root, native });
        if (change.how == .removed) {
            Dir.cwd().deleteFile(io, target) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return error.IoFailed,
            };
            try removed.append(arena, change.path);
            continue;
        }
        const source = try std.fs.path.join(arena, &.{ copy, native });
        const bytes = Dir.cwd().readFileAlloc(io, source, arena, .unlimited) catch return error.IoFailed;
        if (std.mem.eql(u8, change.path, manifest_mod.file_name)) {
            // Through the project, so the watcher does not apply it twice.
            session.project.replaceManifest(bytes) catch return error.IoFailed;
        } else {
            if (std.fs.path.dirname(target)) |parent| Dir.cwd().createDirPath(io, parent) catch return error.IoFailed;
            engine_store.writeWhole(arena, io, target, bytes) catch return error.IoFailed;
        }
        try written.append(arena, change.path);
    }
    if (scene_changed) if (session.watcher) |watcher| watcher.confirmWrite(scene.?) catch {};

    const subject = try std.fmt.allocPrint(arena, "{s}{s} → {s}", .{ history_mod.prefix.upgrade, state.from, state.to });
    const body = try std.fmt.allocPrint(arena, "Tried on a copy first: {d} difference{s}{s}.", .{
        found.real(), if (found.real() == 1) "" else "s", if (found.one_sided) ", the new side alone" else "",
    });
    const commit = try commitOnly(arena, &runner, folder, written.items, removed.items, paths.items, subject, body);
    if (scene_changed) session.reloadScene() catch {};
    session.noteHistoryChanged();
    files_mod.removeTree(io, folder);
    log.info("upgrade: took {s} → {s} as {s} ({d} files)", .{ state.from, state.to, commit[0..@min(commit.len, 7)], paths.items.len });
    return .{
        .state = "taken",
        .note = try std.fmt.allocPrint(arena, "the project runs on zigame {s} now, as one checkpoint; Undo brings back {s}", .{ state.to, state.from }),
        .from = state.from,
        .to = state.to,
        .checkpoint = commit,
    };
}

/// The project's unsaved changes to `paths` made a checkpoint of their own
/// first, so the upgrade's holds only the upgrade and Undo of it leaves them.
fn saveFirst(arena: Allocator, runner: *git.Runner, paths: []const []const u8, old: []const u8, new: []const u8) api.Error!void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ git.only_look, "status", "--porcelain", "-z", "--untracked-files=all", "--" });
    for (paths) |path| try argv.append(arena, try literal(arena, path));
    const status = runner.run(arena, argv.items) catch return error.GitFailed;
    if (!status.ok) return error.GitFailed;
    if (std.mem.trim(u8, status.stdout, "\x00 \n").len == 0) return;
    var add: std.ArrayList([]const u8) = .empty;
    try add.appendSlice(arena, &.{ "add", "-A", "--" });
    for (paths) |path| try add.append(arena, try literal(arena, path));
    const added = runner.run(arena, add.items) catch return error.GitFailed;
    if (!added.ok) return error.GitFailed;
    var commit: std.ArrayList([]const u8) = .empty;
    const subject = try std.fmt.allocPrint(arena, "{s}saved before upgrading {s} → {s}", .{ history_mod.prefix.direct_edit, old, new });
    try commit.appendSlice(arena, &.{ "commit", "-q", "--no-verify", "-m", subject, "--" });
    for (paths) |path| try commit.append(arena, try literal(arena, path));
    const committed = runner.run(arena, commit.items) catch return error.GitFailed;
    if (!committed.ok) {
        log.warn("upgrade: saving first failed: {s}", .{committed.trimmedErr()});
        return error.GitFailed;
    }
}

/// Stage `written` and `removed` and commit only `paths`, whatever else the
/// project has unsaved. The commit's sha, in `arena`.
fn commitOnly(arena: Allocator, runner: *git.Runner, folder: []const u8, written: []const []const u8, removed: []const []const u8, paths: []const []const u8, subject: []const u8, body: []const u8) api.Error![]const u8 {
    if (written.len > 0) {
        var add: std.ArrayList([]const u8) = .empty;
        try add.appendSlice(arena, &.{ "add", "--" });
        for (written) |path| try add.append(arena, try literal(arena, path));
        const added = runner.run(arena, add.items) catch return error.GitFailed;
        if (!added.ok) return error.GitFailed;
    }
    if (removed.len > 0) {
        var rm: std.ArrayList([]const u8) = .empty;
        try rm.appendSlice(arena, &.{ "rm", "-q", "--cached", "--ignore-unmatch", "--" });
        for (removed) |path| try rm.append(arena, try literal(arena, path));
        const gone = runner.run(arena, rm.items) catch return error.GitFailed;
        if (!gone.ok) return error.GitFailed;
    }
    // The paths go through a file, so a thousand of them are no command line
    // Windows refuses.
    var list: std.Io.Writer.Allocating = .init(arena);
    for (paths) |path| list.writer.print("{s}{s}\x00", .{ merge.literal_magic, path }) catch return error.OutOfMemory;
    const list_path = try std.fs.path.join(arena, &.{ folder, "paths" });
    engine_store.writeWhole(arena, runner.io, list_path, list.written()) catch return error.IoFailed;
    const committed = runner.run(arena, &.{ "commit", "-q", "--no-verify", "-m", subject, "-m", body, "--pathspec-from-file", list_path, "--pathspec-file-nul" }) catch return error.GitFailed;
    if (!committed.ok) {
        log.warn("upgrade: the checkpoint failed: {s}", .{committed.trimmedErr()});
        return error.GitFailed;
    }
    return runner.output(arena, &.{ "rev-parse", "HEAD" }) catch error.GitFailed;
}

fn literal(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}{s}", .{ merge.literal_magic, path });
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
        migrations: []const migrate.Migration,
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
                failed.failure = std.fmt.allocPrint(arena, "the try stopped: {s}", .{@errorName(err)}) catch "the try stopped";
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
        const path = try std.fs.path.join(arena, &.{ out, record_file });
        try engine_store.writeWhole(arena, io, path, try upgrade.recordJson(arena, record));
        return record;
    }

    /// The old engine's program, or why there is none.
    fn oldEngine(self: *Job, arena: Allocator, io: std.Io) !union(enum) { ready: []const u8, missing: []const u8 } {
        var store = self.options.store;
        store.allocator = arena;
        store.io = io;
        const version = self.options.from;
        return switch (try store.locate(arena, self.options.project, version)) {
            .ready => |engine| .{ .ready = engine.path },
            .missing => |release| .{ .missing = try std.fmt.allocPrint(arena, "zigame {s} is not on this computer: `zigame engine fetch {s}` gets it ({d} MB), then play the try again{s}", .{
                release.version, release.version, engine_versions_ops.megabytes(if (release.entry) |entry| entry.size else 0), try whyThat(arena, version, release.version),
            }) },
            .damaged => |found| .{ .missing = try std.fmt.allocPrint(arena, "the zigame {s} on this computer is not the one released: `zigame engine fetch {s}` replaces it, then play the try again{s}", .{
                found.release.version, found.release.version, try whyThat(arena, version, found.release.version),
            }) },
            .no_build => .{ .missing = try std.fmt.allocPrint(arena, "zigame {s} has no program for this computer", .{version}) },
            .unknown => .{ .missing = try std.fmt.allocPrint(arena, "no zigame {s} was released, as far as this zigame knows", .{version}) },
        };
    }

    /// Why `runs_on` plays a project that names `named`; "" when it is that one.
    fn whyThat(arena: Allocator, named: []const u8, runs_on: []const u8) Allocator.Error![]const u8 {
        const text = try engine_start.standInNote(arena, named, runs_on) orelse return "";
        return std.fmt.allocPrint(arena, ". {s}", .{text[0 .. text.len - 1]});
    }

    fn tryIt(self: *Job, arena: Allocator, io: std.Io) anyerror!void {
        const options = self.options;
        files_mod.removeTree(io, options.folder);
        try Dir.cwd().createDirPath(io, options.folder);
        const copy = try copyPath(arena, options.folder);
        var state: State = .{ .project = options.project, .from = options.from, .to = options.to };
        state.files = try files_mod.copyTree(arena, io, options.project, copy);
        try writeJson(arena, io, options.folder, state_file, state);

        self.enter(.old_engine);
        var old: ?upgrade.Record = null;
        switch (try self.oldEngine(arena, io)) {
            .ready => |program| old = try self.side(arena, io, program, options.from, copy, "old"),
            .missing => |reason| state.one_sided_reason = reason,
        }
        if (self.cancelled.load(.acquire)) return error.Cancelled;

        self.enter(.bringing_forward);
        state.steps = try migrate.bringForward(arena, io, copy, options.from, options.road, options.migrations);
        state.migrated = try files_mod.files(arena, io, copy);
        try writeJson(arena, io, options.folder, state_file, state);

        self.enter(.new_engine);
        const new = try self.side(arena, io, options.new_program, options.to, copy, "new");
        if (self.cancelled.load(.acquire)) return error.Cancelled;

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
            _ = try files_mod.copyTree(arena, io, options.project, before);
            defer files_mod.removeTree(io, before);
            old = try self.side(arena, io, program, options.from, before, "old");
            state.one_sided_reason = "";
        }
        if (self.cancelled.load(.acquire)) return error.Cancelled;

        self.enter(.new_engine);
        const new = try self.side(arena, io, options.new_program, options.to, copy, "new");
        if (self.cancelled.load(.acquire)) return error.Cancelled;

        self.enter(.comparing);
        const fixed = try files_mod.changes(arena, state.migrated, try files_mod.files(arena, io, copy));
        try self.compareAndWrite(arena, io, state, old, new, fixed);
    }

    fn compareAndWrite(self: *Job, arena: Allocator, io: std.Io, state: State, old: ?upgrade.Record, new: upgrade.Record, fixed: []const upgrade.Change) !void {
        const found = try upgrade.compare(arena, io, state.from, old, new, .{
            .one_sided_reason = state.one_sided_reason,
            .steps = state.steps,
            .fixed = fixed,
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
