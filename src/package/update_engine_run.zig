//! **zigame's own update at the edges of an editor session**
//! (docs/PACKAGING.md → "zigame updates itself").
//!
//! `zigame`'s editor command calls `Edge.begin` before the window opens and
//! `Edge.end` after it closed. Between the two the editor holds a shared lock
//! on the install's `in-use.lock`, so a swap never happens while any editor of
//! the install runs:
//!
//! - **begin**: alone (the lock taken exclusively), finish or put back a swap a
//!   crash cut short, put a waiting update in place and start the new program
//!   instead (`relaunch`), or hand an MSI install's update to the helper. A
//!   version on trial counts this start; the third start of one that never
//!   lasted goes back by itself. Then it keeps the lock shared.
//! - **end**: a clean close ends the trial; **Update and restart** (`restart`)
//!   lets go of the lock, puts the update in place and starts the program again.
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
    /// What the editor says once at start: an update put in place, or a
    /// version that went back by itself.
    started: swap.Result = .{ .outcome = .nothing },
    /// `%SystemRoot%`, for an MSI install's helper.
    system_root: ?[]const u8 = null,
    /// When the window opened (monotonic seconds); a start that lasts
    /// `swap.trial_seconds` ends the version's trial (`confirmIfLasted`).
    opened_at: ?i64 = null,
    /// The trial was ended in this run.
    confirmed: bool = false,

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
        var exclusive = engine.takeLock(allocator, io, install_ptr.work, engine.in_use_lock_name, .exclusive) catch null;
        if (exclusive) |*held| {
            defer held.close(io);
            const options: swap.Options = .{ .allocator = allocator, .io = io, .install = install_ptr, .lock_held = true };
            const applied = swap.applyPending(options);
            self.started = applied;
            switch (applied.outcome) {
                .swapped, .went_back => return .relaunch,
                // The helper waits for this lock, let go when this process exits.
                .msi_handoff => return if (handOverMsi(allocator, io, install_ptr, true)) .handoff else .run,
                else => {},
            }
            switch (swap.noteStart(allocator, io, install_ptr, version_mod.engine)) {
                .normal, .on_trial => {},
                .go_back => {
                    const back = swap.goBackAfterFailedStarts(options);
                    self.started = back;
                    switch (back.outcome) {
                        .went_back => return .relaunch,
                        .msi_handoff => return if (handOverMsi(allocator, io, install_ptr, true)) .handoff else .run,
                        else => {},
                    }
                },
            }
        }
        // The exclusive lock is let go above; from here every editor of the
        // install shares it.
        self.lock = engine.takeLock(allocator, io, install_ptr.work, engine.in_use_lock_name, .shared) catch null;
        self.opened_at = monotonicSeconds(io);
        return .run;
    }

    /// Once a frame: a start that lasted `swap.trial_seconds` ends the
    /// version's trial (a crash after that is not the update's).
    pub fn confirmIfLasted(self: *Edge) void {
        if (self.confirmed) return;
        const opened = self.opened_at orelse return;
        if (monotonicSeconds(self.io) - opened < swap.trial_seconds) return;
        self.confirmed = true;
        const install_ptr = self.install() orelse return;
        swap.confirmStart(self.allocator, self.io, install_ptr, version_mod.engine);
    }

    /// Another editor of this install is open (the swap would wait for it).
    pub fn othersOpen(self: *Edge) bool {
        const install_ptr = self.install() orelse return false;
        if (self.lock) |*held| held.close(self.io);
        self.lock = null;
        defer self.lock = engine.takeLock(self.allocator, self.io, install_ptr.work, engine.in_use_lock_name, .shared) catch null;
        var probe = (engine.takeLock(self.allocator, self.io, install_ptr.work, engine.in_use_lock_name, .exclusive) catch return true) orelse return true;
        probe.close(self.io);
        return false;
    }

    /// After the window closed: end the trial, and on **Update and restart**
    /// put the update in place and start again. Returns true when a new
    /// program was started (or a helper took over).
    pub fn end(self: *Edge, argv: []const []const u8) bool {
        const install_ptr = self.install() orelse return false;
        swap.confirmStart(self.allocator, self.io, install_ptr, version_mod.engine);
        if (!restart.isRequested()) return false;
        if (self.lock) |*held| held.close(self.io);
        self.lock = null;
        const applied = swap.applyPending(.{ .allocator = self.allocator, .io = self.io, .install = install_ptr });
        log.info("Update and restart: {s}", .{applied.outcome.describe()});
        if (applied.outcome == .msi_handoff) return handOverMsi(self.allocator, self.io, install_ptr, true);
        // Whatever happened, the person asked for zigame back.
        return startProgram(self.allocator, self.io, install_ptr.launch, argv);
    }

    pub fn deinit(self: *Edge) void {
        if (self.lock) |*held| held.close(self.io);
        self.found.deinit(self.allocator);
        if (current == self) current = null;
        self.* = undefined;
    }
};

/// The editor command's edge: detect this copy (from the running program and
/// the environment).
pub fn edge(allocator: Allocator, io: std.Io, environ: *const std.process.Environ.Map) Edge {
    const found = engine.detectSelf(allocator, io, .ofProcess(environ)) catch Found{ .none = .other_layout };
    return .{ .allocator = allocator, .io = io, .found = found, .system_root = environ.get("SystemRoot") };
}

const Found = engine.Found;

fn monotonicSeconds(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toSeconds();
}

/// Copy this program to the helper's place and start it on the install
/// (`update finish-msi`); it waits for this process to exit.
fn handOverMsi(allocator: Allocator, io: std.Io, install: *const Install, start_after: bool) bool {
    if (builtin.is_test) return false; // a test never starts a program
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = std.process.executablePath(io, &buffer) catch return false;
    const helper = msi.placeHelper(allocator, io, install, buffer[0..length]) catch |err| {
        log.err("the update helper could not be placed: {s}", .{@errorName(err)});
        return false;
    };
    defer allocator.free(helper);
    var argv: [5][]const u8 = undefined;
    return spawnDetached(io, msi.helperArgv(&argv, helper, install, start_after));
}

/// Start `program` with the rest of `argv` (this process's arguments past the
/// program), not waiting for it.
pub fn startProgram(allocator: Allocator, io: std.Io, program: []const u8, argv: []const []const u8) bool {
    if (!std.fs.path.isAbsolute(program)) return false;
    const all = allocator.alloc([]const u8, @max(argv.len, 1)) catch return false;
    defer allocator.free(all);
    all[0] = program;
    if (argv.len > 1) @memcpy(all[1..], argv[1..]);
    return spawnDetached(io, all);
}

fn spawnDetached(io: std.Io, argv: []const []const u8) bool {
    if (builtin.is_test) return false; // a test never starts a program
    _ = std.process.spawn(io, .{
        .argv = argv,
        .create_no_window = builtin.os.tag == .windows,
    }) catch |err| {
        log.err("{s} could not be started: {s}", .{ argv[0], @errorName(err) });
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
    const status = swap.readStatus(options.allocator, options.io, install);
    const staged = engine.stage(.{
        .allocator = options.allocator,
        .io = options.io,
        .fetcher = fetcher,
        .install = install,
        .public_key = options.public_key,
        .current_version = options.current_version,
        .manifest_url = options.manifest_url,
        .skip = status.went_back_from.slice(),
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
    var lock = (engine.takeLock(options.allocator, options.io, install.work, engine.in_use_lock_name, .exclusive) catch null) orelse {
        try out.writeAll("A zigame editor of this install is open: it goes in when the editor starts next (or use Update and restart in it).\n");
        return true;
    };
    // An MSI install's helper waits for this lock: let go before it starts.
    var held = true;
    defer if (held) lock.close(options.io);
    const applied = swap.applyPending(.{
        .allocator = options.allocator,
        .io = options.io,
        .install = install,
        .current_version = options.current_version,
        .lock_held = true,
    });
    switch (applied.outcome) {
        .swapped, .went_back => {
            try out.print("zigame {s} is in place; zigame {s} is kept (`zigame update rollback` goes back to it).\n", .{ applied.version.slice(), applied.from.slice() });
            return true;
        },
        .msi_handoff => {
            lock.close(options.io);
            held = false;
            if (!handOverMsi(options.allocator, options.io, install, false)) {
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

/// `zigame update finish-msi <folder> [start]`: the helper's whole run.
pub fn finishMsi(allocator: Allocator, io: std.Io, folder: []const u8, start_after: bool, environ: *const std.process.Environ.Map) msi.Outcome {
    const program = std.fs.path.join(allocator, &.{ folder, "zigame.exe" }) catch return .failed;
    defer allocator.free(program);
    var found = engine.detect(allocator, io, .windows, program, .ofProcess(environ)) catch return .failed;
    defer found.deinit(allocator);
    const install_ptr = switch (found) {
        .install => |*found_install| found_install,
        .none => return .nothing,
    };
    if (install_ptr.kind != .windows_msi) return .nothing;
    const outcome = msi.finish(.{ .allocator = allocator, .io = io, .install = install_ptr, .system_root = environ.get("SystemRoot") });
    if (start_after) _ = startProgram(allocator, io, install_ptr.launch, &.{install_ptr.launch});
    return outcome;
}

test {
    _ = @import("update_engine_run_tests.zig");
}
