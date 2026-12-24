//! **The gate of falling characters, measured** (`ragdoll_gate_fixture.zig`):
//! shot in the shoulder, off the ledge, limp on the ground below and up again,
//! with no joint that jumps, lying in the same place on both machines.
const std = @import("std");
const components = @import("../components/mod.zig");
const gate = @import("ragdoll_gate_fixture.zig");
const ragdoll_eye = @import("ragdoll_eye.zig");
const test_project = @import("state_sync_test_project.zig");
const Driver = @import("driver.zig").Driver;
const Session = @import("../ops/ops.zig").Session;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const State = components.ragdoll_mod.State;

/// What both machines draw of the three.
const Eye = struct {
    looks: [2][gate.names.len]ragdoll_eye.Look = @splat(@splat(.{})),
    /// How many of them the host says were hit in the bone that was aimed at.
    hits: [gate.names.len]u32 = @splat(0),
    arena: std.heap.ArenaAllocator = .init(allocator),
    failed: ?anyerror = null,

    fn watch(ctx: *anyopaque, slot: u8, tick: u64, session: *Session, _: *Driver) void {
        const self: *Eye = @ptrCast(@alignCast(ctx));
        self.look(slot - 1, tick, session) catch |err| {
            self.failed = err;
        };
    }

    fn look(self: *Eye, machine: usize, tick: u64, session: *Session) !void {
        _ = self.arena.reset(.retain_capacity);
        // The clips a client has at first are not the host's yet.
        if (tick == 60) for (&self.looks[machine]) |*seen| {
            seen.going.fastest = 0;
            seen.going.jump = 0;
        };
        for (&self.looks[machine], gate.names) |*seen, name| try seen.at(self.arena.allocator(), tick, session, name);
        if (machine != 0) return;
        for (&self.hits, gate.names, gate.aimed) |*count, name, bone| {
            var buffer: [64]u8 = undefined;
            count.* = test_project.countNamed(session, try std.fmt.bufPrint(&buffer, "{s} hit in {s}", .{ name, bone }));
        }
    }
};

test "shot in the shoulder they fall off a ledge, lie in one place for two players and get up, and nothing jumps" {
    var project = try gate.createProject();
    defer project.deinit();
    var eye = Eye{};
    defer eye.arena.deinit();
    const ticks = 640;
    var report = try gate.play(project.root, ticks, .{ .ctx = &eye, .call = Eye.watch });
    defer report.deinit(allocator);
    if (eye.failed) |err| return err;
    for (0..2) |machine| {
        for (&eye.looks[machine], &eye.looks[0], gate.names) |*seen, *truth, name| {
            const apart = if (seen.lay != null and truth.lay != null) seen.lay.?.from(&truth.lay.?) else -1;
            const pelvis = if (seen.lay) |lay| lay.at[0] else @as(@import("../math/vec.zig").Vec, @splat(0));
            std.debug.print("\n[gate] {s}, {s}: falls at {d}, rises at {d}, stands at {d}; lies at {d:.2} {d:.2} {d:.2}, {d:.4} m from the host's; at most {d:.3} m a tick (tick {d}), {s} jumps {d:.3} m (tick {d})", .{
                if (machine == 0) "host" else "client", name, seen.fell_at, seen.rose_at, seen.stood_at, pelvis[0], pelvis[1], pelvis[2], apart, seen.going.fastest, seen.going.fastest_at, seen.jumperName(), seen.going.jump, seen.going.jump_at,
            });
        }
    }
    std.debug.print("\n", .{});
    try expect(report.in_sync);
    try expectEqual(@as(u64, ticks), report.replay_ticks_compared);
    for (report.peers) |peer| try expectEqual(@as(u64, 0), peer.entries_mismatched);
    try expectEqual([_]u32{ 1, 1, 1 }, eye.hits);
    for (0..2) |machine| {
        for (&eye.looks[machine], &eye.looks[0]) |*seen, *truth| {
            try expectEqual(@as(u32, 1), seen.falls);
            try expectEqual(State.animated, seen.state);
            // Below, in front of the ledge, and the same place for both.
            const lay = seen.lay orelse return error.NeverLay;
            try expect(lay.at[0][1] < 0.5 and lay.at[0][2] > 0.5);
            try expect(lay.from(&truth.lay.?) < 0.01);
            try expect(seen.going.jump < 0.03);
        }
    }
}
