//! **A window the compositor stopped drawing never stops the frame loop**
//! (`frame_gate.zig`; docs/RENDERING.md → "The surface, per platform").
//!
//! The editor on a hidden sway workspace waited forever inside the driver's
//! present and answered no agent call. These
//! tests hand the gate a compositor that never draws — the fake presenter —
//! and one that draws at once, and count what each frame waited.
const std = @import("std");
const FrameGate = @import("frame_gate.zig").FrameGate;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A compositor that draws when told to: `drawn` says whether the frame it
/// was asked about has been drawn. Records every request and every wait.
const Compositor = struct {
    drawn: bool = false,
    requests: u32 = 0,
    waits: u32 = 0,
    longest_wait_ms: u32 = 0,
    deinits: u32 = 0,

    fn request(ctx: *anyopaque) bool {
        const self: *Compositor = @ptrCast(@alignCast(ctx));
        self.requests += 1;
        return true;
    }

    fn wait(ctx: *anyopaque, timeout_ms: u32) bool {
        const self: *Compositor = @ptrCast(@alignCast(ctx));
        self.waits += 1;
        self.longest_wait_ms = @max(self.longest_wait_ms, timeout_ms);
        return self.drawn;
    }

    fn deinit(ctx: *anyopaque) void {
        const self: *Compositor = @ptrCast(@alignCast(ctx));
        self.deinits += 1;
    }

    fn gate(self: *Compositor) FrameGate {
        return .{ .source = .{ .ctx = self, .request = request, .wait = wait, .deinit = deinit } };
    }
};

test "a window the compositor stopped drawing takes no image, and each frame waits at most wait_ms" {
    // A hidden sway workspace: the frame presented before the switch is
    // never drawn, and nothing ever says so.
    var compositor: Compositor = .{};
    var gate = compositor.gate();
    defer gate.deinit();

    try expect(gate.mayDraw());
    gate.presenting();
    try expectEqual(@as(u32, 1), compositor.requests);

    // The loop goes round: every frame is refused, none waits past the cap,
    // and no frame asks again for a frame it never presented.
    for (0..30) |_| try expect(!gate.mayDraw());
    try expectEqual(@as(u32, 30), compositor.waits);
    try expect(compositor.longest_wait_ms <= FrameGate.wait_ms);
    try expect(compositor.longest_wait_ms > 0);
    try expectEqual(@as(u32, 1), compositor.requests);

    // The workspace is shown: the compositor draws the old frame and says
    // so, and the next frame takes an image.
    compositor.drawn = true;
    try expect(gate.mayDraw());
    try expect(gate.mayDraw());
    try expectEqual(@as(u32, 31), compositor.waits);
}

test "a window being drawn waits for the compositor's word each frame, and the first frame waits for nothing" {
    var compositor: Compositor = .{ .drawn = true };
    var gate = compositor.gate();
    defer gate.deinit();

    try expect(gate.mayDraw());
    try expectEqual(@as(u32, 0), compositor.waits);
    for (0..5) |_| {
        gate.presenting();
        try expect(gate.mayDraw());
    }
    try expectEqual(@as(u32, 5), compositor.requests);
    try expectEqual(@as(u32, 5), compositor.waits);
}

test "no source (not Wayland) and a request that could not be made leave the gate open" {
    var open: FrameGate = .{};
    open.presenting();
    for (0..3) |_| try expect(open.mayDraw());

    const Refusing = struct {
        fn request(_: *anyopaque) bool {
            return false;
        }
        fn wait(_: *anyopaque, _: u32) bool {
            unreachable;
        }
        fn deinit(_: *anyopaque) void {}
    };
    var unused: u8 = 0;
    var refused: FrameGate = .{ .source = .{ .ctx = &unused, .request = Refusing.request, .wait = Refusing.wait, .deinit = Refusing.deinit } };
    defer refused.deinit();
    refused.presenting();
    try expect(refused.mayDraw());
}

test "the gate gives its source back once" {
    var compositor: Compositor = .{};
    var gate = compositor.gate();
    gate.deinit();
    gate.deinit();
    try expectEqual(@as(u32, 1), compositor.deinits);
}
