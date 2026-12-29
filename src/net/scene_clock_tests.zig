//! A client's sea is the host's (`scene_clock.zig`): who joins late finds the tide
//! where it is, two machines have the same wave at the same place, and the clock
//! neither stands still nor goes back on the way there.
const std = @import("std");
const quantize = @import("quantize.zig");
const scene_clock = @import("scene_clock.zig");
const sync = @import("state_sync.zig");
const test_match = @import("test_match.zig");
const water_surface = @import("../water/surface.zig");
const ops_mod = @import("../ops/ops.zig");

const Match = test_match.Match;
const Session = ops_mod.Session;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

const bad_wire = @import("sim_network.zig").Conditions{ .latency_ms = 60, .jitter_ms = 10, .loss_percent = 5 };

/// Four metres of tide in forty seconds, and no `Replicated` that says so.
const sea = "{\"Transform\":{\"position\":[0,-20,0]},\"Water\":{\"size\":[90,90],\"wave_height\":0,\"clarity\":4,\"tide\":4,\"tide_time\":40}}";
/// The next level has another sea.
const second = "{\"zigame_scene\":1,\"entities\":[" ++
    "{\"id\":0,\"name\":\"View\",\"parent\":null,\"components\":{\"Transform\":{\"position\":[0,5,8]},\"Camera\":{}}}," ++
    "{\"id\":1,\"name\":\"Sea\",\"parent\":null,\"components\":" ++ sea ++ "}]}";
const files = [_][2][]const u8{ test_match.still_players, .{ "scenes/two.json", second } };

/// How high the sea is where a script asks for it.
fn heightOf(session: *Session) f32 {
    return water_surface.highest(&session.world, 1, 2, null, session.sceneClock()).?.height;
}

test "scene clock: who joins late has the host's tide, and has it in the next level too" {
    var match = try Match.begin(.{ .players = 2, .crates = 0, .dropper = false, .files = &files, .extra = &.{.{ .name = "Sea", .json = sea }} }, bad_wire);
    defer match.deinit();
    // The tide is high by then, and half way up on a clock that begins now.
    match.run(600);
    const two = try match.join();
    errdefer std.debug.print("[clock] the host's {d:.2} s and {d:.2} m, the client's {d:.2} s and {d:.2} m\n", .{ match.host.sceneClock(), heightOf(match.host), two.sceneClock(), heightOf(two) });
    try expectApproxEqAbs(match.host.sceneClock(), two.sceneClock(), 0.4);
    try expectApproxEqAbs(heightOf(match.host), heightOf(two), 0.15);
    // What its scripts count by is its own still.
    try expect(two.elapsed < 4);
    var last = two.sceneClock();
    for (0..300) |_| {
        match.run(1);
        const now = two.sceneClock();
        const step = (now - last) / sync.tick_seconds;
        errdefer std.debug.print("[clock] a step of {d:.2} ticks\n", .{step});
        // A frame runs a tick, now and then none or two.
        try expect(step > -0.01 and step < 2.6);
        last = now;
    }

    try match.host.ops().loadScene("scenes/two.json");
    match.run(20);
    try two.ops().loadScene("scenes/two.json");
    match.run(240);
    try expect(match.host.sceneClock() < 5);
    try expectApproxEqAbs(match.host.sceneClock(), two.sceneClock(), 0.4);
    try expectApproxEqAbs(heightOf(match.host), heightOf(two), 0.15);
}

test "scene clock: a client's is brought to the host's at once from far, and a little at a time from near" {
    var clock: scene_clock.Clock = .{};
    // Nothing heard, nothing moved.
    try expectEqual(@as(f32, 0.5), clock.follow(0.5, 3, 100));
    clock.hear(600, 10);
    // The others are drawn six ticks before that.
    try expectApproxEqAbs(@as(f32, 9.9 - 2), clock.follow(0, 2, 594), 1e-4);
    // What came before it says nothing any more.
    clock.hear(590, 50);
    try expectApproxEqAbs(@as(f32, 7.9), clock.follow(7.9, 2, 594), 1e-4);
    // Half a second off it is a quarter of a tick a tick, whichever way.
    try expectApproxEqAbs(@as(f32, 7.4 + 0.25 / 60.0), clock.follow(7.4, 2, 594), 1e-4);
    try expectApproxEqAbs(@as(f32, 8.4 - 0.25 / 60.0), clock.follow(8.4, 2, 594), 1e-4);
    try expectApproxEqAbs(@as(f32, 7.9), clock.follow(12, 2, 594), 1e-4);
}

test "scene clock: it is said at first and four times a second, and one that no host has is not taken" {
    var said: u32 = 0;
    for (0..120) |nth| said += @intFromBool(scene_clock.isSaid(@intCast(nth)));
    try expectEqual(@as(u32, 8 + 14), said);
    for ([_]?f32{ null, 0, 3599.75, -1, std.math.inf(f32), std.math.nan(f32) }, [_]?f32{ null, 0, 3599.75, null, null, null }) |told, wanted| {
        var bytes: [8]u8 = undefined;
        var writer = quantize.BitWriter.init(&bytes);
        scene_clock.write(&writer, told);
        writer.flag(true);
        var reader = quantize.BitReader.init(bytes[0..writer.byteLen()]);
        try expectEqual(wanted, try scene_clock.read(&reader));
        // What stands after it is read all the same.
        try expect(try reader.flag());
    }
}
