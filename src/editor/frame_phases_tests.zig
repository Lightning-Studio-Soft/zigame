//! The editor's frame by phase (`frame_phases.zig`): what the five-second
//! frame line says, from known spans.
const std = @import("std");
const frame_phases = @import("frame_phases.zig");

const FramePhases = frame_phases.FramePhases;

test "the frame line names each phase and each pane in milliseconds a frame" {
    var phases: FramePhases = .{};
    // 300 frames of run 2's editor before the transcript was windowed: the
    // chat 38 ms of the two UI passes, the preview 2.
    for (0..300) |_| {
        phases.add(.events, 0.00004);
        phases.add(.ui, 0.041);
        phases.addPane(.chat, 0.038);
        phases.addPane(.preview, 0.002);
        phases.add(.tick, 0.0066);
        phases.add(.render, 0.004);
        phases.add(.waiting, 0.00004);
        phases.add(.present, 0.0006);
    }
    try std.testing.expectApproxEqAbs(@as(f64, 38), phases.paneMsPerFrame(.chat, 300), 0.001);
    var buffer: [256]u8 = undefined;
    const line = try std.fmt.bufPrint(&buffer, "{f}", .{phases.report(300)});
    try std.testing.expectEqualStrings(
        "ui 41.0 ms (chat 38.0, preview 2.0) · tick 6.6 · render 4.0 · events 0.0 · present 0.6 · waiting 0.0",
        line,
    );
}

test "no frames, a negative span and a reset all read as nothing spent" {
    var phases: FramePhases = .{};
    phases.add(.ui, -1);
    phases.add(.tick, std.math.nan(f64));
    phases.addPane(.chat, -0.5);
    try std.testing.expectEqual(@as(f64, 0), phases.msPerFrame(.ui, 10));
    try std.testing.expectEqual(@as(f64, 0), phases.msPerFrame(.tick, 10));
    try std.testing.expectEqual(@as(f64, 0), phases.paneMsPerFrame(.chat, 10));
    phases.add(.render, 0.5);
    try std.testing.expectEqual(@as(f64, 0), phases.msPerFrame(.render, 0));
    phases.reset();
    try std.testing.expectEqual(@as(f64, 0), phases.msPerFrame(.render, 1));
}

test "a frame's own split is taken once, for the pacing line's worst frame, and survives a window reset" {
    var phases: FramePhases = .{};
    phases.add(.ui, 0.004);
    phases.add(.render, 0.003);
    phases.add(.waiting, 0.010);
    // The report window closes mid-frame: the frame keeps what it spent.
    phases.reset();
    phases.add(.present, 0.001);
    const frame = phases.takeFrame();
    try std.testing.expectEqual(@as(u64, 4_000_000), frame[@backingInt(frame_phases.Phase.ui)]);
    try std.testing.expectEqual(@as(u64, 10_000_000), frame[@backingInt(frame_phases.Phase.waiting)]);
    try std.testing.expectEqual(@as(u64, 1_000_000), frame[@backingInt(frame_phases.Phase.present)]);
    // …and the next frame starts from nothing.
    const next = phases.takeFrame();
    for (next) |ns| try std.testing.expectEqual(@as(u64, 0), ns);
    // The window's totals are the window's: only what came after the reset.
    try std.testing.expectApproxEqAbs(@as(f64, 1), phases.msPerFrame(.present, 1), 1e-9);
    try std.testing.expectEqual(@as(f64, 0), phases.msPerFrame(.ui, 1));
}
