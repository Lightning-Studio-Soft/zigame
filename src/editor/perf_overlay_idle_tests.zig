//! **Editor idle** (docs/TESTING.md → "Targets": under 1 ms a frame): the
//! whole shell — chat, the live 3-D preview, the glass surfaces — over the
//! sandbox template, stopped, nobody touching anything.
//!
//! Two kinds of assertion, the pattern for any wall-clock target here:
//!
//! - **What an idle frame must not do**, asserted everywhere, because it is a
//!   count: it writes nothing to the world (`World.write_revision` holds
//!   still), so the preview's world-matrix pass takes no snapshot; and the UI's
//!   hundred-odd draws reach the GPU in a handful of queue writes, not two per
//!   draw.
//! - **What it costs**, measured and printed in a release build, asserted on a
//!   machine whose clock is a budget (`bench.clockVerdict`). A Debug frame of
//!   the editor is several times a release one, so there nothing is timed.
//!
//! **The 1 ms target is met** (2026-09-26, ReleaseFast, RTX 4080): 0.55 ms a
//! frame, from 0.93-1.01 ms, old and new binaries run alternately on the same
//! quiet machine. The panes' pass went from 0.62 to 0.28 ms, and almost all of
//! it was two defects in the design system's frame rather than layout work:
//! dvui's wgpu backend wrote every draw's vertices, indices and rounded rect with
//! a queue write of its own (257 for 154 draws, each a staging allocation inside
//! wgpu-native), and FreeType was asked to kern every glyph pair of text set in
//! a face with no `kern` table to read. The 3-D preview is ~0.15 ms of what is
//! left and the UI encoder's submit ~0.15.
//!
//! The clock is read as the BEST of `batches` runs of `batch_frames` frames,
//! with the median printed beside it: another worktree compiling on the same
//! machine moved a single 120-frame run of unchanged code from 0.56 to 1.3 ms
//! (and the old code from 0.95 to 1.87), and a contended batch says nothing
//! about what the frame costs.
const std = @import("std");
const builtin = @import("builtin");
const ops_mod = @import("../ops/ops.zig");
const ui_dump = @import("ui_dump.zig");
const bench = @import("../harness/bench.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;

/// The target, in milliseconds of CPU a frame (Phase 18).
const idle_target_ms: f64 = 1.0;
/// Timed runs, and the frames in each.
const batches: usize = 5;
const batch_frames: usize = 48;

/// The idle shell over a fresh sandbox project: a session and the harness
/// run drawing both panes at 1.75, live preview on and settled.
const IdleShell = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    run: ui_dump.Run,

    fn open(self: *IdleShell) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(std.testing.io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(self.root);
        var project = try Project.createWithOptions(allocator, self.root, "sandbox3d", "Idle", .{ .git = false });
        project.deinit();
        self.session = try Session.open(allocator, blocking_io.io(), self.root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        self.run = try ui_dump.Run.open(allocator, self.session, .shell, 1.75, .rest);
        // The drawing is what is timed and counted here.
        self.run.harness.drawn = true;
    }

    fn close(self: *IdleShell) void {
        self.run.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Milliseconds a frame: the best batch and the median one.
    const Timing = struct { best: f64, median: f64 };

    fn time(self: *IdleShell) !Timing {
        const io = blocking_io.io();
        var samples: [batches]f64 = undefined;
        for (&samples) |*sample| {
            const started: std.Io.Timestamp = .now(io, .awake);
            try self.run.settle(batch_frames);
            const elapsed: f64 = @floatFromInt(started.durationTo(.now(io, .awake)).toNanoseconds());
            sample.* = elapsed / @as(f64, @floatFromInt(batch_frames)) / std.time.ns_per_ms;
        }
        std.mem.sort(f64, &samples, {}, std.sort.asc(f64));
        return .{ .best = samples[0], .median = samples[batches / 2] };
    }
};

test "an idle editor frame writes nothing to the world and is held to the 1 ms target" {
    var idle: IdleShell = undefined;
    idle.open() catch |err| switch (err) {
        error.NoGpu => return error.SkipZigTest,
        else => return err,
    };
    defer idle.close();

    const release = builtin.mode != .debug;
    // The panes alone first (the "preparing preview" placeholder where the
    // picture goes), for the split the report prints.
    const panes: IdleShell.Timing = if (release) try idle.time() else undefined;

    // The real picture every frame, as the editor draws it.
    idle.run.scene.live_preview = true;
    try idle.run.settle(ui_dump.Run.settle_frames);

    const world_matrices = &idle.run.scene.preview.scene.renderer.world_matrices;
    const revision = idle.session.world.write_revision;
    const snapshots = world_matrices.snapshots;

    const frame: IdleShell.Timing = if (release) try idle.time() else undefined;
    if (!release) {
        // A few whole frames, then what writes only now and then: it is met in
        // frames that draw nothing, and a last whole one looks for a snapshot.
        try idle.run.settle(8);
        idle.run.harness.drawn = false;
        idle.run.scene.renders = .when_drawn;
        try idle.run.settle(240);
        idle.run.harness.drawn = true;
        try idle.run.settle(1);
    }

    // Nobody touched anything: nothing wrote to the world, and the preview's
    // pass never looked past the revision.
    try std.testing.expectEqual(revision, idle.session.world.write_revision);
    try std.testing.expectEqual(snapshots, world_matrices.snapshots);

    if (!release) return;
    const verdict = bench.clockVerdict();
    const line = idle_target_ms;
    std.debug.print("editor idle: {d:.3} ms a frame, best of {d} x {d} frames (median {d:.3}; the panes alone {d:.3}, median {d:.3}; shell at 1.75, glass on, live preview; {s} build; target {d:.1} ms, {s}; asserted against {d:.1} ms{s}{s})\n", .{
        frame.best,
        batches,
        batch_frames,
        frame.median,
        panes.best,
        panes.median,
        @tagName(builtin.mode),
        idle_target_ms,
        if (frame.best < idle_target_ms) "met" else "missed",
        line,
        if (verdict.trusted) "" else ", not asserted: ",
        verdict.reason,
    });
    if (verdict.trusted) try std.testing.expect(frame.best < line);
}

test "an idle editor frame uploads its whole UI in a handful of queue writes" {
    var idle: IdleShell = undefined;
    idle.open() catch |err| switch (err) {
        error.NoGpu => return error.SkipZigTest,
        else => return err,
    };
    defer idle.close();
    idle.run.scene.live_preview = true;
    try idle.run.settle(ui_dump.Run.settle_frames);

    // One more frame, read back: the counts are this frame's (`begin` resets
    // them), and a steady UI uploads no textures.
    try idle.run.settle(1);
    const renderer = &idle.run.harness.overlay.renderer;
    std.debug.print("idle frame: {d} draw calls, {d} queue writes\n", .{ renderer.draw_calls, renderer.queue_writes });
    // A hundred-odd draws — text runs, icons, rounded rects — and their
    // vertices, indices and SDF instances go up in one write per buffer. It
    // was two writes per triangle draw and one per rect.
    try std.testing.expect(renderer.draw_calls > 100);
    try std.testing.expect(renderer.queue_writes <= 3);
}
