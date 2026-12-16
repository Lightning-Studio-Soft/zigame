//! **The swap**: putting a staged zigame (or the kept previous one) in place
//! of the installed one (docs/PACKAGING.md → "zigame updates itself").
//!
//! It runs only when no editor of this install is open: every editor holds a
//! shared lock on `<work>/in-use.lock`, and the swap needs it exclusively.
//! Each entry of the install (the program, the two licences; or the whole
//! `.app`, or the AppImage) moves in two renames on one volume:
//!
//! 1. `<parent>/<entry>` to `<work>/outgoing/<entry>`;
//! 2. `<source>/<entry>` to `<parent>/<entry>`.
//!
//! Which of the three paths exist says, for every entry, how far it got, so a
//! swap a crash cut short is put back at the next start from the file system
//! itself and `<work>/swap.json` (the journal). Once every entry moved, the
//! journal says "committing", and the rest (the outgoing version becomes
//! `previous/`, the markers) is finished rather than undone.
//!
//! The version swapped in starts on trial (`trial.json`): a start that does
//! not last `trial_seconds` counts against it, and after `max_failed_starts`
//! the next start goes back to the previous version by itself and says so
//! (`went_back.json`).
const std = @import("std");
const builtin = @import("builtin");
const engine = @import("update_engine.zig");
const update = @import("update.zig");
const engine_release = @import("engine_release.zig");
const rename_running = @import("rename_running.zig");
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
    /// What waited no longer matches its marker (changed on disk): deleted.
    refused,
    /// A step failed; every entry is back where it was.
    failed,
    /// The install is the MSI's: Windows Installer applies it
    /// (`update_engine_msi.zig`); nothing here changed.
    msi_handoff,
    /// A swap a crash cut short could not be put back: an entry is missing.
    damaged,

    pub fn describe(self: Outcome) []const u8 {
        return switch (self) {
            .nothing => "no update is waiting",
            .swapped => "the new version is in place",
            .went_back => "the previous version is in place again",
            .in_use => "another zigame window of this install is open, so the update waits for the next start",
            .refused => "the waiting update changed on disk, so it was deleted",
            .failed => "the update could not be put in place, so this version stays",
            .msi_handoff => "Windows Installer installs the update",
            .damaged => "an update was interrupted and zigame could not put it back: reinstall zigame",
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
    /// The caller already holds `in-use.lock` exclusively.
    lock_held: bool = false,
    /// Tests: stop at step N as a crash would, putting nothing back.
    crash_at: ?usize = null,
    /// Tests: fail step N as a locked file would.
    fail_at: ?usize = null,
};

/// The journal: what a swap in progress is doing.
pub const Journal = struct {
    zigame_engine_swap: u32 = 0,
    /// "moving" (undone after a crash) or "committing" (finished after one).
    phase: []const u8 = "",
    back: bool = false,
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

/// **Apply what waits**: recover a swap a crash cut short, then put the
/// pending version (or the previous one, going back) in place. Never an
/// error: anything that fails leaves the installed version as it was.
pub fn applyPending(options: Options) Result {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    var in_use: ?std.Io.File = null;
    defer if (in_use) |*file| file.close(io);
    if (!options.lock_held) {
        in_use = (engine.takeLock(allocator, io, install.work, engine.in_use_lock_name, .exclusive) catch return .{ .outcome = .failed }) orelse
            return .{ .outcome = .in_use };
    }
    var stage_lock = (engine.takeLock(allocator, io, install.work, engine.stage_lock_name, .exclusive) catch return .{ .outcome = .failed }) orelse
        return .{ .outcome = .in_use };
    defer stage_lock.close(io);

    var steps: Steps = .{ .options = &options };
    const recovered = recover(options, &steps) catch |err| switch (err) {
        error.SimulatedCrash => return .{ .outcome = .failed },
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
    if (install.kind == .windows_msi) return .{ .outcome = .msi_handoff, .version = version_in, .recovered = recovered };
    if (pending.attempts >= max_attempts) {
        log.warn("zigame {s}: a swap was cut short {d} times, so it is not tried again", .{ pending.version, pending.attempts });
        dropPending(allocator, io, install, pending.back);
        return .{ .outcome = .failed, .version = version_in, .recovered = recovered };
    }

    const source = sourceOf(allocator, install, pending.back, pending.version) catch return .{ .outcome = .failed };
    defer allocator.free(source);
    if (!matchesMarker(allocator, io, install, source, pending.sha256, pending.size)) {
        log.warn("zigame {s}: what waits in {s} no longer matches its marker", .{ pending.version, source });
        dropPending(allocator, io, install, pending.back);
        if (pending.back) dropPrevious(allocator, io, install);
        return .{ .outcome = .refused, .version = version_in, .recovered = recovered };
    }

    var counted = pending;
    counted.attempts += 1;
    engine.writeMarker(allocator, io, install, engine.pending_name, counted) catch return .{ .outcome = .failed };

    const from: Version = .of(options.current_version);
    swap(options, &steps, source, pending.back, pending.version) catch |err| switch (err) {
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
    var in_use: ?std.Io.File = null;
    defer if (in_use) |*file| file.close(io);
    if (!options.lock_held) {
        in_use = (engine.takeLock(allocator, io, options.install.work, engine.in_use_lock_name, .exclusive) catch return .{ .outcome = .failed }) orelse
            return .{ .outcome = .in_use };
    }
    var steps: Steps = .{ .options = &options };
    const recovered = recover(options, &steps) catch |err| switch (err) {
        error.Damaged => return .{ .outcome = .damaged },
        else => return .{ .outcome = .failed },
    };
    return .{ .outcome = .nothing, .recovered = recovered };
}

/// `<work>/previous` going back, else `<work>/staged/<version>/set`.
fn sourceOf(allocator: Allocator, install: *const Install, back: bool, version: []const u8) ![]u8 {
    if (back) return std.fs.path.join(allocator, &.{ install.work, engine.previous_dir_name });
    return std.fs.path.join(allocator, &.{ install.work, engine.staged_dir_name, version, "set" });
}

/// The program in `source` has the marker's size and SHA-256.
fn matchesMarker(allocator: Allocator, io: std.Io, install: *const Install, source: []const u8, sha256: []const u8, size: u64) bool {
    const program = install.stagedProgram(allocator, source) catch return false;
    defer allocator.free(program);
    const stat = Dir.cwd().statFile(io, program, .{}) catch return false;
    if (stat.size != size) return false;
    const digest = update.hashFile(allocator, io, program) catch return false;
    return std.ascii.eqlIgnoreCase(&digest, sha256);
}

fn dropPending(allocator: Allocator, io: std.Io, install: *const Install, back: bool) void {
    engine.clearMarker(allocator, io, install, engine.pending_name);
    if (back) return;
    const staged = install.workPath(allocator, engine.staged_dir_name) catch return;
    defer allocator.free(staged);
    Dir.cwd().deleteTree(io, staged) catch {};
}

fn dropPrevious(allocator: Allocator, io: std.Io, install: *const Install) void {
    engine.clearMarker(allocator, io, install, engine.previous_name);
    const previous = install.workPath(allocator, engine.previous_dir_name) catch return;
    defer allocator.free(previous);
    Dir.cwd().deleteTree(io, previous) catch {};
}

const SwapError = error{ SimulatedCrash, SimulatedFailure, InUse, Missing, OutOfMemory } || rename_running.Error || std.Io.Dir.DeleteTreeError || std.Io.Dir.CreateDirPathError;

fn swap(options: Options, steps: *Steps, source: []const u8, back: bool, version_in: []const u8) !void {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    const outgoing = try install.workPath(allocator, outgoing_dir_name);
    defer allocator.free(outgoing);
    const previous = try install.workPath(allocator, engine.previous_dir_name);
    defer allocator.free(previous);

    // Every entry is where it should be before anything moves.
    for (install.names()) |name| {
        if (!try existsIn(allocator, io, install.parent, name)) return error.Missing;
        if (!try existsIn(allocator, io, source, name)) return error.Missing;
    }
    // Going forward, the version kept before is dropped first: when a program
    // of it still runs (Windows will not delete it), nothing has moved yet.
    if (!back) {
        Dir.cwd().deleteTree(io, previous) catch return error.InUse;
        engine.clearMarker(allocator, io, install, engine.previous_name);
    }
    Dir.cwd().deleteTree(io, outgoing) catch return error.InUse;
    try Dir.cwd().createDirPath(io, outgoing);

    try writeJournal(options, "moving", back, version_in, options.current_version);
    var moved: usize = 0;
    moveAll(options, steps, source, outgoing, &moved) catch |err| {
        // A failure while moving puts every entry back; a crash (simulated in
        // tests) leaves them for `recover`.
        if (err != error.SimulatedCrash) {
            undoMoves(options, source, outgoing, moved) catch |undo_err| log.err("putting back a failed swap: {s}", .{@errorName(undo_err)});
            Dir.cwd().deleteTree(io, outgoing) catch {};
            engine.clearMarker(allocator, io, install, journal_name);
        }
        return err;
    };
    // From here the swap is finished, never undone.
    try commit(options, steps, back, version_in, options.current_version);
}

/// Move every entry out of the install and the source's in, counting the
/// renames done in `moved`; then mark the journal "committing".
fn moveAll(options: Options, steps: *Steps, source: []const u8, outgoing: []const u8, moved: *usize) !void {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    var parsed = engine.readMarker(Journal, allocator, io, install, journal_name) orelse return error.Missing;
    defer parsed.deinit();
    for (install.names()) |name| {
        try steps.next();
        try move(allocator, io, install.parent, outgoing, name);
        moved.* += 1;
        try steps.next();
        try move(allocator, io, source, install.parent, name);
        moved.* += 1;
    }
    try steps.next();
    var journal = parsed.value;
    journal.phase = "committing";
    try engine.writeMarker(allocator, io, install, journal_name, journal);
}

/// Put back the first `moved` renames of a swap that failed in this process.
fn undoMoves(options: Options, source: []const u8, outgoing: []const u8, moved: usize) !void {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    var index = moved;
    while (index > 0) {
        index -= 1;
        const name = install.names()[index / 2];
        if (index % 2 == 1) {
            try move(allocator, options.io, install.parent, source, name);
        } else {
            try move(allocator, io, outgoing, install.parent, name);
        }
    }
}

/// The swap's last phase, safe to run again: the outgoing version becomes
/// `previous/`, and the markers say what is where.
fn commit(options: Options, steps: *Steps, back: bool, version_in: []const u8, version_out: []const u8) !void {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    const outgoing = try install.workPath(allocator, outgoing_dir_name);
    defer allocator.free(outgoing);
    const previous = try install.workPath(allocator, engine.previous_dir_name);
    defer allocator.free(previous);

    if (Dir.cwd().access(io, outgoing, .{})) |_| {
        try steps.next();
        try Dir.cwd().deleteTree(io, previous);
        try steps.next();
        try rename_running.rename(allocator, io, outgoing, previous);
    } else |_| {}
    const kept_program = try install.programIn(allocator, previous);
    defer allocator.free(kept_program);
    const digest = try update.hashFile(allocator, io, kept_program);
    const stat = try Dir.cwd().statFile(io, kept_program, .{});
    try steps.next();
    try engine.writeMarker(allocator, io, install, engine.previous_name, engine.Previous{
        .zigame_engine_previous = engine.format_version,
        .version = version_out,
        .sha256 = &digest,
        .size = stat.size,
    });
    engine.clearMarker(allocator, io, install, engine.pending_name);
    if (back) {
        engine.clearMarker(allocator, io, install, engine.trial_name);
    } else {
        const staged = try install.workPath(allocator, engine.staged_dir_name);
        defer allocator.free(staged);
        Dir.cwd().deleteTree(io, staged) catch {};
        try engine.writeMarker(allocator, io, install, engine.trial_name, engine.Trial{
            .zigame_engine_trial = engine.format_version,
            .version = version_in,
        });
        // A newer version is in: the one that went back is history.
        engine.clearMarker(allocator, io, install, engine.went_back_name);
    }
    try steps.next();
    engine.clearMarker(allocator, io, install, journal_name);
}

fn writeJournal(options: Options, phase: []const u8, back: bool, version_in: []const u8, version_out: []const u8) !void {
    try engine.writeMarker(options.allocator, options.io, options.install, journal_name, Journal{
        .zigame_engine_swap = engine.format_version,
        .phase = phase,
        .back = back,
        .version_in = version_in,
        .version_out = version_out,
    });
}

/// A swap a crash cut short: put it back ("moving") or finish it
/// ("committing"). True when there was one.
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
        try commit(options, steps, journal.back, journal.version_in, journal.version_out);
        return true;
    }
    log.warn("putting back the swap to zigame {s} a crash cut short", .{journal.version_in});
    const source = try sourceOf(allocator, install, journal.back, journal.version_in);
    defer allocator.free(source);
    const outgoing = try install.workPath(allocator, outgoing_dir_name);
    defer allocator.free(outgoing);
    var index = install.names().len;
    while (index > 0) {
        index -= 1;
        const name = install.names()[index];
        const live = try existsIn(allocator, io, install.parent, name);
        const out = try existsIn(allocator, io, outgoing, name);
        const waiting = try existsIn(allocator, io, source, name);
        if (live and out and !waiting) {
            try move(allocator, io, install.parent, source, name);
            try move(allocator, io, outgoing, install.parent, name);
        } else if (!live and out and waiting) {
            try move(allocator, io, outgoing, install.parent, name);
        } else if (live and waiting and !out) {
            // Never moved.
        } else {
            log.err("after a cut-short swap, {s} is in none of the places it can be", .{name});
            return error.Damaged;
        }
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

// ─── Going back ──────────────────────────────────────────────────────────────

/// Ask for the previous version at the next swap. Null when none is kept.
pub fn requestGoBack(allocator: Allocator, io: std.Io, install: *const Install) !?Version {
    var parsed = engine.previousVersion(allocator, io, install) orelse return null;
    defer parsed.deinit();
    const previous = parsed.value;
    try engine.writeMarker(allocator, io, install, engine.pending_name, engine.Pending{
        .zigame_engine_update = engine.format_version,
        .version = previous.version,
        .kind = @tagName(install.kind),
        .sha256 = previous.sha256,
        .size = previous.size,
        .back = true,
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
pub fn noteStart(allocator: Allocator, io: std.Io, install: *const Install, current_version: []const u8) StartVerdict {
    var parsed = engine.readMarker(engine.Trial, allocator, io, install, engine.trial_name) orelse return .normal;
    defer parsed.deinit();
    var trial = parsed.value;
    if (trial.zigame_engine_trial != engine.format_version or !std.mem.eql(u8, trial.version, current_version)) {
        engine.clearMarker(allocator, io, install, engine.trial_name);
        return .normal;
    }
    if (trial.starts >= max_failed_starts) return .go_back;
    trial.starts += 1;
    engine.writeMarker(allocator, io, install, engine.trial_name, trial) catch return .on_trial;
    return .on_trial;
}

/// This start lasted (or the editor closed normally): the version on trial is
/// good.
pub fn confirmStart(allocator: Allocator, io: std.Io, install: *const Install, current_version: []const u8) void {
    var parsed = engine.readMarker(engine.Trial, allocator, io, install, engine.trial_name) orelse return;
    defer parsed.deinit();
    if (std.mem.eql(u8, parsed.value.version, current_version)) engine.clearMarker(allocator, io, install, engine.trial_name);
}

/// **Go back by itself**: the version on trial did not start twice. Puts the
/// previous version in place (the caller holds the in-use lock) and leaves
/// `went_back.json` for it to say so. Without a previous version the trial
/// ends, so a start is never stuck on this.
pub fn goBackAfterFailedStarts(options: Options) Result {
    const allocator = options.allocator;
    const io = options.io;
    const install = options.install;
    engine.clearMarker(allocator, io, install, engine.trial_name);
    const to = (requestGoBack(allocator, io, install) catch null) orelse {
        log.err("zigame {s} did not start twice, and no previous version is kept", .{options.current_version});
        return .{ .outcome = .nothing };
    };
    var locked = options;
    locked.lock_held = true;
    const result = applyPending(locked);
    if (result.outcome == .went_back or result.outcome == .msi_handoff) {
        engine.writeMarker(allocator, io, install, engine.went_back_name, engine.WentBack{
            .zigame_engine_went_back = engine.format_version,
            .from = options.current_version,
            .to = to.slice(),
        }) catch {};
    }
    return result;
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
    /// The version that went back by itself, and the one it went back to.
    went_back_from: Version = .{},
    went_back_to: Version = .{},
    /// The person has seen the went-back line.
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
