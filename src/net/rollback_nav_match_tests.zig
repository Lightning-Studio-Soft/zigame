//! A rollback match in which a wrong guess makes the land anew under the agents
//! who walk on it (docs/NAVIGATION.md → "Over a network"). Its land and its
//! strollers are those of `rollback_nav_ground_tests.zig`, whose tests take back
//! one guess after the other; a file of its own, so another process can run it.
const std = @import("std");
const sim_harness = @import("sim_harness.zig");
const playground_mod = @import("rollback_ground_tests.zig");
const addStrollers = @import("rollback_nav_ground_tests.zig").addStrollers;
const InputFrame = @import("input_frame.zig").InputFrame;
const Session = @import("../ops/ops.zig").Session;

const testing = std.testing;
const allocator = std.testing.allocator;
const Playground = playground_mod.Playground;

/// The land is made anew for whoever holds `fire` for 21 ticks. Nobody does: the
/// buttons are let go before that, and only a guess holds on to them.
const spell_script =
    \\function on_update(self, dt)
    \\  for slot = 1, 2 do
    \\    local key = "held" .. slot
    \\    local held = zigame.input.player(slot).action("fire") and (self.state[key] or 0) + 1 or 0
    \\    self.state[key] = held
    \\    if held == 21 then zigame.world.find("Ground"):set("TerrainVolume", { seed = 77 }) end
    \\  end
    \\end
;

const Spell = struct {
    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        return playground_mod.buttonsOf(session, 21, slot, tick);
    }
};

test "a match in which a wrong guess makes the land anew under the agents stays together, and ends where nobody guessed" {
    var playground = try Playground.init(.hills);
    defer playground.deinit();
    try addStrollers(&playground);
    try playground.tmp.dir.writeFile(testing.io, .{ .sub_path = "dig/scripts/spell.lua", .data = spell_script });
    {
        const session = try Session.open(allocator, testing.io, playground.root);
        defer session.deinit();
        try session.loadDefaultScene();
        _ = try session.ops().spawn(.{ .name = "Spell", .components_json = "{\"Transform\":{},\"Script\":{\"path\":\"scripts/spell.lua\"}}" });
        try session.ops().saveScene(session.project.defaultScenePath());
    }
    var ends: [2]u64 = undefined;
    for (&ends, [_]bool{ false, true }) |*end, bad| {
        var spell: Spell = .{};
        var report = try sim_harness.run(allocator, testing.io, playground.root, .{
            .model = .rollback,
            .ticks = 190,
            .digest_interval = 5,
            .input_delay = 2,
            .conditions = if (bad) .{ .latency_ms = 110, .jitter_ms = 20, .loss_percent = 5 } else .{},
            .seed = 7,
            .drive = .{ .ctx = &spell, .call = Spell.drive },
        });
        defer report.deinit(allocator);
        if (report.refusal) |why| std.debug.print("refused: {s}\n", .{why});
        try testing.expect(report.refusal == null);
        if (report.desync) |parted| std.debug.print("the two machines are apart from tick {d}\n", .{parted.tick});
        try testing.expect(report.desync == null and report.in_sync);
        if (bad) try testing.expect(report.peers[0].rollbacks > 15);
        end.* = report.peers[0].final_digest;
    }
    try testing.expectEqual(ends[0], ends[1]);
}
