//! **The weather of a match** (docs/NETWORKING.md → "Who is told"): it is state
//! of the game like any other. A storm that a player calls goes back with a
//! wrong guess, its wind with the floating origin; in state sync it goes to
//! whoever is told of the thing that has it.
const std = @import("std");
const components = @import("../components/mod.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const ops_mod = @import("../ops/ops.zig");
const sim_harness = @import("sim_harness.zig");
const test_match = @import("test_match.zig");
const test_project = @import("test_project.zig");
const Driver = @import("driver.zig").Driver;
const InputFrame = @import("input_frame.zig").InputFrame;

const Match = test_match.Match;
const Session = ops_mod.Session;
const Weather = components.Weather;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

fn weatherOf(session: *Session) ?*const Weather {
    return components.weather_mod.active(&session.world);
}

/// A runner who takes the origin along, and a sky that storms while the other player holds the key.
const storm_scene =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 0, "name": "Runner", "parent": null, "components": { "Transform": {}, "Script": { "path": "scripts/runner.lua" } } },
    \\  { "id": 1, "name": "Origin", "parent": null, "components": { "FloatingOrigin": { "focus": 0, "threshold": 16, "cell": 16 } } },
    \\  { "id": 2, "name": "Sky", "parent": null, "components": { "Weather": { "blend_seconds": 0.1 }, "Script": { "path": "scripts/sky.lua" } } } ] }
;

/// Both let go of the key so often that the other machine guesses wrong around every change.
const Storms = struct {
    called: [2]u32 = @splat(0),
    was: [2]components.weather_mod.Kind = @splat(.clear),
    shifts: [2]u32 = @splat(0),
    hardest: f32 = 0,

    fn drive(_: *anyopaque, slot: u8, tick: u64, session: *Session) ?InputFrame {
        const button = InputFrame.buttonIndex(&session.input_map, "right") orelse return null;
        return .{ .buttons = @as(u64, @intFromBool((tick + 5 * slot) % 13 < 9)) << button };
    }

    fn watch(ctx: *anyopaque, slot: u8, _: u64, session: *Session, _: *Driver) void {
        const self: *Storms = @ptrCast(@alignCast(ctx));
        const weather = weatherOf(session) orelse return;
        self.called[slot - 1] += @intFromBool(weather.kind == .storm and self.was[slot - 1] != .storm);
        self.was[slot - 1] = weather.kind;
        self.hardest = @max(self.hardest, @as([4]f32, weather.now_fall)[0]);
        self.shifts[slot - 1] = if (floating_origin.stateOf(&session.world)) |state| state.shifts else 0;
    }
};

test "a storm that a player calls in a rollback match is the same on both machines, wherever the origin has gone" {
    var project = try test_project.create();
    defer project.deinit();
    try test_project.writeFile(project.root, "scenes/storm.json", storm_scene);
    try test_project.writeFile(project.root, "scripts/runner.lua",
        \\function on_update(self, dt)
        \\  if not zigame.input.player(1).action("right") then return end
        \\  local x, y, z = self:position()
        \\  self:set_position(x + 24 * dt, y, z)
        \\end
    );
    try test_project.writeFile(project.root, "scripts/sky.lua",
        \\function on_update(self)
        \\  self:set("Weather", { kind = zigame.input.player(2).action("right") and "storm" or "clear" })
        \\end
    );
    var storms = Storms{};
    var report = try sim_harness.run(allocator, std.testing.io, project.root, .{
        .model = .rollback,
        .scene = "scenes/storm.json",
        .ticks = 400,
        .digest_interval = 5,
        .input_delay = 1,
        .conditions = .{ .latency_ms = 90, .jitter_ms = 20, .loss_percent = 5 },
        .seed = 9,
        .drive = .{ .ctx = &storms, .call = Storms.drive },
        .watch = .{ .ctx = &storms, .call = Storms.watch },
    });
    defer report.deinit(allocator);
    std.debug.print("storms in a match: called {d} and {d} times, {d} and {d} ticks run again, the origin moved {d} and {d} times, in sync {}\n", .{ storms.called[0], storms.called[1], report.peers[0].resimulated, report.peers[1].resimulated, storms.shifts[0], storms.shifts[1], report.in_sync });
    try expect(report.refusal == null and report.in_sync);
    try expectEqual(report.peers[0].final_digest, report.peers[1].final_digest);
    try expect(storms.called[0] > 20 and storms.hardest > 0.5);
    try expect(storms.shifts[0] > 3 and report.peers[0].resimulated > 100);
}

test "the weather goes to whoever is told of the thing that has it, and to everybody with always" {
    var match = try Match.begin(.{
        .players = 2,
        .crates = 0,
        .dropper = false,
        .files = &.{test_match.still_players},
        .extra = &.{.{ .name = "Sky", .json = "{\"Transform\":{\"position\":[0,1,0]},\"Weather\":{\"blend_seconds\":0.5},\"Replicated\":{\"fields\":\"Weather\",\"relevance\":20}}" }},
    }, .{ .latency_ms = 75, .jitter_ms = 15, .loss_percent = 5 });
    defer match.deinit();
    const two = try match.join();
    match.run(60);
    try expectEqual(components.weather_mod.Kind.clear, weatherOf(two).?.kind);

    const sky = match.host.findEntityByName("Sky").?;
    match.host.world.getComponentMut(sky, Weather).?.kind = .storm;
    match.run(120);
    const there = weatherOf(match.host).?;
    const here = weatherOf(two).?;
    try expectEqual(components.weather_mod.Kind.storm, here.kind);
    try expectApproxEqAbs(@as([4]f32, there.now_fall)[0], @as([4]f32, here.now_fall)[0], 0.001);
    try expect(here.wetness > 0);
    try expectApproxEqAbs(there.wetness, here.wetness, 0.03);

    // Out of its distance they have none, as of any other thing.
    match.put("Two", .{ 60, 0.5, 2 });
    match.run(90);
    try expect(weatherOf(two) == null);
    match.host.world.getComponentMut(sky, components.Replicated).?.always = true;
    match.host.world.getComponentMut(sky, Weather).?.kind = .snow;
    match.run(120);
    try expectEqual(components.weather_mod.Kind.snow, weatherOf(two).?.kind);
}
