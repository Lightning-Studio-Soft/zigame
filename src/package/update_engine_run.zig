//! **zigame's own update at the edges of an editor session**
//! (docs/PACKAGING.md → "zigame updates itself").
//!
//! `zigame`'s editor command calls `Edge.begin` before the window opens and
//! `Edge.end` after it closed. Between the two the editor holds a shared lock
//! on the install's `in-use.lock`, so a swap never happens while any editor of
//! the install runs. Whoever changes who holds it takes `gate.lock` first, so
//! an editor's start never finds it between two owners and never runs
//! without it:
//!
//! - **begin**: alone (the lock taken exclusively), finish or put back a swap a
//!   crash cut short, put a waiting update in place and start the new program
//!   instead (`relaunch`, which counts that start first), or hand an MSI
//!   install's update to the helper. A version on trial counts this start; the
//!   third start of one that never lasted goes back by itself. Then it keeps
//!   the lock shared, and marks itself open in `editors/` (`othersOpen`
//!   reads the marks and never lets go of the lock to look).
//! - **end**: a clean close ends the trial; **Update and restart** (`restart`)
//!   lets go of the lock, puts the update in place and starts the program
//!   again on the same project, and nothing else from the first command line
//!   (a `--say` turn is never sent twice).
//!
//! The editor reads `Edge.current` to offer the update; a test editor has none.
const std = @import("std");
const builtin = @import("builtin");
const engine = @import("update_engine.zig");
const swap = @import("update_engine_swap.zig");
const msi = @import("update_engine_msi.zig");
const update = @import("update.zig");
const engine_release = @import("engine_release.zig");
const version_mod = @import("../version.zig");

const Allocator = std.mem.Allocator;
const Install = engine.Install;
const log = @import("../util/log.zig").scoped(.update);

/// Set by the editor's **Update and restart** (and Go back): `end` acts on it.
pub const restart = struct {
    var requested: std.atomic.Value(bool) = .init(false);

    pub fn request() void {
        requested.store(true, .release);
    }

    pub fn isRequested() bool {
        return requested.load(.acquire);
    }

    /// No restart asked for (a test's starting point).
    pub fn clear() void {
        requested.store(false, .release);
    }
};

/// What `begin` decided.
pub const Before = enum {
    /// Open the editor.
    run,
    /// A new program is in place (or the old one again): start it instead, and
    /// exit.
    relaunch,
    /// An MSI install's helper was started: exit so it can install.
    handoff,
};

pub const Edge = struct {
    allocator: Allocator,
    io: std.Io,
    /// This copy's install, or why it has none.
    found: engine.Found,
    /// The shared in-use lock held while the editor runs.
    lock: ?std.Io.File = null,
    /// This editor's mark in `editors/`, held exclusively while it runs.
    mark: ?std.Io.File = null,
    mark_name: [mark_name_len]u8 = undefined,
    /// What the editor says once at start: an update put in place, or a
    /// version that went back by itself.
    started: swap.Result = .{ .outcome = .nothing },
    /// When the window opened (monotonic seconds); a start that lasts
    /// `swap.trial_seconds` ends the version's trial (`confirmIfLasted`).
    opened_at: ?i64 = null,
    /// The trial was ended in this run.
    confirmed: bool = false,
    /// The version this program is.
    current_version: []const u8 = version_mod.engine,
    /// The key a staged list must be signed with.
    public_key: []const u8 = engine.public_key,
    /// macOS: what an app must pass before it is swapped in; null is the real
    /// `codesign` and Gatekeeper.
    app_check: ?engine.AppCheck = null,
    /// The swap that started this program counted this start already
    /// (`engine.launch_env`).
    launch_counted: bool = false,
    /// The project the editor has open: what **Update and restart** opens
    /// again (nothing else of the command line).
    project_dir: ?[]const u8 = null,
    /// The process's environment, which a program started again inherits;
    /// null in a test.
    environ: ?*const std.process.Environ.Map = null,

    /// The editor's copy, while it runs; null in a test editor.
    pub var current: ?*Edge = null;

    pub fn install(self: *Edge) ?*const Install {
        return switch (self.found) {
            .install => |*found| found,
            .none => null,
        };
    }

    /// Detect this copy and do what waits before the window opens.
    pub fn begin(self: *Edge) Before {
        const install_ptr = self.install() orelse return .run;
        const io = self.io;
        const allocator = self.allocator;
        // A swap under way holds the gate: wait for it rather than open
        // without the in-use lock.
        var gate = engine.waitLock(allocator, io, install_ptr.work, engine.gate_lock_name, .exclusive) catch |err| {
            log.warn("the update's work folder is not usable ({s}): this start does not update", .{@errorName(err)});
            self.opened_at = monotonicSeconds(io);
            return .run;
        };
        defer gate.close(io);
        if (self.alone(install_ptr)) |before| return before;
        // Under the gate no one holds the lock exclusively: from here every
        // editor of the install shares it.
        self.lock = engine.waitLock(allocator, io, install_ptr.work, engine.in_use_lock_name, .shared) catch null;
        if (self.lock != null) self.markOpen(install_ptr);
        self.opened_at = monotonicSeconds(io);
        return .run;
    }

    /// Under the gate: drop the marks of editors that ended without
    /// removing theirs, and add this one's.
    fn markOpen(self: *Edge, install_ptr: *const Install) void {
        const io = self.io;
        const allocator = self.allocator;
        const folder = install_ptr.workPath(allocator, engine.editors_dir_name) catch return;
        defer allocator.free(folder);
        engine.ensurePrivate(io, folder) catch return;
        if (std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true })) |opened| {
            var dir = opened;
            defer dir.close(io);
            var entries = dir.iterate();
            while (entries.next(io) catch null) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, mark_suffix)) continue;
                var stale = (engine.takeLock(allocator, io, folder, entry.name, .exclusive) catch continue) orelse continue;
                stale.close(io);
                dir.deleteFile(io, entry.name) catch {};
            }
        } else |_| {}
        var random: [mark_random_bytes]u8 = undefined;
        io.random(&random);
        _ = std.fmt.bufPrint(&self.mark_name, "{s}" ++ mark_suffix, .{std.fmt.bytesToHex(random, .lower)}) catch return;
        self.mark = engine.waitLock(allocator, io, folder, &self.mark_name, .exclusive) catch null;
    }

    /// `begin`'s part with the in-use lock exclusively, when no other editor
    /// holds it: what waits, and the trial. Non-null: start another program
    /// instead of opening the window.
    fn alone(self: *Edge, install_ptr: *const Install) ?Before {
        const io = self.io;
        const allocator = self.allocator;
        var exclusive = (engine.takeLock(allocator, io, install_ptr.work, engine.in_use_lock_name, .exclusive) catch null) orelse return null;
        defer exclusive.close(io);
        const options: swap.Options = .{
            .allocator = allocator,
            .io = io,
            .install = install_ptr,
            .current_version = self.current_version,
            .lock_held = true,
            .public_key = self.public_key,
            .app_check = self.app_check,
        };
        const applied = swap.applyPending(options);
        self.started = applied;
        switch (applied.outcome) {
            .swapped, .went_back => return .relaunch,
            // The helper waits for this lock, let go when this process exits.
            .msi_handoff => if (handOverMsi(allocator, io, install_ptr, true, self.project_dir)) return .handoff,
            else => {},
        }
        switch (swap.noteStart(allocator, io, install_ptr, self.current_version, self.launch_counted)) {
            .normal, .on_trial => {},
            .go_back => {
                const back = swap.goBackAfterFailedStarts(options);
                self.started = back;
                switch (back.outcome) {
                    .went_back => return .relaunch,
                    .msi_handoff => if (handOverMsi(allocator, io, install_ptr, true, self.project_dir)) return .handoff,
                    else => {},
                }
            },
        }
        return null;
    }

    /// Once a frame: a start that lasted `swap.trial_seconds` ends the
    /// version's trial (a crash after that is not the update's).
    pub fn confirmIfLasted(self: *Edge) void {
        if (self.confirmed) return;
        const opened = self.opened_at orelse return;
        if (monotonicSeconds(self.io) - opened < swap.trial_seconds) return;
        self.confirmed = true;
        const install_ptr = self.install() orelse return;
        swap.confirmStart(self.allocator, self.io, install_ptr, self.current_version);
    }

    /// Another editor of this install is open (the swap would wait for it):
    /// another editor's mark in `editors/` is held. This editor's own in-use
    /// lock is never let go to look.
    pub fn othersOpen(self: *Edge) bool {
        const install_ptr = self.install() orelse return false;
        const io = self.io;
        const allocator = self.allocator;
        const folder = install_ptr.workPath(allocator, engine.editors_dir_name) catch return true;
        defer allocator.free(folder);
        var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return false;
        defer dir.close(io);
        var entries = dir.iterate();
        while (entries.next(io) catch return true) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, mark_suffix)) continue;
            if (self.mark != null and std.mem.eql(u8, entry.name, &self.mark_name)) continue;
            var probe = (engine.takeLock(allocator, io, folder, entry.name, .exclusive) catch return true) orelse return true;
            probe.close(io);
        }
        return false;
    }

    /// Let go of the in-use lock and remove this editor's mark.
    pub fn close(self: *Edge) void {
        if (self.lock) |*held| held.close(self.io);
        self.lock = null;
        const mark = if (self.mark) |*held| held else return;
        mark.close(self.io);
        self.mark = null;
        const install_ptr = self.install() orelse return;
        const folder = install_ptr.workPath(self.allocator, engine.editors_dir_name) catch return;
        defer self.allocator.free(folder);
        var dir = std.Io.Dir.cwd().openDir(self.io, folder, .{}) catch return;
        defer dir.close(self.io);
        dir.deleteFile(self.io, &self.mark_name) catch {};
    }

    /// After the window closed: end the trial, and on **Update and restart**
    /// put the update in place and start again, on the project that was open
    /// and nothing else. Returns true when a new program was started (or a
    /// helper took over).
    pub fn end(self: *Edge) bool {
        const install_ptr = self.install() orelse return false;
        swap.confirmStart(self.allocator, self.io, install_ptr, self.current_version);
        if (!restart.isRequested()) return false;
        self.close();
        const applied = swap.applyPending(.{
            .allocator = self.allocator,
            .io = self.io,
            .install = install_ptr,
            .current_version = self.current_version,
            .public_key = self.public_key,
            .app_check = self.app_check,
        });
        log.info("Update and restart: {s}", .{applied.outcome.describe()});
        if (applied.outcome == .msi_handoff) return handOverMsi(self.allocator, self.io, install_ptr, true, self.project_dir);
        // Whatever happened, the person asked for zigame back.
        const in_place = switch (applied.outcome) {
            .swapped, .went_back => applied.version.slice(),
            else => "",
        };
        var argv_buffer: [2][]const u8 = .{ install_ptr.launch, self.project_dir orelse "" };
        const argv = if (self.project_dir != null) argv_buffer[0..2] else argv_buffer[0..1];
        return self.startCounted(install_ptr, argv, in_place);
    }

    /// Start the program `begin` put in place (or back) instead of opening
    /// the window, with this command line: nothing in it has acted yet.
    pub fn relaunch(self: *Edge, own_args: []const []const u8) bool {
        const install_ptr = self.install() orelse return false;
        return self.startCounted(install_ptr, own_args, self.started.version.slice());
    }

    /// Count the start of `version` (when one is on trial) and start it.
    fn startCounted(self: *Edge, install_ptr: *const Install, argv: []const []const u8, version: []const u8) bool {
        if (version.len > 0) swap.countLaunch(self.allocator, self.io, install_ptr, version);
        return startProgram(.{
            .allocator = self.allocator,
            .io = self.io,
            .program = install_ptr.launch,
            .argv = argv,
            .launch_version = version,
            .environ = self.environ,
        });
    }

    pub fn deinit(self: *Edge) void {
        self.close();
        self.found.deinit(self.allocator);
        if (current == self) current = null;
        self.* = undefined;
    }
};

const mark_suffix = ".lock";
const mark_random_bytes = 8;
const mark_name_len = mark_random_bytes * 2 + mark_suffix.len;

/// The editor command's edge: detect this copy (from the running program and
/// the environment).
pub fn edge(allocator: Allocator, io: std.Io, environ: *const std.process.Environ.Map) Edge {
    const found = engine.detectSelf(allocator, io, .ofProcess(environ)) catch Found{ .none = .other_layout };
    const counted = environ.get(engine.launch_env) orelse "";
    return .{
        .allocator = allocator,
        .io = io,
        .found = found,
        .environ = environ,
        .launch_counted = std.mem.eql(u8, counted, version_mod.engine),
    };
}

const Found = engine.Found;

fn monotonicSeconds(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toSeconds();
}

/// Copy this program to the helper's place and start it on the install
/// (`update finish-msi`); it waits for this process to exit.
fn handOverMsi(allocator: Allocator, io: std.Io, install: *const Install, start_after: bool, project_dir: ?[]const u8) bool {
    if (builtin.is_test) return false; // a test never starts a program
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = std.process.executablePath(io, &buffer) catch return false;
    const helper = msi.placeHelper(allocator, io, install, buffer[0..length]) catch |err| {
        log.err("the update helper could not be placed: {s}", .{@errorName(err)});
        return false;
    };
    defer allocator.free(helper);
    var argv: [6][]const u8 = undefined;
    return spawnDetached(.{ .allocator = allocator, .io = io, .program = helper, .argv = msi.helperArgv(&argv, helper, install, start_after, project_dir) });
}

/// What `startProgram` starts.
pub const Start = struct {
    allocator: Allocator,
    io: std.Io,
    /// Absolute.
    program: []const u8,
    /// The command line: its first item stands for the program.
    argv: []const []const u8,
    /// The version whose start the caller counted (`swap.countLaunch`); ""
    /// for none.
    launch_version: []const u8 = "",
    /// The environment the program inherits; null is this process's own.
    environ: ?*const std.process.Environ.Map = null,
};

/// Start `program` with the rest of `argv` (past its first item), not
/// waiting for it.
pub fn startProgram(start: Start) bool {
    if (!std.fs.path.isAbsolute(start.program)) return false;
    const all = start.allocator.alloc([]const u8, @max(start.argv.len, 1)) catch return false;
    defer start.allocator.free(all);
    all[0] = start.program;
    if (start.argv.len > 1) @memcpy(all[1..], start.argv[1..]);
    var spawn = start;
    spawn.argv = all;
    return spawnDetached(spawn);
}

/// A test's record of the programs it would have started.
pub const Recorder = struct {
    count: usize = 0,
    text: [2048]u8 = undefined,
    len: usize = 0,
    version: [32]u8 = undefined,
    version_len: usize = 0,

    /// The last command line, one item a line.
    pub fn argv(self: *const Recorder) []const u8 {
        return self.text[0..self.len];
    }

    /// The version the last start counted already ("" for none).
    pub fn launchVersion(self: *const Recorder) []const u8 {
        return self.version[0..self.version_len];
    }

    fn record(self: *Recorder, all: []const []const u8, launch_version: []const u8) void {
        self.count += 1;
        var writer: std.Io.Writer = .fixed(&self.text);
        for (all, 0..) |arg, index| {
            if (index > 0) writer.writeByte('\n') catch {};
            writer.writeAll(arg) catch {};
        }
        self.len = writer.end;
        const length = @min(launch_version.len, self.version.len);
        @memcpy(self.version[0..length], launch_version[0..length]);
        self.version_len = length;
    }
};

/// A test's recorder; a test never starts a program.
pub var recorder: ?*Recorder = null;

fn spawnDetached(start: Start) bool {
    if (builtin.is_test) {
        if (recorder) |into| into.record(start.argv, start.launch_version);
        return false;
    }
    // The program started says whether its start is counted already, and
    // never passes on what this process was told.
    var environ: ?std.process.Environ.Map = null;
    defer if (environ) |*map| map.deinit();
    if (start.environ) |inherited| {
        environ = inherited.clone(start.allocator) catch null;
        if (environ) |*map| {
            if (start.launch_version.len > 0) {
                map.put(engine.launch_env, start.launch_version) catch {};
            } else {
                _ = map.swapRemove(engine.launch_env);
            }
        }
    }
    _ = std.process.spawn(start.io, .{
        .argv = start.argv,
        .environ_map = if (environ) |*map| map else null,
        .create_no_window = builtin.os.tag == .windows,
    }) catch |err| {
        log.err("{s} could not be started: {s}", .{ start.argv[0], @errorName(err) });
        return false;
    };
    return true;
}

// ─── The command line's doors ────────────────────────────────────────────────

/// What `zigame update apply` and `rollback` need: the copy they run from,
/// the network (a fake in a test) and, for a test, the key and the list.
pub const CommandOptions = struct {
    allocator: Allocator,
    io: std.Io,
    found: *const Found,
    fetcher: ?update.Fetcher = null,
    public_key: []const u8 = engine.public_key,
    manifest_url: []const u8 = engine.latest_manifest_url,
    current_version: []const u8 = version_mod.engine,
    /// macOS: what a staged app must pass; null is `AppCheck.system`.
    app_check: ?engine.AppCheck = null,
};

/// `zigame update apply`: download, check and stage the newest zigame for
/// this install, and put it in place now when no editor of the install is
/// open (else at the next start). True when it ended well (newest already
/// is fine). The words go to `out`.
pub fn applyCommand(options: CommandOptions, out: *std.Io.Writer) !bool {
    const install = switch (options.found.*) {
        .install => |*found| found,
        .none => |why| {
            try out.print("zigame {s}: {s}. The newest is on {s}\n", .{ options.current_version, why.describe(), engine_release.latest_page });
            return false;
        },
    };
    const fetcher = options.fetcher orelse return error.NoNetwork;
    // The person asked: even the version gone back from is installed.
    const staged = engine.stage(.{
        .allocator = options.allocator,
        .io = options.io,
        .fetcher = fetcher,
        .install = install,
        .public_key = options.public_key,
        .current_version = options.current_version,
        .manifest_url = options.manifest_url,
        .app_check = options.app_check,
    });
    switch (staged.outcome) {
        .staged => {},
        .up_to_date => {
            try out.print("zigame {s} is the newest.\n", .{options.current_version});
            return true;
        },
        else => {
            try out.print("zigame was not updated: {s}.\n", .{staged.outcome.describe()});
            return false;
        },
    }
    try out.print("zigame {s} is downloaded and checked.\n", .{staged.version.slice()});
    return putInPlace(options, install, out);
}

/// `zigame update rollback`: put back the version the last update replaced
/// (kept on disk; nothing downloads).
pub fn rollbackCommand(options: CommandOptions, out: *std.Io.Writer) !bool {
    const install = switch (options.found.*) {
        .install => |*found| found,
        .none => |why| {
            try out.print("zigame {s}: {s}.\n", .{ options.current_version, why.describe() });
            return false;
        },
    };
    const previous = try swap.requestGoBack(options.allocator, options.io, install) orelse {
        try out.writeAll("No earlier zigame is kept here: Go back needs an update made by this zigame first.\n");
        return false;
    };
    try out.print("Going back to zigame {s}.\n", .{previous.slice()});
    return putInPlace(options, install, out);
}

/// The swap, now, when no editor of the install is open.
fn putInPlace(options: CommandOptions, install: *const Install, out: *std.Io.Writer) !bool {
    var locks = (swap.takeSwapLocks(options.allocator, options.io, install) catch null) orelse {
        try out.writeAll("A zigame editor of this install is open: it goes in when the editor starts next (or use Update and restart in it).\n");
        return true;
    };
    // An MSI install's helper waits for these locks: let go before it starts.
    var held = true;
    defer if (held) locks.release(options.io);
    const applied = swap.applyPending(.{
        .allocator = options.allocator,
        .io = options.io,
        .install = install,
        .current_version = options.current_version,
        .lock_held = true,
        .public_key = options.public_key,
        .app_check = options.app_check,
    });
    switch (applied.outcome) {
        .swapped, .went_back => {
            try out.print("zigame {s} is in place; zigame {s} is kept (`zigame update rollback` goes back to it).\n", .{ applied.version.slice(), applied.from.slice() });
            return true;
        },
        .msi_handoff => {
            locks.release(options.io);
            held = false;
            if (!handOverMsi(options.allocator, options.io, install, false, null)) {
                try out.writeAll("Windows Installer could not be started for the update; it is tried again at the editor's next start.\n");
                return false;
            }
            try out.writeAll("Windows Installer puts it in place once this command has exited (a minute at most).\n");
            return true;
        },
        else => {
            try out.print("It was not put in place: {s}.\n", .{applied.outcome.describe()});
            return false;
        },
    }
}

/// The real network for one update: the editor's own budget and user agent.
pub fn httpFetcher(http: *update.HttpFetcher, allocator: Allocator, io: std.Io) update.Fetcher {
    http.* = .{ .allocator = allocator, .io = io, .budget_ms = engine.budget_ms, .user_agent = engine.user_agent };
    return http.fetcher();
}

/// What `zigame update finish-msi` was given.
pub const FinishCommand = struct {
    allocator: Allocator,
    io: std.Io,
    /// The install folder.
    folder: []const u8,
    /// Start zigame again once done (an editor handed over).
    start_after: bool,
    /// The project that editor had open, opened again.
    project_dir: ?[]const u8 = null,
    environ: *const std.process.Environ.Map,
    /// Tests: a fake msiexec.
    runner: msi.Runner = msi.Runner.system,
    /// The key the kept list must be signed with.
    public_key: []const u8 = engine.public_key,
    /// Tests: give up waiting for the editors at once.
    wait_ms: u64 = msi.wait_ms,
};

/// `zigame update finish-msi <folder> [start [<project>]]`: the helper's
/// whole run.
pub fn finishMsi(command: FinishCommand) msi.Outcome {
    const allocator = command.allocator;
    const io = command.io;
    const program = std.fs.path.join(allocator, &.{ command.folder, "zigame.exe" }) catch return .failed;
    defer allocator.free(program);
    var found = engine.detect(allocator, io, .windows, program, .ofProcess(command.environ)) catch return .failed;
    defer found.deinit(allocator);
    const install_ptr = switch (found) {
        .install => |*found_install| found_install,
        .none => return .nothing,
    };
    if (install_ptr.kind != .windows_msi) return .nothing;
    const outcome = msi.finish(.{
        .allocator = allocator,
        .io = io,
        .install = install_ptr,
        .runner = command.runner,
        .public_key = command.public_key,
        .wait_ms = command.wait_ms,
    });
    if (command.start_after) {
        // The version just installed is on trial: its start is counted here.
        var on_trial: engine_release.Version = .{};
        if (outcome == .installed) if (engine.readMarker(engine.Trial, allocator, io, install_ptr, engine.trial_name)) |trial| {
            defer trial.deinit();
            if (engine_release.validVersion(trial.value.version)) on_trial = .of(trial.value.version);
        };
        if (on_trial.slice().len > 0) swap.countLaunch(allocator, io, install_ptr, on_trial.slice());
        var argv_buffer: [2][]const u8 = .{ install_ptr.launch, command.project_dir orelse "" };
        const argv = if (command.project_dir != null) argv_buffer[0..2] else argv_buffer[0..1];
        _ = startProgram(.{
            .allocator = allocator,
            .io = io,
            .program = install_ptr.launch,
            .argv = argv,
            .launch_version = on_trial.slice(),
            .environ = command.environ,
        });
    }
    return outcome;
}

test {
    _ = @import("update_engine_run_tests.zig");
}
