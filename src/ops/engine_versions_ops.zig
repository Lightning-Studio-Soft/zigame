//! **The zigame versions kept side by side, as ops** (docs/PACKAGING.md →
//! "Engines kept side by side"): `zigame engine ls|fetch`, the agent's
//! `list_engines` and `fetch_engine`, and the editor's card all ask here. What
//! is believed and what is on disk is `package/engine_store.zig`'s.
//!
//! Listing reads two folders and asks nobody. A fetch is a download a person
//! asked for: the CLI's command, a click, or the agent's tool after its
//! approval card, which asks every time (`project/permissions.zig` →
//! `asked_every_time`). The tool's download runs off the frame and
//! `list_engines` says how far it is.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const update = @import("../package/update.zig");
const engine_store = @import("../package/engine_store.zig");
const engine_job = @import("../package/engine_store_job.zig");
const engine_start = @import("../package/engine_store_start.zig");
const engine_keep = @import("../package/engine_store_keep.zig");
const shell_word = @import("../util/shell_word.zig");
const version = @import("../version.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Store = engine_store.Store;

/// The Session's side: the seam a test fills, and the download under way.
pub const Host = struct {
    /// Null is the person's own store.
    store: ?Store = null,
    /// Null is the real network — and, in a test build, none at all.
    fetcher: ?update.Fetcher = null,
    now_seconds: ?i64 = null,
    /// The version this zigame is; a test may be another.
    ours: []const u8 = version.engine,
    /// Whether it is a release; a development build opens everything itself.
    released: bool = engine_start.released,
    job: ?*engine_job.Job = null,

    pub fn deinit(self: *Host) void {
        if (self.job) |job| job.destroy();
        self.job = null;
    }
};

/// How an engine of some version stands on this machine.
pub const State = enum {
    /// The one answering.
    running,
    /// In the person's store or the project.
    kept,
    /// Released, and not on this machine.
    not_here,
    /// Released, with no program for this computer.
    no_build,
};

pub const Row = struct {
    version: []const u8,
    state: State,
    /// Its size: on disk when kept, else the download's. 0 when not known.
    bytes: u64 = 0,
    /// Kept in the project's own `.zigame/engine/` too.
    in_project: bool = false,
};

/// What every door shows.
pub const Report = struct {
    running: []const u8,
    /// The version the project names; null with no project.
    project: ?[]const u8 = null,
    /// The version it runs on, when that one stands in for the one it names.
    stand_in: ?[]const u8 = null,
    /// The newest fix on the project's line, when one is known.
    patch: ?[]const u8 = null,
    engines: []const Row,
    /// The person's store; null when this machine names none.
    folder: ?[]const u8 = null,
    fetching: ?Fetching = null,
};

/// The download under way, or how the last one ended.
pub const Fetching = struct {
    version: []const u8,
    /// `downloading`, or the outcome's name.
    state: []const u8,
    received: u64 = 0,
    total: u64 = 0,
};

pub const Project = struct {
    root: []const u8,
    /// `project.json` → `engine`.
    engine: []const u8,
};

/// The versions known here and where they are. Reads two folders and the
/// release list kept with them; hashes nothing and fetches nothing.
pub fn report(arena: Allocator, store: *const Store, ours: []const u8, project: ?Project) Allocator.Error!Report {
    var rows: std.ArrayList(Row) = .empty;
    for (try store.releases(arena)) |release| {
        // One another release stands in for is never fetched.
        if (!std.mem.eql(u8, (try store.release(arena, release.version)).?.version, release.version)) continue;
        try rows.append(arena, .{
            .version = release.version,
            .state = if (release.entry == null) .no_build else .not_here,
            .bytes = if (release.entry) |entry| entry.size else 0,
        });
    }
    for (try store.kept(arena, if (project) |open| open.root else null)) |kept| {
        const row = try rowOf(arena, &rows, kept.version);
        row.state = .kept;
        row.bytes = kept.bytes;
        if (kept.where == .project) row.in_project = true;
    }
    (try rowOf(arena, &rows, ours)).state = .running;
    std.mem.sort(Row, rows.items, {}, struct {
        fn older(_: void, left: Row, right: Row) bool {
            return engine_store.versionOrder(left.version, right.version) == .lt;
        }
    }.older);
    const runs_on = if (project) |open| (if (try store.release(arena, open.engine)) |release| release.version else open.engine) else "";
    const patch = if (project != null) try store.patchFor(arena, runs_on) else null;
    return .{
        .running = ours,
        .project = if (project) |open| open.engine else null,
        .stand_in = if (project) |open| (if (std.mem.eql(u8, open.engine, runs_on)) null else runs_on) else null,
        .patch = if (patch) |found| found.version else null,
        .engines = rows.items,
        .folder = store.dir,
    };
}

fn rowOf(arena: Allocator, rows: *std.ArrayList(Row), name: []const u8) Allocator.Error!*Row {
    for (rows.items) |*row| if (std.mem.eql(u8, row.version, name)) return row;
    try rows.append(arena, .{ .version = name, .state = .not_here });
    return &rows.items[rows.items.len - 1];
}

/// The words `zigame engine ls` prints.
pub fn writeReport(out: *std.Io.Writer, found: Report) std.Io.Writer.Error!void {
    if (found.project) |named| {
        if (found.stand_in) |other|
            try out.print("this project names zigame {s} and runs on {s} here: the same version, built to start on every computer\n", .{ named, other })
        else
            try out.print("this project runs on zigame {s}\n", .{named});
    }
    for (found.engines) |row| {
        try out.print("  {s}  ", .{row.version});
        switch (row.state) {
            .running => try out.writeAll("this zigame"),
            .kept => try out.print("on this machine, {d} MB{s}", .{ megabytes(row.bytes), if (row.in_project) ", kept with the project" else "" }),
            .not_here => try out.print("not here (zigame engine fetch {f}: {d} MB)", .{ shell_word.of(row.version), megabytes(row.bytes) }),
            .no_build => try out.writeAll("has no program for this computer"),
        }
        try out.writeByte('\n');
    }
    if (found.stand_in) |other| if (stateOf(found, other) == .not_here and stateOf(found, found.project.?) == .kept)
        try out.print("until {s} is here, the {s} on this machine opens it if this computer can start it\n", .{ other, found.project.? });
    if (found.patch) |patch| try out.print("zigame {s} fixes {s}. Nothing takes it by itself: to use it, set \"engine\" to \"{s}\" in project.json\n", .{ patch, found.project.?, patch });
    if (found.folder) |folder| try out.print("kept in {s}; nothing there is ever deleted by zigame\n", .{folder});
}

fn stateOf(found: Report, name: []const u8) ?State {
    for (found.engines) |row| if (std.mem.eql(u8, row.version, name)) return row.state;
    return null;
}

/// What the editor says when an older project opened in this zigame after all,
/// in `buffer`: a development build, a version nobody released, or the
/// person's own choice this time. Null for a project of this version or a
/// newer one, and when the session has nothing to say.
pub fn openingNote(session: *Session, buffer: []u8) ?[]const u8 {
    var arena_state: std.heap.ArenaAllocator = .init(session.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const named = session.project.manifest().engine;
    const ours = session.engine_versions_host.ours;
    const version_named = std.SemanticVersion.parse(named) catch return null;
    if (version_named.order(std.SemanticVersion.parse(ours) catch return null) != .lt) return null;
    const store = storeOf(session, arena);
    const release = store.release(arena, named) catch return null;
    const reason: engine_start.Reason = if (!session.engine_versions_host.released) .development else if (release) |known|
        (if (known.entry == null) .no_build else .asked)
    else
        .never_released;
    if (reason == .asked) return std.fmt.bufPrint(buffer, "opened in zigame {s} this time: this project runs on zigame {s}", .{ ours, named }) catch null;
    return engine_start.note(.{ .reason = reason, .named = named }, ours, buffer);
}

/// Whole megabytes, at least one.
pub fn megabytes(bytes: u64) u64 {
    return @max(1, (bytes + 500_000) / 1_000_000);
}

/// Caller frees.
pub fn reportJson(allocator: Allocator, found: anytype) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(allocator, found, .{ .emit_null_optional_fields = false });
}

// ─── The Session's ops ───────────────────────────────────────────────────────

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// The store the Session asks: the test's, else the person's.
pub fn storeOf(session: *Session, arena: Allocator) Store {
    return session.engine_versions_host.store orelse .{
        .allocator = session.allocator,
        .io = session.io,
        .dir = engine_store.personDir(arena),
    };
}

/// The zigame that a file or a project needs.
pub const Needed = union(enum) {
    /// It is on this machine, and was checked just now.
    ready: engine_store.Engine,
    /// Why there is none to start, with the command that gets one when there
    /// is one to get.
    away: []const u8,
};

/// **Where zigame `version` is on this machine, or what gets it.** Fetches
/// nothing. Lives in `arena`.
pub fn needed(arena: Allocator, store: *const Store, project_root: ?[]const u8, wanted: []const u8) Allocator.Error!Needed {
    return switch (try store.locate(arena, project_root, wanted)) {
        .ready => |engine| .{ .ready = engine },
        .missing => |release| .{ .away = try std.fmt.allocPrint(arena, "zigame {s}{s} is not on this computer: `zigame engine fetch {f}` gets it ({d} MB)", .{
            release.version, try inPlaceOf(arena, wanted, release.version), shell_word.of(release.version), megabytes(if (release.entry) |entry| entry.size else 0),
        }) },
        .damaged => |found| .{ .away = try std.fmt.allocPrint(arena, "the copy of zigame {s}{s} on this computer is not the one released: `zigame engine fetch {f}` replaces it", .{
            found.release.version, try inPlaceOf(arena, wanted, found.release.version), shell_word.of(found.release.version),
        }) },
        .no_build => .{ .away = try std.fmt.allocPrint(arena, "zigame {s} has no program for this computer", .{wanted}) },
        // Its list may be older than the release: a fetch reads it anew.
        .unknown => .{ .away = try std.fmt.allocPrint(arena, "no zigame {s} was released, as far as this zigame knows (`zigame engine fetch {f}` looks for it in the list of releases)", .{ wanted, shell_word.ofProject(wanted, "<version>") }) },
    };
}

/// Why `started` is started where `wanted` was asked for, as words after its
/// name (`Store.stand_ins`); "" when it is that one.
pub fn inPlaceOf(arena: Allocator, wanted: []const u8, started: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, wanted, started)) return "";
    return std.fmt.allocPrint(arena, " (the same version as {s}, built for every computer)", .{wanted});
}

/// `list_engines` (the vtable entry): JSON, caller frees.
pub fn opListEngines(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const session = from(ctx);
    const host = &session.engine_versions_host;
    var arena_state: std.heap.ArenaAllocator = .init(session.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const store = storeOf(session, arena);
    var found = try report(arena, &store, host.ours, .{ .root = session.project.root, .engine = session.project.manifest().engine });
    if (host.job) |job| {
        const progress = job.watch.progress();
        found.fetching = .{
            .version = job.version.slice(),
            .state = if (job.outcome()) |outcome| @tagName(outcome) else "downloading",
            .received = progress.received,
            .total = if (progress.total == 0) job.bytes else progress.total,
        };
    }
    return reportJson(allocator, found);
}

/// What `fetch_engine` answers.
const FetchAnswer = struct {
    started: bool,
    version: []const u8,
    bytes: u64 = 0,
    note: []const u8,
};

/// `fetch_engine` (the vtable entry), after the person's yes: starts the
/// download and answers at once. JSON, caller frees.
pub fn opFetchEngine(ctx: *anyopaque, allocator: Allocator, wanted: []const u8) api.Error![]u8 {
    const session = from(ctx);
    const host = &session.engine_versions_host;
    var arena_state: std.heap.ArenaAllocator = .init(session.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const answer = try startFetch(session, host, arena, wanted);
    return reportJson(allocator, answer);
}

fn startFetch(session: *Session, host: *Host, arena: Allocator, wanted: []const u8) api.Error!FetchAnswer {
    var answer: FetchAnswer = .{ .started = false, .version = wanted, .note = "" };
    if (comptime !engine_job.possible) {
        answer.note = "this host cannot keep engines";
        return answer;
    }
    const store = storeOf(session, arena);
    if (try store.release(arena, wanted)) |release| {
        answer.version = release.version;
        answer.bytes = if (release.entry) |entry| entry.size else 0;
    }
    // Which version comes, and why another than the one asked for.
    const why = if (try engine_start.standInNote(arena, wanted, answer.version)) |text| try std.fmt.allocPrint(arena, "{s} ", .{text}) else "";
    if (std.mem.eql(u8, answer.version, host.ours)) {
        answer.note = try std.fmt.allocPrint(arena, "{s}that is the zigame running now", .{why});
        return answer;
    }
    if (host.job) |job| {
        if (job.outcome() == null) {
            answer.note = try std.fmt.allocPrint(arena, "zigame {s} is still downloading: list_engines says how far it is", .{job.version.slice()});
            return answer;
        }
        job.destroy();
        host.job = null;
    }
    switch (try store.locate(arena, null, wanted)) {
        .ready => |engine| {
            answer.version = engine.version;
            answer.bytes = engine.bytes;
            answer.note = engine_store.Outcome.already.describe();
            return answer;
        },
        .no_build => {
            answer.note = engine_store.Outcome.no_build.describe();
            return answer;
        },
        .missing, .damaged, .unknown => {},
    }
    host.job = engine_job.Job.start(session.allocator, store, .{
        .version = answer.version,
        .bytes = answer.bytes,
        .fetcher = host.fetcher,
        .now_seconds = host.now_seconds,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotStarted => {
            answer.note = "the download could not be started";
            return answer;
        },
    };
    answer.started = true;
    answer.note = try std.fmt.allocPrint(arena, "{s}downloading; list_engines says when it is here. It is checked against what its release published before it is kept", .{why});
    return answer;
}

/// What `keep_engine` answers.
pub const KeepAnswer = struct {
    kept: bool,
    version: []const u8,
    /// What it takes in the project's folder, or would take.
    bytes: u64,
    /// Where, from the project's root; "" when nothing is there.
    folder: []const u8 = "",
    note: []const u8,
};

fn keepAnswer(arena: Allocator, done: engine_keep.Kept) Allocator.Error!KeepAnswer {
    const why = try engine_start.standInNote(arena, done.named, done.version);
    return .{
        .kept = done.outcome.ok(),
        .version = done.version,
        .bytes = done.bytes,
        .folder = if (done.outcome.ok()) engine_store.project_dir else "",
        .note = if (why) |text| try std.fmt.allocPrint(arena, "{s}. {s}", .{ done.outcome.describe(), text }) else done.outcome.describe(),
    };
}

/// `keep_engine` (the vtable entry), after the person's yes. JSON, caller frees.
pub fn opKeepEngine(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const session = from(ctx);
    var arena_state: std.heap.ArenaAllocator = .init(session.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const store = storeOf(session, arena);
    return reportJson(allocator, try keepAnswer(arena, try engine_keep.keep(&store, arena, session.project.root)));
}

test {
    _ = @import("engine_versions_ops_tests.zig");
}
