//! A sign-in from Settings that does not go well: what the panel says and offers then. The
//! ways that go well are clicked through in `accounts_settings_tests.zig`.
const std = @import("std");
const sign_in_panel = @import("sign_in_panel.zig");
const Patience = @import("../harness/patience.zig").Patience;
const setup_stand_ins = @import("../agent/setup_stand_ins.zig");
const StandIn = setup_stand_ins.StandIn;

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn waitForEnd(panel: *sign_in_panel.Panel) !void {
    var patience: Patience = .start(io, "the end of the sign-in");
    while (panel.step != .ended) {
        _ = panel.pump();
        _ = patience.due();
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
}

test "sign-in panel: closed in the browser it ends without an account; signed out where nobody was, it says so" {
    var computer = try StandIn.init();
    defer computer.deinit();
    try computer.put(.claude, .{ .version = "2.1.357 (Claude Code)", .signed_in = false, .login = .refused });
    const program = try std.fs.path.join(computer.arena.allocator(), &.{ computer.bin, setup_stand_ins.nameOf(.claude) });
    {
        const panel = try sign_in_panel.Panel.start(allocator, .claude, "claude", "Claude Code", program, null, false);
        defer panel.destroy();
        try expect(panel.isOf("claude") and !panel.isOf("claude-2"));
        try waitForEnd(panel);
        try expectEqual(.no_account, panel.step.ended);
    }
    {
        // A login that ran out leaves credentials behind that still say "signed in".
        try computer.signIn(.claude);
        defer computer.signOut(.claude);
        const panel = try sign_in_panel.Panel.start(allocator, .claude, "claude", "Claude Code", program, null, false);
        defer panel.destroy();
        try waitForEnd(panel);
        try expectEqual(.no_account, panel.step.ended);
    }
    const panel = try sign_in_panel.Panel.start(allocator, .claude, "claude", "Claude Code", program, null, true);
    defer panel.destroy();
    try waitForEnd(panel);
    try expectEqual(.signed_out, panel.step.ended);
}
