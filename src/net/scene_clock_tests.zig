//! A client's sea is the host's (`scene_clock.zig`): who joins late finds the tide
//! where it is, two machines have the same wave at the same place, and the clock
//! neither stands still nor goes back on the way there, but where the host's world waits.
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
/// A menu that stops the world.
const stopping = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Break\",\"components\":{\"Screen\":{\"layer\":\"window\",\"pauses_world\":true}}}]}";
const files = [_][2][]const u8{ test_match.still_players, .{ "scenes/two.json", second }, .{ "ui/break.json", stopping } };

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

/// `session` shows the menu as its scripts would: for the match, and not as one person's own.
fn stop(session: *Session) !void {
    try session.ops().showScreen(.{ .name = "break" });
    session.screens.find("break").?.own = false;
}

test "scene clock: behind a screen that stops the world the sea stands still, whose screen it may be" {
    const far_wire = @import("sim_network.zig").Conditions{ .latency_ms = 250, .jitter_ms = 60, .loss_percent = 33 };
    for ([_]@TypeOf(bad_wire){ bad_wire, far_wire }) |wire| for ([_]enum { both, host, client }{ .both, .host, .client }) |who| {
        // It is as far behind as the others are drawn.
        const near = 0.3 + 1.5 * @as(f32, @floatFromInt(wire.latency_ms)) / 1000;
        var match = try Match.begin(.{ .players = 2, .crates = 0, .dropper = false, .files = &files, .extra = &.{.{ .name = "Sea", .json = sea }} }, wire);
        defer match.deinit();
        match.run(300);
        const two = try match.join();
        match.run(180);
        if (who != .client) try stop(match.host);
        if (who != .host) try stop(two);
        const stood = two.sceneClock();
        var last = stood;
        for (0..300) |frame| {
            match.run(1);
            const now = two.sceneClock();
            const step = (now - last) / sync.tick_seconds;
            errdefer std.debug.print("[clock] {t} stopped, {d} ms: a step of {d:.2} ticks in frame {d}, {d:.2} s after {d:.2} s\n", .{ who, wire.latency_ms, step, frame, now, stood });
            // The client hears a while later that only the host's stands.
            if (who == .host and frame < 120) try expect(step > -0.01 and step < 2.6) else try expect(@abs(step) < 0.01);
            last = now;
        }
        errdefer std.debug.print("[clock] {t} stopped, {d} ms: the host's {d:.2} s, the client's {d:.2} s\n", .{ who, wire.latency_ms, match.host.sceneClock(), two.sceneClock() });
        if (who != .client) try expectApproxEqAbs(match.host.sceneClock(), last, near);
        // And on it goes: at once where it fell behind, and nowhere back.
        if (who != .client) try match.host.ops().hideScreen(.{ .name = "break" });
        if (who != .host) try two.ops().hideScreen(.{ .name = "break" });
        var late: u32 = 0;
        for (0..180) |frame| {
            match.run(1);
            const now = two.sceneClock();
            errdefer std.debug.print("[clock] {t} stopped, {d} ms, on again: {d:.2} s after {d:.2} s\n", .{ who, wire.latency_ms, now, last });
            try expect(now > last - 0.01 * sync.tick_seconds);
            if (now <= last + 0.01 * sync.tick_seconds) late = @intCast(frame + 1);
            last = now;
        }
        errdefer std.debug.print("[clock] {t} stopped, {d} ms: on again after {d} frames\n", .{ who, wire.latency_ms, late });
        // It hears so as soon as anything comes: no snapshot is waited for that says the time.
        const way = @as(f32, @floatFromInt(wire.latency_ms + wire.jitter_ms)) / 1000 / sync.tick_seconds;
        try expect(@as(f32, @floatFromInt(late)) <= way + 4);
        try expect(match.host.sceneClock() > stood + 2);
        try expectApproxEqAbs(match.host.sceneClock(), last, near);
    };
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
    // The same time said twice is a clock that stands, and the ticks after it count for
    // nothing: a client's own goes on by a tick, so it is a tick less before that.
    clock.hear(604, 10);
    try expectApproxEqAbs(@as(f32, 8 - 1.0 / 60.0), clock.follow(8, 2 + 1.0 / 60.0, 660), 1e-4);
    clock.hear(700, 10.5);
    try expectApproxEqAbs(@as(f32, 8 + 0.25 / 60.0), clock.follow(8, 2, 700), 1e-4);
}

test "scene clock: it is said at first and four times a second, and one that no host has is not taken" {
    var teller: scene_clock.Teller = .{};
    var said: u32 = 0;
    for (0..120) |nth| said += @intFromBool(teller.says(@as(f32, @floatFromInt(nth)) / 30));
    try expectEqual(@as(u32, 8 + 14), said);
    // One that stands is said each time.
    for (0..20) |_| said += @intFromBool(teller.says(119.0 / 30.0));
    try expectEqual(@as(u32, 8 + 14 + 20), said);
    // And when it goes on, as at first.
    for (0..120) |nth| said += @intFromBool(teller.says(4 + @as(f32, @floatFromInt(nth)) / 30));
    try expectEqual(@as(u32, 8 + 14 + 20 + 8 + 14), said);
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
