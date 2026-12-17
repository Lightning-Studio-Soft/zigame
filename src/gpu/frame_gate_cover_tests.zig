//! **A window another window covers keeps its loop turning** (docs/RENDERING.md
//! → "The surface, per platform").
//!
//! An editor whose window a Play window covered whole stopped answering its
//! agent for the 25 s the Play window was open (measured before the frame gate): a compositor draws no
//! frame of a window nobody can see, covered as much as on a hidden workspace,
//! and never says so. The gate (`frame_gate.zig`) waits for that word at most
//! `FrameGate.wait_ms`, so the loop goes round to its mailbox whatever the
//! window does.
//!
//! It opens two real windows, one over the other, so it runs only on a
//! compositor of its own: `ZIGAME_PRIVATE_WAYLAND=1` with `WAYLAND_DISPLAY` at
//! a private headless sway (docs/TESTING.md). Anywhere else it is skipped and nothing is shown.
const std = @import("std");
const builtin = @import("builtin");
const sdl3 = @import("sdl3");
const window_sdl3 = @import("../platform/window_sdl3.zig");
const device_mod = @import("device.zig");
const FrameGate = @import("frame_gate.zig").FrameGate;
const blocking_io = @import("../util/blocking_io.zig");

const expect = std.testing.expect;

fn nowMs() i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(blocking_io.io(), .awake).nanoseconds, std.time.ns_per_ms));
}

const Turn = struct { ms: i64, drew: bool };

/// One turn of a host's loop: its events, then a frame when the window may
/// take an image. How long it took, and whether it drew.
fn turn(gpu: *device_mod.GpuDevice) Turn {
    const start = nowMs();
    sdl3.events.pump();
    const drew = if (gpu.currentTexture()) |_| blk: {
        gpu.present();
        break :blk true;
    } else false;
    return .{ .ms = nowMs() - start, .drew = drew };
}

/// Turns `gpu` for `turns` loop turns (drawing `also` each turn too, as the
/// window over it does); the number that drew and the longest.
fn run(gpu: *device_mod.GpuDevice, also: ?*device_mod.GpuDevice, turns: usize) struct { drew: usize, longest_ms: i64 } {
    var drew: usize = 0;
    var longest: i64 = 0;
    for (0..turns) |_| {
        if (also) |other| _ = turn(other);
        const one = turn(gpu);
        if (one.drew) drew += 1;
        longest = @max(longest, one.ms);
    }
    return .{ .drew = drew, .longest_ms = longest };
}

fn privateCompositor() bool {
    if (comptime builtin.os.tag != .linux) return false;
    const text = std.testing.environ.getAlloc(std.testing.allocator, "ZIGAME_PRIVATE_WAYLAND") catch return false;
    defer std.testing.allocator.free(text);
    return std.mem.eql(u8, text, "1");
}

test "Wayland: a window another one covers draws nothing while covered, none of its loop turns waits past the gate's cap, and it draws again uncovered" {
    if (!privateCompositor()) return error.SkipZigTest;
    window_sdl3.startSdl(.{ .video = true }) catch return error.SkipZigTest;
    defer sdl3.quit(.{ .video = true });

    // The editor: shown, and drawn at the compositor's refresh.
    const under_handle = try sdl3.video.Window.init("zigame covered window test", 640, 400, .{});
    defer under_handle.deinit();
    var under_window = window_sdl3.Window{ .handle = under_handle };
    var under = try device_mod.GpuDevice.init(&under_window);
    defer under.deinit();
    if (!under.wayland_surface) return error.SkipZigTest;
    try expect(under.frame_gate.source != null);
    const shown = run(&under, null, 30);
    try expect(shown.drew >= 25);
    try expect(!under.unseen);

    // The Play window, over it and the size of the screen: the compositor
    // stops drawing the editor, and the editor's loop keeps turning.
    const over_handle = try sdl3.video.Window.init("zigame covering window test", 640, 400, .{ .fullscreen = true });
    var over_window = window_sdl3.Window{ .handle = over_handle };
    var over = device_mod.GpuDevice.init(&over_window) catch |err| {
        over_handle.deinit();
        return err;
    };
    var over_open = true;
    defer if (over_open) {
        over.deinit();
        over_handle.deinit();
    };
    // Both loops turn while the Play window is mapped and drawn.
    _ = run(&over, &under, 10);
    const covered_turns = 20;
    const start = nowMs();
    const covered = run(&under, &over, covered_turns);
    const covered_ms = nowMs() - start;
    std.debug.print("covered: {d} of {d} turns drew, the longest took {d} ms, {d} ms in all\n", .{ covered.drew, covered_turns, covered.longest_ms, covered_ms });
    try expect(covered.drew == 0);
    try expect(under.unseen);
    // About the cap, never forever: ten caps is far past any machine's late
    // wake-up and far short of a turn that waits for the compositor.
    try expect(covered.longest_ms < FrameGate.wait_ms * 10);

    // The Play window closes: drawn again at once.
    over_open = false;
    over.deinit();
    over_handle.deinit();
    const uncovered = run(&under, null, 30);
    try expect(uncovered.drew >= 25);
    try expect(!under.unseen);
}
