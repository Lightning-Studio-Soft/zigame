//! Actions where every machine runs every player (docs/NETWORKING.md →
//! "Predicted actions"): lockstep and rollback send nothing for them, every
//! machine does the same, and a tick that a rollback runs again starts its
//! actions again without counting them twice.
const std = @import("std");
const sim_harness = @import("sim_harness.zig");
const test_project = @import("test_project.zig");
const components = @import("../components/mod.zig");
const ops_mod = @import("../ops/ops.zig");
const Driver = @import("driver.zig").Driver;

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Each player taps with `fire`; every third tap is refused after it already
/// counted. The counts are the entity's place, so the digest sees them.
const tapper =
    \\function on_start(self)
    \\  self.state.slot = self:get("PlayerSlot").slot
    \\  self.state.presses, self.state.done, self.state.refused = 0, 0, 0
    \\  zigame.net.on_action("tap", function(action)
    \\    self.state.done = self.state.done + 1
    \\    if self.state.presses % 3 == 0 then return false, "every third" end
    \\  end)
    \\end
    \\function on_update(self, dt)
    \\  if zigame.input.player(self.state.slot).pressed("fire") then
    \\    self.state.presses = self.state.presses + 1
    \\    if not zigame.net.act("tap") then self.state.refused = self.state.refused + 1 end
    \\  end
    \\  self:set("Transform", { position = { x = self.state.presses, y = self.state.done, z = self.state.refused } })
    \\end
;

/// What a machine says it did, against what its world says happened, after
/// every frame of every machine.
const Counted = struct {
    pressed: f32 = 0,
    done: f32 = 0,
    refused: f32 = 0,
    started: u64 = 0,
    turned_down: u64 = 0,
    /// Frames in which the two disagreed.
    wrong: usize = 0,
    /// Lines of the log that name an action another line names too.
    doubles: usize = 0,

    fn watch(ctx: *anyopaque, _: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Counted = @ptrCast(@alignCast(ctx));
        self.pressed, self.done, self.refused = .{ 0, 0, 0 };
        for ([_][]const u8{ "One", "Two" }) |name| {
            const entity = session.findEntityByName(name) orelse return;
            const place = session.world.getComponent(entity, components.Transform) orelse return;
            self.pressed += place.position[0];
            self.done += place.position[1];
            self.refused += place.position[2];
        }
        const state = &session.actions;
        self.started, self.turned_down = .{ state.stats.started, state.stats.turned_down };
        if (@as(f32, @floatFromInt(self.started)) != self.done or @as(f32, @floatFromInt(self.turned_down)) != self.refused) self.wrong += 1;
        const kept: usize = @intCast(@min(state.logged, state.recent.len));
        for (state.recent[0..kept], 0..) |line, index| {
            for (state.recent[0..index]) |other| {
                if (line.outcome == .done and other.outcome == .done and line.slot == other.slot and line.number == other.number) self.doubles += 1;
            }
        }
    }
};

fn play(model: sim_harness.Model) !void {
    var project = try test_project.create();
    defer project.deinit();
    const script = try std.fs.path.join(allocator, &.{ project.root, "scripts", "player.lua" });
    defer allocator.free(script);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = script, .data = tapper });
    var counted: Counted = .{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = model,
        .ticks = 600,
        .digest_interval = 30,
        .conditions = .{ .latency_ms = 60, .jitter_ms = 20, .loss_percent = 5 },
        .input_rate = 0.4,
        .seed = 31,
        .watch = .{ .ctx = &counted, .call = Counted.watch },
    });
    defer report.deinit(allocator);
    try expect(report.refusal == null);
    try expect(report.in_sync);
    std.debug.print("\nactions in {s}: {d} taps, {d} done, {d} refused; {d} ticks run again\n", .{
        @tagName(model), counted.pressed, counted.done, counted.refused, report.peers[0].resimulated + report.peers[1].resimulated,
    });
    try expect(counted.pressed > 20 and counted.refused > 5);
    try expectEqual(counted.pressed, counted.done + counted.refused);
    try expectEqual(@as(usize, 0), counted.wrong);
    try expectEqual(@as(usize, 0), counted.doubles);
    if (model == .rollback) try expect(report.peers[0].resimulated + report.peers[1].resimulated > 100);
}

test "in lockstep every machine does every player's actions, and refuses the same ones" {
    try play(.lockstep);
}

test "a tick a rollback runs again starts its actions again and counts them once" {
    try play(.rollback);
}
