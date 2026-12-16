//! **Startup, as a timeline** (docs/TESTING.md → "Targets": startup under a
//! second): where the time goes between the process starting and the first
//! frame on screen, in the phases a game window passes through — the session
//! (the command line, the project, the scene), the window, the GPU device,
//! the renderer's pipelines and fonts, the game's start (its scripts and
//! bodies) and the first frame itself.
//!
//! `zigame run` and a packaged game print it once, at info level:
//!
//! ```
//! startup: 612 ms to the first frame (session 41 · window 38 · gpu 210 · renderer 250 · start 12 · frame 61)
//! ```
//!
//! and hand it back in the run's `Summary`, so a test or a script reads the
//! number instead of guessing. Pure — marks and formatting, no clock of its
//! own: the host hands it timestamps.
const std = @import("std");
const builtin = @import("builtin");

/// The build mode a binary was compiled in (`builtin.mode`'s type).
pub const Mode = @TypeOf(builtin.mode);

/// **What a build mode means for a player**, in one sentence, or null for a
/// release mode. `zigame run` logs it once and `zigame build` prints it under
/// the package, because the same executable is the engine and every game it
/// packages (docs/PACKAGING.md → "The launcher rule"): a Debug `zigame` makes a
/// Debug game, several times slower a frame and much larger, and the fix is
/// the ReleaseFast profile (`zig build -Doptimize=ReleaseFast`).
pub fn modeNote(mode: Mode) ?[]const u8 {
    return switch (mode) {
        .debug => "this is a Debug build of zigame, and so is any game it runs or packages: frames cost several times a release build's and the launcher is much larger. Build with `zig build -Doptimize=ReleaseFast` for what a player gets (docs/TESTING.md -> \"Targets\")",
        .safe => "this is a ReleaseSafe build of zigame: safety checks cost frame time a player does not need to pay. `zig build -Doptimize=ReleaseFast` is the profile to ship",
        .fast, .small => null,
    };
}

/// The phases, in the order a window passes through them.
pub const Phase = enum {
    /// Process start to the window host being called: the command line, the
    /// project opened, the default scene loaded.
    session,
    /// The video subsystem and the OS window.
    window,
    /// The GPU instance, adapter, device and surface.
    gpu,
    /// The renderer's pipelines, the HUD's fonts and their GPU objects.
    renderer,
    /// `Session.startGame`: the scripts loaded, the bodies built, the first screen.
    start,
    /// The first loop iteration: its tick, its render, its present.
    frame,
};

const phase_count = @typeInfo(Phase).@"enum".field_names.len;

/// **When the process started**, on the `.awake` clock, in nanoseconds: set by
/// the executable's `main` before anything else runs (`src/main.zig`), read by
/// the window host when it builds the timeline. Null in any other program (a
/// test, a game hosting the engine), where the host starts the clock itself.
/// The one process-wide value this file keeps; written once, before any thread.
pub var process_started_ns: ?i96 = null;

/// A run's startup: nanoseconds per phase, filled in order by `mark`.
pub const Timeline = struct {
    /// Nanoseconds each phase took (0 until it is marked).
    phases: [phase_count]u64 = @splat(0),
    /// When the current phase started (the process start, then each mark).
    last_ns: i96 = 0,
    /// The next phase `mark` closes; `phase_count` once the first frame is in.
    next: usize = 0,

    /// A timeline whose clock started at `started_ns` (the process start, or
    /// the earliest moment the host knows of).
    pub fn begin(started_ns: i96) Timeline {
        return .{ .last_ns = started_ns };
    }

    /// Close `phase` at `now_ns`. Phases are closed in order; a phase marked
    /// out of order (or twice) is ignored rather than trusted.
    pub fn mark(self: *Timeline, phase: Phase, now_ns: i96) void {
        const index = @backingInt(phase);
        if (index != self.next) return;
        const elapsed = now_ns - self.last_ns;
        self.phases[index] = if (elapsed > 0) @intCast(elapsed) else 0;
        self.last_ns = now_ns;
        self.next += 1;
    }

    /// Whether every phase up to the first frame has been marked.
    pub fn complete(self: *const Timeline) bool {
        return self.next == phase_count;
    }

    pub fn phaseMs(self: *const Timeline, phase: Phase) f64 {
        return nsToMs(self.phases[@backingInt(phase)]);
    }

    /// Process start to the first frame, in milliseconds (the phases so far).
    pub fn totalMs(self: *const Timeline) f64 {
        var total: u64 = 0;
        for (self.phases) |value| total += value;
        return nsToMs(total);
    }

    /// The phase that took longest (what to fix first).
    pub fn slowest(self: *const Timeline) Phase {
        var best: Phase = .session;
        inline for (@typeInfo(Phase).@"enum".field_names) |field_name| {
            const phase = @field(Phase, field_name);
            if (self.phases[@backingInt(phase)] > self.phases[@backingInt(best)]) best = phase;
        }
        return best;
    }

    /// `612 ms to the first frame (session 41 · window 38 · …)`.
    pub fn write(self: *const Timeline, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d:.0} ms to the first frame (", .{self.totalMs()});
        inline for (@typeInfo(Phase).@"enum".field_names, 0..) |field_name, index| {
            if (index > 0) try writer.writeAll(" · ");
            try writer.print("{s} {d:.0}", .{ field_name, self.phaseMs(@field(Phase, field_name)) });
        }
        try writer.writeAll(")");
    }
};

fn nsToMs(nanoseconds: u64) f64 {
    return @as(f64, @floatFromInt(nanoseconds)) / 1_000_000.0;
}

test {
    _ = @import("startup_tests.zig");
}
