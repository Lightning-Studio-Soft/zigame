//! **The updater window's door** (docs/PACKAGING.md → "The updater window"):
//! what the edges of an editor session (`update_engine_run.zig`) and
//! `update finish-msi` ask of the small window that shows an install, a Go
//! back or the return after failed starts. The window itself
//! (`src/updater/window.zig`) draws on the CPU and is set by the command line;
//! a test hands a fake that records what it was asked. The window is a view of
//! the swap and the handover, never a second way to update: with no door, or
//! no display, everything runs exactly as it does with one.
const std = @import("std");
const engine = @import("update_engine.zig");
const swap = @import("update_engine_swap.zig");
const handover = @import("update_engine_handover.zig");
const engine_release = @import("engine_release.zig");

/// A version's text, kept by value.
pub const Version = engine_release.Version;

/// One step of what the window shows, in the order the work reaches them.
pub const Step = enum {
    /// MSI: waiting for every editor of the install to close.
    wait_close,
    /// The download, against the signed list kept with it (its signature and
    /// its SHA-256).
    verify,
    /// The download unpacked beside the install.
    unpack,
    /// The program in it, for this system; on macOS the app's signature,
    /// Gatekeeper and team.
    check,
    /// Going back: the kept version is still what was kept.
    check_kept,
    /// MSI: Windows Installer installs it.
    msi_install,
    /// The swap itself.
    place,
    /// The new program starts, and the window waits for its window.
    start,
};

/// What the work tells as it goes. Called on the worker's thread.
pub const Progress = struct {
    context: *anyopaque,
    tell_fn: *const fn (context: *anyopaque, step: Step) void,

    pub fn tell(self: Progress, step: Step) void {
        self.tell_fn(self.context, step);
    }
};

/// Tell `step` when there is someone to tell.
pub fn tell(progress: ?Progress, step: Step) void {
    if (progress) |told| told.tell(step);
}

/// What the window is about.
pub const Job = enum {
    /// A newer version goes in.
    update,
    /// The person's Go back: the kept version goes back in.
    go_back,
    /// The version on trial closed at start `swap.max_failed_starts` times,
    /// so the kept one goes back in by itself.
    went_back_by_itself,
    /// An MSI install's update, through Windows Installer.
    msi_update,
};

pub const Opening = struct {
    job: Job,
    kind: engine.Kind,
    /// The version in place now.
    from: Version = .{},
    /// The version going in.
    to: Version = .{},
};

/// Why the window shows a failure instead of closing.
pub const Failure = union(enum) {
    /// The swap did not put it in place; the version that was in place still is.
    swap: swap.Outcome,
    /// The new program could not be started at all.
    not_started,
    /// It started and ended before its first frame (closed or crashed).
    exited,
    /// It has not shown a frame after `handover.wait_seconds`.
    too_long,
};

/// The person's answer to a failure. **Open release page** is the window's
/// own and is not an answer: the window stays.
pub const Choice = enum { close, go_back };

/// How a handover ended.
pub const Handed = union(enum) {
    /// The new editor's window is up: the updater window closed.
    shown,
    /// It never showed, and the person chose.
    chose: Choice,
};

/// Work the window runs on a worker thread while it draws: the swap, or
/// Windows Installer. `io` is the worker's own.
pub const Work = struct {
    context: *anyopaque,
    run_fn: *const fn (context: *anyopaque, io: std.Io, progress: Progress) void,
};

pub const Door = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Show the window for `opening` (or show it anew for another job).
        /// False when no window can show (no display): go on without one.
        open: *const fn (context: *anyopaque, opening: Opening) bool,
        /// Run `work` while the window draws the steps it tells; returns when
        /// it has ended.
        run: *const fn (context: *anyopaque, work: Work) void,
        /// The step the caller itself reached (on the window's thread).
        step: *const fn (context: *anyopaque, step: Step) void,
        /// Show `failure` in plain words, with Go back when `kept` names a
        /// version to go back to, and wait for the person's choice.
        fail: *const fn (context: *anyopaque, failure: Failure, kept: Version) Choice,
        /// Wait for the program started with `ticket` to show its window,
        /// then close. One that does not is a failure the window shows.
        hand_over: *const fn (context: *anyopaque, ticket: *const handover.Ticket, kept: Version) Handed,
        /// Close the window.
        close: *const fn (context: *anyopaque) void,
    };

    pub fn open(self: Door, opening: Opening) bool {
        return self.vtable.open(self.context, opening);
    }

    pub fn run(self: Door, work: Work) void {
        self.vtable.run(self.context, work);
    }

    pub fn step(self: Door, reached: Step) void {
        self.vtable.step(self.context, reached);
    }

    pub fn fail(self: Door, failure: Failure, kept: Version) Choice {
        return self.vtable.fail(self.context, failure, kept);
    }

    pub fn handOver(self: Door, ticket: *const handover.Ticket, kept: Version) Handed {
        return self.vtable.hand_over(self.context, ticket, kept);
    }

    pub fn close(self: Door) void {
        self.vtable.close(self.context);
    }
};

/// The door the command line sets for this process (`src/updater/window.zig`);
/// null in a test, and in a build with no window.
pub var current: ?Door = null;
