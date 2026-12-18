//! Tests for the handover (`update_engine_handover.zig`): the updater window's
//! ticket, read as the editor it started takes it, shows a frame, or ends
//! without one. Both sides run in this process, on a temp install.
const std = @import("std");
const engine = @import("update_engine.zig");
const handover = @import("update_engine_handover.zig");
const testing_support = @import("update_engine_testing.zig");

const Sandbox = testing_support.Sandbox;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "the window's ticket reads waiting, then opening, then shown as the new editor takes it and shows a frame" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_folder, "1.2.0");
    defer install.deinit(allocator);
    var ticket = try handover.Ticket.create(allocator, io, &install);
    defer ticket.deinit(allocator, io);
    try expectEqual(handover.State.waiting, ticket.check(allocator, io));

    var taken = handover.Taken.take(allocator, io, &install, &ticket.token).?;
    try expectEqual(handover.State.opening, ticket.check(allocator, io));
    // A second taker (another program given the same token) gets nothing.
    try expect(handover.Taken.take(allocator, io, &install, &ticket.token) == null);

    taken.shown(allocator, io);
    try expectEqual(handover.State.shown, ticket.check(allocator, io));
}

test "an editor that takes the ticket and ends before its first frame reads as ended at start" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .windows_folder, "1.2.0");
    defer install.deinit(allocator);
    var ticket = try handover.Ticket.create(allocator, io, &install);
    defer ticket.deinit(allocator, io);
    var taken = handover.Taken.take(allocator, io, &install, &ticket.token).?;
    // The process ends (a crash lets go of the lock the same way).
    taken.release(allocator, io);
    try expectEqual(handover.State.exited, ticket.check(allocator, io));
}

test "a ticket the window gave up on, or one never made, is not taken" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var install = try testing_support.installed(&sandbox, .linux_appimage, "1.2.0");
    defer install.deinit(allocator);
    var ticket = try handover.Ticket.create(allocator, io, &install);
    const token = ticket.token;
    ticket.deinit(allocator, io);
    try expect(handover.Taken.take(allocator, io, &install, &token) == null);
    const never: handover.Token = @splat('0');
    try expect(handover.Taken.take(allocator, io, &install, &never) == null);
}

test "only 32 lowercase hex digits are a token: a path in the variable names no file" {
    try expect(handover.parseToken("0123456789abcdef0123456789abcdef") != null);
    try expect(handover.parseToken("0123456789ABCDEF0123456789abcdef") == null);
    try expect(handover.parseToken("../../../../etc/passwd0123456789") == null);
    try expect(handover.parseToken("0123456789abcdef") == null);
    try expect(handover.parseToken("") == null);
}

test "the window says the editor has not opened only after the wait, and closes whenever it shows" {
    const wait = handover.wait_seconds;
    try expectEqual(handover.Verdict.keep_waiting, handover.verdict(.waiting, 0));
    try expectEqual(handover.Verdict.keep_waiting, handover.verdict(.opening, wait - 1));
    try expectEqual(handover.Verdict.too_long, handover.verdict(.waiting, wait));
    try expectEqual(handover.Verdict.too_long, handover.verdict(.opening, wait + 300));
    // An editor that shows late still closes the window; one that ended says so at once.
    try expectEqual(handover.Verdict.shown, handover.verdict(.shown, wait + 300));
    try expectEqual(handover.Verdict.exited, handover.verdict(.exited, 1));
    // Generous: a slow first start is not reported as a failure.
    try expect(wait >= 60);
}
