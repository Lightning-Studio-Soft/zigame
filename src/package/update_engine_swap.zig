//! **The swap**: putting a staged zigame (or the kept previous one) in place
//! of the installed one (docs/PACKAGING.md → "zigame updates itself").
//!
//! It runs only when no editor of this install is open: every editor holds a
//! shared lock on `<work>/in-use.lock`, and the swap needs it exclusively,
//! under `<work>/gate.lock` (`takeSwapLocks`). Before anything moves it
//! believes again only what was signed: the kept list's signature and the
//! download's digest (`engine.verifyStaged`), unpacked afresh into
//! `<side>/incoming` and checked (on macOS the whole app, with `codesign`);
//! going back, the digest of everything in `<side>/previous`
//! (`engine.treeDigest`) and, on macOS, the app's signature again.
//!
//! Each entry of the install (the program, the two licences; or the whole
//! `.app`, or the AppImage) moves on one volume, one of two ways:
//!
//! - **replace** (a file the system lets a rename replace): copy it to
//!   `<side>/outgoing/`, then rename the new one over it. Something is at the
//!   install path at every moment.
//! - **two renames** (the `.app`, a folder; Windows' running program): to
//!   `<side>/outgoing/`, then the new one in, the next call.
//!
//! Which of the three paths exist says, for every entry, how far it got, so a
//! swap that failed, or that a crash cut short, is put back from the file
//! system itself and `<work>/swap.json` (the journal); when putting back fails
//! too (a file held open), the outgoing entries and the journal stay for the
//! next start, never deleted. Once every entry moved, the journal says
//! "committing", and the rest (the outgoing version becomes `previous/`, the
//! markers) is finished rather than undone.
//!
//! The version swapped in starts on trial (`trial.json`) — a version gone
//! back to by the person's choice too: a start that does not last
//! `trial_seconds` counts against it, and after `max_failed_starts` the next
//! start goes back to the previous version by itself and says so
//! (`went_back.json`). A program a swap starts has its start counted before
//! it runs (`countLaunch`).
const std = @import("std");
const builtin = @import("builtin");
const engine = @import("update_engine.zig");
const update = @import("update.zig");
const window = @import("update_engine_window.zig");
const engine_release = @import("engine_release.zig");
const rename_running = @import("rename_running.zig");
const copy_file = @import("../util/copy_file.zig");
const version_mod = @import("../version.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Install = engine.Install;
const Version = engine_release.Version;
const log = @import("../util/log.zig").scoped(.update);

pub const journal_name = "swap.json";
pub const outgoing_dir_name = "outgoing";
/// Starts of a new version that may end early before the next goes back.
pub const max_failed_starts: u32 = 2;
/// How long an editor must run before its start counts as good.
pub const trial_seconds: i64 = 15;
/// Swaps a crash may interrupt before the staged version is dropped.
pub const max_attempts: u32 = 2;
/// MSI: hand-overs to the helper (each restarts zigame) before the editor
/// opens anyway and says another zigame stayed open.
pub const max_handoffs: u32 = 2;

/// What `applyPending` did.
pub const Outcome = enum {
    /// Nothing was waiting.
    nothing,
    /// The staged version is in place; the previous one is kept.
    swapped,
    /// The previous version is in place again; the one it replaced is kept.
    went_back,
    /// An editor of this install is open, or another zigame is staging: the
    /// swap waits for the next start.
    in_use,
    /// What waited is no longer what was signed: deleted.
    refused,
    /// Going back, the kept version did not pass its check (a file changed,
    /// or on macOS its signature refused): deleted, so Go back is gone.
    kept_refused,
    /// A step failed; every entry is back where it was (or is put back at the
    /// next start).
    failed,
    /// The install is the MSI's: Windows Installer applies it
    /// (`update_engine_msi.zig`); nothing here changed.
    msi_handoff,
    /// A swap a crash cut short could not be put back: an entry is missing.
    damaged,
    /// MSI: handed over `max_handoffs` times and another zigame stayed open
    /// every time: the update is dropped and the editor opens.
    msi_gave_up,

    pub fn describe(self: Outcome) []const u8 {
        return switch (self) {
            .nothing => "no update is waiting",
            .swapped => "the new version is in place",
            .went_back => "the previous version is in place again",
            .in_use => "another zigame window of this install is open, so the update waits for the next start",
            .refused => "the waiting update is no longer the one that was signed and checked, so it was deleted",
            .kept_refused => "the kept version did not pass its check, so it was deleted and there is nothing to go back to",
            .failed => "the update could not be put in place, so this version stays",
            .msi_handoff => "Windows Installer installs the update",
            .damaged => "an update was interrupted and zigame could not put it back: reinstall zigame",
            .msi_gave_up => "the update waited for every zigame of this install to close, and one stayed open (another window, or `zigame mcp` serving an agent), so it was not installed: close them, then use Update and restart",
        };
    }
};

pub const Result = struct {
    outcome: Outcome,
    /// The version now in place (swapped or went back), or the one waiting.
    version: Version = .{},
    /// The version that was in place before.
    from: Version = .{},
    /// A swap a crash cut short was put back (or finished) first.
    recovered: bool = false,
};

pub const Options = struct {
    allocator: Allocator,
    io: std.Io,
    install: *const Install,
    /// The version installed now (the one running the swap).
    current_version: []const u8 = version_mod.engine,
    /// The caller holds what `takeSwapLocks` takes.
    lock_held: bool = false,
    /// The key the kept list must be signed with.
    public_key: []const u8 = engine.public_key,
    /// macOS: what an app must pass before it is swapped in; null is
    /// `engine.AppCheck.system`.
    app_check: ?engine.AppCheck = null,
    /// Tests: stop at step N as a crash would, putting nothing back.
    crash_at: ?usize = null,
    /// Tests: fail step N as a locked file would.
    fail_at: ?usize = null,
    /// Tests: and fail putting it back too.
    fail_undo: bool = false,
    /// The updater window: the steps as they are reached.
    progress: ?window.Progress = null,
};

/// The journal: what a swap in progress is doing.
pub const Journal = struct {
    zigame_engine_swap: u32 = 0,
    /// "moving" (put back after a failure or a crash) or "committing"
    /// (finished after one).
    phase: []const u8 = "",
    back: bool = false,
    /// Going back because of failed starts (`Pending.automatic`).
    automatic: bool = false,
    version_in: []const u8 = "",
    version_out: []const u8 = "",
};

const Steps = struct {
    options: *const Options,
    count: usize = 0,

    fn next(self: *Steps) error{ SimulatedCrash, SimulatedFailure }!void {
        defer self.count += 1;
        if (self.options.crash_at) |at| if (at == self.count) return error.SimulatedCrash;
        if (self.options.fail_at) |at| if (at == self.count) return error.SimulatedFailure;
    }
};

/// What a swap holds: the gate and the in-use lock, both exclusively.
pub const SwapLocks = struct {
    gate: std.Io.File,
    in_use: std.Io.File,

    pub fn release(self: *SwapLocks, io: std.Io) void {
        self.in_use.close(io);
        self.gate.close(io);
        self.* = undefined;
    }
};

/// Wait for the gate (held only for a moment, or for a swap), then take the
/// in-use lock when no editor of this install holds it. Null when one does.
pub fn takeSwapLocks(allocator: Allocator, io: std.Io, install: *const Install) !?SwapLocks {
    var gate = try engine.waitLock(allocator, io, install.work, engine.gate_lock_name, .exclusive);
    errdefer gate.close(io);
    const in_use = (try engine.takeLock(allocator, io, install.work, engine.in_use_lock_name, .exclusive)) orelse {
        gate.close(io);
        return null;
    };
    return .{ .gate = gate, .in_use = in_use };
}

/// **Apply what waits**: recover a swap a crash cut short, then put the
/// pending version (or the previous one, going back) in place. Never an
/// error: anything that fails leaves the installed version as it was (or as
/// the next start puts it back).
pub fn applyPending(options: Options) Result {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    var locks: ?SwapLocks = null;
    defer if (locks) |*held| held.release(io);
    if (!options.lock_held) {
        locks = (takeSwapLocks(allocator, io, install) catch return .{ .outcome = .failed }) orelse
            return .{ .outcome = .in_use };
    }
    var stage_lock = (engine.takeLock(allocator, io, install.work, engine.stage_lock_name, .exclusive) catch return .{ .outcome = .failed }) orelse
        return .{ .outcome = .in_use };
    defer stage_lock.close(io);

    var steps: Steps = .{ .options = &options };
    const recovered = recover(options, &steps) catch |err| switch (err) {
        error.Damaged => return .{ .outcome = .damaged },
        else => return .{ .outcome = .failed },
    };

    var parsed = engine.readMarker(engine.Pending, allocator, io, install, engine.pending_name) orelse
        return .{ .outcome = .nothing, .recovered = recovered };
    defer parsed.deinit();
    const pending = parsed.value;
    if (pending.zigame_engine_update != engine.format_version or
        !engine_release.validVersion(pending.version) or
        !std.mem.eql(u8, pending.kind, @tagName(install.kind)))
    {
        dropPending(allocator, io, install, pending.back);
        return .{ .outcome = .refused, .recovered = recovered };
    }
    const version_in: Version = .of(pending.version);
    if (install.kind == .windows_msi) {
        if (pending.handoffs >= max_handoffs) {
            log.warn("zigame {s}: handed to Windows Installer {d} times, and another zigame stayed open every time", .{ pending.version, pending.handoffs });
            dropPending(allocator, io, install, pending.back);
            return .{ .outcome = .msi_gave_up, .version = version_in, .recovered = recovered };
        }
        var handed = pending;
        handed.handoffs += 1;
        engine.writeMarker(allocator, io, install, engine.pending_name, handed) catch return .{ .outcome = .failed };
        return .{ .outcome = .msi_handoff, .version = version_in, .recovered = recovered };
    }
    if (pending.attempts >= max_attempts) {
        log.warn("zigame {s}: a swap was cut short {d} times, so it is not tried again", .{ pending.version, pending.attempts });
        dropPending(allocator, io, install, pending.back);
        return .{ .outcome = .failed, .version = version_in, .recovered = recovered };
    }

    const source = prepare(options, pending) catch |err| switch (err) {
        error.Refused => {
            log.warn("zigame {s}: what waits is no longer what was signed, so it is not put in place", .{pending.version});
            dropPending(allocator, io, install, pending.back);
            return .{ .outcome = .refused, .version = version_in, .recovered = recovered };
        },
        error.KeptRefused => {
            // A kept version that fails its check (changed, or its signature
            // refused) is no version to go back to: kept, it would only be
            // offered again and refused again.
            log.warn("zigame {s}: the kept version did not pass its check, so it is deleted", .{pending.version});
            dropPending(allocator, io, install, pending.back);
            dropPrevious(allocator, io, install);
            return .{ .outcome = .kept_refused, .version = version_in, .recovered = recovered };
        },
        else => {
            log.warn("zigame {s} not unpacked for the swap: {s}", .{ pending.version, @errorName(err) });
            return .{ .outcome = .failed, .version = version_in, .recovered = recovered };
        },
    };
    defer allocator.free(source);

    var counted = pending;
    counted.attempts += 1;
    engine.writeMarker(allocator, io, install, engine.pending_name, counted) catch return .{ .outcome = .failed };

    window.tell(options.progress, .place);
    const from: Version = .of(options.current_version);
    swap(options, &steps, source, .{
        .zigame_engine_swap = engine.format_version,
        .phase = "moving",
        .back = pending.back,
        .automatic = pending.back and pending.automatic,
        .version_in = pending.version,
        .version_out = options.current_version,
    }) catch |err| switch (err) {
        error.SimulatedCrash => return .{ .outcome = .failed, .version = version_in, .from = from },
        error.InUse => return .{ .outcome = .in_use, .version = version_in, .recovered = recovered },
        else => {
            log.warn("zigame {s} not put in place: {s}", .{ pending.version, @errorName(err) });
            return .{ .outcome = .failed, .version = version_in, .recovered = recovered };
        },
    };
    log.info("zigame {s} is in place of {s}", .{ pending.version, options.current_version });
    return .{ .outcome = if (pending.back) .went_back else .swapped, .version = version_in, .from = from, .recovered = recovered };
}

/// Only the first part of `applyPending`: put back (or finish) a swap a crash
/// cut short, and swap nothing. `recovered` says whether there was one.
pub fn recoverInterrupted(options: Options) Result {
    const allocator = options.allocator;
    const io = options.io;
    var locks: ?SwapLocks = null;
    defer if (locks) |*held| held.release(io);
    if (!options.lock_held) {
        locks = (takeSwapLocks(allocator, io, options.install) catch return .{ .outcome = .failed }) orelse
            return .{ .outcome = .in_use };
    }
    var steps: Steps = .{ .options = &options };
    const recovered = recover(options, &steps) catch |err| switch (err) {
        error.Damaged => return .{ .outcome = .damaged },
        else => return .{ .outcome = .failed },
    };
    return .{ .outcome = .nothing, .recovered = recovered };
}

/// `<side>/previous` going back, else `<side>/incoming`.
fn sourceOf(allocator: Allocator, install: *const Install, back: bool) ![]u8 {
    return install.sidePath(allocator, if (back) engine.previous_dir_name else engine.incoming_dir_name);
}

/// Believe what waits again, and make the folder the swap takes it from.
/// Forward: the kept list and download (`engine.verifyStaged`), newer than
/// what runs, unpacked afresh beside the install and checked. Back: the kept
/// version's digest, and on macOS its signature (`error.KeptRefused` when
/// either fails; `error.CheckNotRun` when the tools could not say).
/// `error.Refused` for anything else that is not what was signed. Caller
/// frees.
fn prepare(options: Options, pending: engine.Pending) ![]u8 {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    engine.ensurePrivate(io, install.side) catch |err| switch (err) {
        error.NotPrivate => return error.Refused,
        error.CannotCreate => return error.CannotCreate,
    };
    const source = try sourceOf(allocator, install, pending.back);
    errdefer allocator.free(source);
    if (pending.back) {
        window.tell(options.progress, .check_kept);
        var kept = engine.previousVersion(allocator, io, install) orelse return error.KeptRefused;
        defer kept.deinit();
        if (!std.mem.eql(u8, kept.value.version, pending.version)) return error.KeptRefused;
        const tree = engine.treeDigest(allocator, io, source) catch return error.KeptRefused;
        if (!std.ascii.eqlIgnoreCase(&tree, kept.value.tree)) return error.KeptRefused;
        if (install.kind == .macos_app) {
            const app = try std.fs.path.join(allocator, &.{ source, install.entry_name });
            defer allocator.free(app);
            window.tell(options.progress, .check);
            engine.checkApp(allocator, io, install, app, options.app_check) catch |err| return switch (err) {
                error.SignatureInvalid, error.GatekeeperRefused, error.OtherTeam => error.KeptRefused,
                // Not a verdict on the kept app: it stays, and Go back can be asked again.
                error.ToolsMissing, error.OutOfMemory => error.CheckNotRun,
            };
        }
        return source;
    }
    window.tell(options.progress, .verify);
    try engine.verifyStaged(allocator, io, install, pending.version, options.public_key);
    if (!update.isNewer(pending.version, options.current_version)) return error.Refused;
    const download = try install.stagedPath(allocator, pending.version, install.kind.assetName());
    defer allocator.free(download);
    const scratch = try install.sidePath(allocator, "unpacked");
    defer allocator.free(scratch);
    engine.unpackChecked(allocator, io, install, download, scratch, source, options.app_check, options.progress) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed, error.NoSpaceLeft, error.DiskQuota, error.AccessDenied, error.PermissionDenied => return err,
        else => return error.Refused,
    };
    return source;
}

/// **The stable channel keeps no pre-release waiting**: a beta or release
/// candidate staged for the next start (not the person's Go back) is
/// dropped with its download, as when the person turns betas and release
/// candidates off before it went in. True when one was dropped. While a
/// download or a swap holds the stage lock nothing is dropped (false): the
/// caller asks again.
pub fn dropPreRelease(allocator: Allocator, io: std.Io, install: *const Install) bool {
    var lock = (engine.takeLock(allocator, io, install.work, engine.stage_lock_name, .exclusive) catch return false) orelse return false;
    defer lock.close(io);
    var parsed = engine.readMarker(engine.Pending, allocator, io, install, engine.pending_name) orelse return false;
    defer parsed.deinit();
    if (parsed.value.back or !engine_release.isPreRelease(parsed.value.version)) return false;
    log.info("zigame {s} was staged on the pre-release channel; the channel is stable now, so it is dropped", .{parsed.value.version});
    dropPending(allocator, io, install, false);
    return true;
}

fn dropPending(allocator: Allocator, io: std.Io, install: *const Install, back: bool) void {
    engine.clearMarker(allocator, io, install, engine.pending_name);
    if (back) return;
    const staged = install.workPath(allocator, engine.staged_dir_name) catch return;
    defer allocator.free(staged);
    Dir.cwd().deleteTree(io, staged) catch {};
    if (install.kind == .windows_msi) return;
    const incoming = install.sidePath(allocator, engine.incoming_dir_name) catch return;
    defer allocator.free(incoming);
    Dir.cwd().deleteTree(io, incoming) catch {};
}

fn dropPrevious(allocator: Allocator, io: std.Io, install: *const Install) void {
    engine.clearMarker(allocator, io, install, engine.previous_name);
    const previous = install.sidePath(allocator, engine.previous_dir_name) catch return;
    defer allocator.free(previous);
    Dir.cwd().deleteTree(io, previous) catch {};
}

/// How an entry moves.
const Method = enum { replace, two_renames };

fn methodOf(install: *const Install, name: []const u8) Method {
    return switch (install.kind) {
        // A folder: nothing renames over one.
        .macos_app, .windows_msi => .two_renames,
        .linux_folder, .linux_appimage => .replace,
        // Windows renames a running program aside, never over.
        .windows_folder => if (std.mem.eql(u8, name, install.kind.programName())) .two_renames else .replace,
    };
}

fn swap(options: Options, steps: *Steps, source: []const u8, journal: Journal) !void {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    const outgoing = try install.sidePath(allocator, outgoing_dir_name);
    defer allocator.free(outgoing);
    const previous = try install.sidePath(allocator, engine.previous_dir_name);
    defer allocator.free(previous);

    // Every entry is where it should be before anything moves.
    for (install.names()) |name| {
        if (!try existsIn(allocator, io, install.parent, name)) return error.Missing;
        if (!try existsIn(allocator, io, source, name)) return error.Missing;
    }
    // Going forward, the version kept before is dropped first: when a program
    // of it still runs (Windows will not delete it), nothing has moved yet.
    if (!journal.back) {
        Dir.cwd().deleteTree(io, previous) catch return error.InUse;
        engine.clearMarker(allocator, io, install, engine.previous_name);
    }
    Dir.cwd().deleteTree(io, outgoing) catch return error.InUse;
    try Dir.cwd().createDirPath(io, outgoing);

    try engine.writeMarker(allocator, io, install, journal_name, journal);
    moveAll(options, steps, source, outgoing, journal) catch |err| {
        // A failure while moving puts every entry back; a crash (simulated in
        // tests) leaves them for `recover`.
        if (err == error.SimulatedCrash) return err;
        if (putBack(options, source, outgoing)) |_| {
            Dir.cwd().deleteTree(io, outgoing) catch {};
            engine.clearMarker(allocator, io, install, journal_name);
        } else |undo_err| {
            // The outgoing entries may be the only copy of the version that
            // ran: they stay, with the journal, for the next start.
            log.err("putting back a failed swap: {s}; the next start puts it back", .{@errorName(undo_err)});
        }
        return err;
    };
    // From here the swap is finished, never undone.
    try commit(options, steps, journal);
}

/// Move every entry out of the install and the source's in; then mark the
/// journal "committing".
fn moveAll(options: Options, steps: *Steps, source: []const u8, outgoing: []const u8, journal: Journal) !void {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    for (install.names()) |name| {
        try steps.next();
        switch (methodOf(install, name)) {
            .two_renames => try move(allocator, io, install.parent, outgoing, name),
            .replace => try keepCopy(allocator, io, install.parent, outgoing, name),
        }
        try steps.next();
        try move(allocator, io, source, install.parent, name);
    }
    try steps.next();
    var committing = journal;
    committing.phase = "committing";
    try engine.writeMarker(allocator, io, install, journal_name, committing);
}

/// Put every entry back as it was before the swap, from where each one is:
/// `restoreEntry` for each, last first.
fn putBack(options: Options, source: []const u8, outgoing: []const u8) !void {
    if (options.fail_undo) return error.SimulatedFailure;
    const names = options.install.names();
    var index = names.len;
    while (index > 0) {
        index -= 1;
        try restoreEntry(options, source, outgoing, names[index]);
    }
}

/// One entry back where it was before the swap, told by which of the three
/// places hold it (live: the install; out: `<side>/outgoing`; waiting: the
/// source).
fn restoreEntry(options: Options, source: []const u8, outgoing: []const u8, name: []const u8) !void {
    const allocator = options.allocator;
    const io = options.io;
    const parent = options.install.parent;
    const live = try existsIn(allocator, io, parent, name);
    const out = try existsIn(allocator, io, outgoing, name);
    const waiting = try existsIn(allocator, io, source, name);
    switch (methodOf(options.install, name)) {
        .two_renames => {
            if (live and !out and waiting) return; // never moved
            if (!live and out and waiting) return move(allocator, io, outgoing, parent, name);
            if (live and out and !waiting) {
                try move(allocator, io, parent, source, name);
                return move(allocator, io, outgoing, parent, name);
            }
        },
        .replace => {
            if (live and waiting) {
                // Never replaced: the copy (whole or not) goes.
                if (out) try deleteIn(allocator, io, outgoing, name);
                return;
            }
            // Replaced: the copy goes back over the new one.
            if (out) return move(allocator, io, outgoing, parent, name);
            if (live) return; // put back already
        },
    }
    log.err("after a cut-short swap, {s} is in none of the places it can be", .{name});
    return error.Damaged;
}

/// The swap's last phase, safe to run again: the outgoing version becomes
/// `previous/`, and the markers say what is where.
fn commit(options: Options, steps: *Steps, journal: Journal) !void {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    const outgoing = try install.sidePath(allocator, outgoing_dir_name);
    defer allocator.free(outgoing);
    const previous = try install.sidePath(allocator, engine.previous_dir_name);
    defer allocator.free(previous);

    if (Dir.cwd().access(io, outgoing, .{})) |_| {
        try steps.next();
        try Dir.cwd().deleteTree(io, previous);
        try steps.next();
        try rename_running.rename(allocator, io, outgoing, previous);
    } else |_| {}
    const tree = try engine.treeDigest(allocator, io, previous);
    try steps.next();
    try engine.writeMarker(allocator, io, install, engine.previous_name, engine.Previous{
        .zigame_engine_previous = engine.format_version,
        .version = journal.version_out,
        .tree = &tree,
    });
    engine.clearMarker(allocator, io, install, engine.pending_name);
    const incoming = try install.sidePath(allocator, engine.incoming_dir_name);
    defer allocator.free(incoming);
    Dir.cwd().deleteTree(io, incoming) catch {};
    if (journal.back) {
        // A Go back the person chose is remembered too: the automatic
        // download does not bring that version back by itself.
        try engine.writeMarker(allocator, io, install, engine.went_back_name, engine.WentBack{
            .zigame_engine_went_back = engine.format_version,
            .from = journal.version_out,
            .to = journal.version_in,
            .shown = !journal.automatic,
            .manual = !journal.automatic,
        });
    } else {
        const staged = try install.workPath(allocator, engine.staged_dir_name);
        defer allocator.free(staged);
        Dir.cwd().deleteTree(io, staged) catch {};
        // A newer version is in: the one gone back from is history.
        engine.clearMarker(allocator, io, install, engine.went_back_name);
    }
    if (journal.back and journal.automatic) {
        // Back to the version that ran before: no trial, or two versions that
        // both fail would trade places at every start.
        engine.clearMarker(allocator, io, install, engine.trial_name);
    } else {
        try engine.writeMarker(allocator, io, install, engine.trial_name, engine.Trial{
            .zigame_engine_trial = engine.format_version,
            .version = journal.version_in,
        });
    }
    try steps.next();
    engine.clearMarker(allocator, io, install, journal_name);
}

/// A swap a failure or a crash cut short: put it back ("moving") or finish
/// it ("committing"). True when there was one.
fn recover(options: Options, steps: *Steps) !bool {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    var parsed = engine.readMarker(Journal, allocator, io, install, journal_name) orelse return false;
    defer parsed.deinit();
    const journal = parsed.value;
    if (journal.zigame_engine_swap != engine.format_version or !engine_release.validVersion(journal.version_in) or
        !engine_release.validVersion(journal.version_out))
    {
        log.err("{s} is not one zigame wrote; the install is left as it is", .{journal_name});
        return error.Damaged;
    }
    if (std.mem.eql(u8, journal.phase, "committing")) {
        log.warn("finishing the swap to zigame {s} a crash cut short", .{journal.version_in});
        try commit(options, steps, journal);
        return true;
    }
    log.warn("putting back the swap to zigame {s} that did not finish", .{journal.version_in});
    const source = try sourceOf(allocator, install, journal.back);
    defer allocator.free(source);
    const outgoing = try install.sidePath(allocator, outgoing_dir_name);
    defer allocator.free(outgoing);
    var index = install.names().len;
    while (index > 0) {
        index -= 1;
        try restoreEntry(options, source, outgoing, install.names()[index]);
    }
    Dir.cwd().deleteTree(io, outgoing) catch {};
    engine.clearMarker(allocator, io, install, journal_name);
    return true;
}

fn existsIn(allocator: Allocator, io: std.Io, folder: []const u8, name: []const u8) !bool {
    const path = try std.fs.path.join(allocator, &.{ folder, name });
    defer allocator.free(path);
    Dir.cwd().access(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn move(allocator: Allocator, io: std.Io, from_dir: []const u8, to_dir: []const u8, name: []const u8) !void {
    const from = try std.fs.path.join(allocator, &.{ from_dir, name });
    defer allocator.free(from);
    const to = try std.fs.path.join(allocator, &.{ to_dir, name });
    defer allocator.free(to);
    try rename_running.rename(allocator, io, from, to);
}

/// A copy of `<from_dir>/<name>` in `<to_dir>`, the entry itself staying: a
/// second name for the same file where the system has them, else a copy.
fn keepCopy(allocator: Allocator, io: std.Io, from_dir: []const u8, to_dir: []const u8, name: []const u8) !void {
    const from = try std.fs.path.join(allocator, &.{ from_dir, name });
    defer allocator.free(from);
    const to = try std.fs.path.join(allocator, &.{ to_dir, name });
    defer allocator.free(to);
    if (builtin.os.tag != .windows) {
        if (Dir.cwd().hardLink(from, Dir.cwd(), to, io, .{})) |_| return else |_| {}
    }
    try copy_file.copyFile(Dir.cwd(), from, Dir.cwd(), to, io, .{});
}

fn deleteIn(allocator: Allocator, io: std.Io, folder: []const u8, name: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ folder, name });
    defer allocator.free(path);
    try Dir.cwd().deleteFile(io, path);
}

// ─── Going back ──────────────────────────────────────────────────────────────

/// Ask for the previous version at the next swap: the person's **Go back**.
/// Null when none is kept.
pub fn requestGoBack(allocator: Allocator, io: std.Io, install: *const Install) !?Version {
    return requestBack(allocator, io, install, false);
}

fn requestBack(allocator: Allocator, io: std.Io, install: *const Install, automatic: bool) !?Version {
    var parsed = engine.previousVersion(allocator, io, install) orelse return null;
    defer parsed.deinit();
    const previous = parsed.value;
    try engine.writeMarker(allocator, io, install, engine.pending_name, engine.Pending{
        .zigame_engine_update = engine.format_version,
        .version = previous.version,
        .kind = @tagName(install.kind),
        .back = true,
        .automatic = automatic,
    });
    return Version.of(previous.version);
}

// ─── The trial after a swap ──────────────────────────────────────────────────

pub const StartVerdict = enum {
    /// No version on trial, or not this one.
    normal,
    /// This version is on trial; this start was counted.
    on_trial,
    /// This version ended early `max_failed_starts` times: go back.
    go_back,
};

/// Count this start against a version on trial. Call once per editor start,
/// with the in-use lock held exclusively (no other editor of this install).
/// `counted`: the swap that started this program counted it already
/// (`countLaunch`).
pub fn noteStart(allocator: Allocator, io: std.Io, install: *const Install, current_version: []const u8, counted: bool) StartVerdict {
    var parsed = engine.readMarker(engine.Trial, allocator, io, install, engine.trial_name) orelse return .normal;
    defer parsed.deinit();
    var trial = parsed.value;
    if (trial.zigame_engine_trial != engine.format_version or !std.mem.eql(u8, trial.version, current_version)) {
        engine.clearMarker(allocator, io, install, engine.trial_name);
        return .normal;
    }
    if (counted) return if (trial.starts > max_failed_starts) .go_back else .on_trial;
    if (trial.starts >= max_failed_starts) return .go_back;
    trial.starts += 1;
    engine.writeMarker(allocator, io, install, engine.trial_name, trial) catch return .on_trial;
    return .on_trial;
}

/// **Count a start before the program runs**: the process that put
/// `version` in place counts the start it is about to make, so a new program
/// that dies before its editor opens still counts against its trial. It
/// passes `engine.launch_env` so that start is not counted twice.
pub fn countLaunch(allocator: Allocator, io: std.Io, install: *const Install, version: []const u8) void {
    var parsed = engine.readMarker(engine.Trial, allocator, io, install, engine.trial_name) orelse return;
    defer parsed.deinit();
    var trial = parsed.value;
    if (trial.zigame_engine_trial != engine.format_version or !std.mem.eql(u8, trial.version, version)) return;
    trial.starts += 1;
    engine.writeMarker(allocator, io, install, engine.trial_name, trial) catch {};
}

/// This start lasted (or the editor closed normally): the version on trial is
/// good.
pub fn confirmStart(allocator: Allocator, io: std.Io, install: *const Install, current_version: []const u8) void {
    var parsed = engine.readMarker(engine.Trial, allocator, io, install, engine.trial_name) orelse return;
    defer parsed.deinit();
    if (std.mem.eql(u8, parsed.value.version, current_version)) engine.clearMarker(allocator, io, install, engine.trial_name);
}

/// **Go back by itself**: the version on trial did not start twice. Puts the
/// previous version in place (the caller holds the swap's locks) and leaves
/// `went_back.json` for it to say so. Without a previous version the trial
/// ends, so a start is never stuck on this.
pub fn goBackAfterFailedStarts(options: Options) Result {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    engine.clearMarker(allocator, io, install, engine.trial_name);
    const to = (requestBack(allocator, io, install, true) catch null) orelse {
        log.err("zigame {s} did not start twice, and no previous version is kept", .{options.current_version});
        return .{ .outcome = .nothing };
    };
    log.warn("zigame {s} did not start twice: going back to {s}", .{ options.current_version, to.slice() });
    var locked = options;
    locked.lock_held = true;
    return applyPending(locked);
}

// ─── What the editor shows ───────────────────────────────────────────────────

/// What waits and what is kept, read from the markers.
pub const Status = struct {
    /// A version staged for the next start ("" when none).
    pending: Version = .{},
    /// It is the previous version (Go back was asked for).
    pending_back: bool = false,
    /// The version kept for Go back ("" when none).
    previous: Version = .{},
    /// The version gone back from (by itself, or by the person's Go back),
    /// and the one gone back to: the automatic download skips `from`.
    went_back_from: Version = .{},
    went_back_to: Version = .{},
    /// Nothing to say about it: the person has seen the line, or chose it.
    went_back_shown: bool = false,
};

pub fn readStatus(allocator: Allocator, io: std.Io, install: *const Install) Status {
    var status: Status = .{};
    if (engine.readMarker(engine.Pending, allocator, io, install, engine.pending_name)) |parsed| {
        defer parsed.deinit();
        if (engine_release.validVersion(parsed.value.version)) {
            status.pending = .of(parsed.value.version);
            status.pending_back = parsed.value.back;
        }
    }
    if (engine.previousVersion(allocator, io, install)) |parsed| {
        defer parsed.deinit();
        status.previous = .of(parsed.value.version);
    }
    if (engine.readMarker(engine.WentBack, allocator, io, install, engine.went_back_name)) |parsed| {
        defer parsed.deinit();
        if (engine_release.validVersion(parsed.value.from) and engine_release.validVersion(parsed.value.to)) {
            status.went_back_from = .of(parsed.value.from);
            status.went_back_to = .of(parsed.value.to);
            status.went_back_shown = parsed.value.shown;
        }
    }
    return status;
}

/// The went-back line was shown: it stays hidden, and the version that went
/// back stays skipped until a newer one is installed.
pub fn markWentBackShown(allocator: Allocator, io: std.Io, install: *const Install) void {
    var parsed = engine.readMarker(engine.WentBack, allocator, io, install, engine.went_back_name) orelse return;
    defer parsed.deinit();
    var value = parsed.value;
    value.shown = true;
    engine.writeMarker(allocator, io, install, engine.went_back_name, value) catch {};
}

test {
    _ = @import("update_engine_swap_tests.zig");
}
