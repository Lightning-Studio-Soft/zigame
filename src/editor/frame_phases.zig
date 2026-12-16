//! **Where the editor's frame goes**, said in the frame line the editor logs
//! every five seconds (docs/TESTING.md → "The perf monitor").
//!
//! The perf overlay and `get_perf` time the GAME — the tick's systems and the
//! preview's render — and run 2 of the real-game loop (docs/GAME_QUALITY.md)
//! showed what that leaves out: the editor read 10 fps while `get_perf` said
//! the game cost 2.7 ms a frame, and zigame's own agent spent a dozen tool
//! calls switching off shadows, scripts and post-processing before giving up,
//! because nothing said that the chat pane was laying out 2,443 widgets twice
//! a frame. This is that missing line: each part of the editor's frame loop
//! (`src/game.zig`), and inside the two UI passes each pane, as milliseconds a
//! frame over the report's window:
//!
//! ```
//! frame 16.67 ms avg, 60.0 fps over 5.0 s (300 frames), preview 680x496, 310 entities, playing;
//!   ui 4.4 ms (chat 1.8, preview 2.0) · tick 3.0 · render 3.7 · events 0.0 · present 0.5 · waiting 4.1
//! ```
//!
//! `ui` is both passes (the settle pass and the visible one, so a pane's cost
//! there is twice one draw), `tick` the session's fixed steps and the shell's
//! own update, `render` the preview's offscreen render (its CPU side), `present`
//! encoding and submitting the window's frame, and `waiting` the time spent
//! getting the next swapchain image — vsync, or a GPU still busy with the last
//! frame. Pure and allocation-free, so it is held in the fast tier.
const std = @import("std");

/// One part of the editor's frame loop, in the order it runs.
pub const Phase = enum {
    /// OS events, the mailbox and the watcher (`ProjectRuntime.pump`), drops.
    events,
    /// Both UI passes: the settle pass and the visible one.
    ui,
    /// The session's fixed steps and the shell's update.
    tick,
    /// The preview's offscreen render.
    render,
    /// Acquiring the next swapchain image.
    waiting,
    /// Ending the UI pass, encoding and submitting, presenting.
    present,
};

/// A pane whose share of the UI passes is reported on its own.
pub const Pane = enum { chat, preview };

const phase_count = std.enums.values(Phase).len;
const pane_count = std.enums.values(Pane).len;

/// Seconds spent per phase and per pane since the last `reset`.
pub const FramePhases = struct {
    seconds: [phase_count]f64 = @splat(0),
    pane_seconds: [pane_count]f64 = @splat(0),
    /// The frame being drawn, phase by phase, until `takeFrame` hands it to
    /// the pacing line (`harness/pacing.zig`), which keeps the worst frame's.
    frame_seconds: [phase_count]f64 = @splat(0),

    /// `seconds` more spent in `phase` (a negative or NaN span is ignored).
    pub fn add(self: *FramePhases, phase: Phase, seconds: f64) void {
        if (seconds > 0) {
            self.seconds[@backingInt(phase)] += seconds;
            self.frame_seconds[@backingInt(phase)] += seconds;
        }
    }

    /// This frame's phases in nanoseconds, in `Phase` order, and a fresh
    /// frame started.
    pub fn takeFrame(self: *FramePhases) [phase_count]u64 {
        var result: [phase_count]u64 = undefined;
        for (self.frame_seconds, &result) |seconds, *ns| ns.* = @intFromFloat(@max(seconds, 0) * 1e9);
        self.frame_seconds = @splat(0);
        return result;
    }

    /// `seconds` more of the UI passes spent drawing `pane`.
    pub fn addPane(self: *FramePhases, pane: Pane, seconds: f64) void {
        if (seconds > 0) self.pane_seconds[@backingInt(pane)] += seconds;
    }

    /// Milliseconds a frame spent in `phase` over `frames` frames.
    pub fn msPerFrame(self: *const FramePhases, phase: Phase, frames: u32) f64 {
        return perFrame(self.seconds[@backingInt(phase)], frames);
    }

    /// Milliseconds a frame the UI passes spent drawing `pane`.
    pub fn paneMsPerFrame(self: *const FramePhases, pane: Pane, frames: u32) f64 {
        return perFrame(self.pane_seconds[@backingInt(pane)], frames);
    }

    /// Start a new window (the frame in progress keeps its split).
    pub fn reset(self: *FramePhases) void {
        const frame = self.frame_seconds;
        self.* = .{};
        self.frame_seconds = frame;
    }

    /// The report over `frames` frames, for a `{f}` in a log line.
    pub fn report(self: *const FramePhases, frames: u32) Report {
        return .{ .phases = self, .frames = frames };
    }
};

fn perFrame(seconds: f64, frames: u32) f64 {
    if (frames == 0) return 0;
    return seconds * 1000.0 / @as(f64, @floatFromInt(frames));
}

/// `ui 4.4 ms (chat 1.8, preview 2.0) · tick 3.0 · render 3.7 · events 0.0 ·
/// present 0.5 · waiting 4.1`.
pub const Report = struct {
    phases: *const FramePhases,
    frames: u32,

    pub fn format(self: Report, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const phases = self.phases;
        const frames = self.frames;
        try writer.print("ui {d:.1} ms (chat {d:.1}, preview {d:.1})", .{
            phases.msPerFrame(.ui, frames),
            phases.paneMsPerFrame(.chat, frames),
            phases.paneMsPerFrame(.preview, frames),
        });
        inline for (.{ Phase.tick, Phase.render, Phase.events, Phase.present, Phase.waiting }) |phase| {
            try writer.print(" · {s} {d:.1}", .{ @tagName(phase), phases.msPerFrame(phase, frames) });
        }
    }
};

test {
    _ = @import("frame_phases_tests.zig");
}
