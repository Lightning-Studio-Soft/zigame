//! **What each thing gets of a client's bytes** (docs/NETWORKING.md → "Who is
//! told", "How often, and how much"): forty walkers in circles, sent with every
//! snapshot, ten times a second, and inside a small budget; a flight that is
//! sent seldom; and a thing that stops while the network loses a third of
//! everything.
const std = @import("std");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const sim_network = @import("sim_network.zig");
const test_match = @import("test_match.zig");

const Match = test_match.Match;
const expect = std.testing.expect;
const placeOf = test_match.placeOf;

const link = sim_network.Conditions{ .latency_ms = 75, .jitter_ms = 15, .loss_percent = 5 };

fn stillPlayers() []const [2][]const u8 {
    return &.{test_match.still_players};
}

/// Five rows of eight walkers in front of the client's player, 8 to 24 m off;
/// what reaches that client a second, and how far off its picture of them is.
const Crowd = struct {
    const Options = struct { rate: f32 = 0, net: []const u8 = "" };
    const Seen = struct { bytes: f64 = 0, mean: f64 = 0, most: f64 = 0, step: f64 = 0, near: f64 = 0, far: f64 = 0 };
    const rows = 5;
    const columns = 8;
    const count = rows * columns;

    fn placeAt(index: usize, tick: f64) [3]f32 {
        const row: f32 = @floatFromInt(index / columns);
        const column: f32 = @floatFromInt(index % columns);
        const angle: f32 = @floatCast(tick / 60 * 1.2 + @as(f64, @floatFromInt(index)));
        return .{ column * 4 - 14 + 1.5 * @cos(angle), 0.5, -8 - row * 4 + 1.5 * @sin(angle) };
    }

    fn play(options: Options) !Seen {
        var match = try Match.begin(.{ .players = 2, .crates = 0, .dropper = false, .files = stillPlayers(), .net = options.net }, link);
        defer match.deinit();
        const client = try match.join();
        var walkers: [count]u32 = undefined;
        for (&walkers, 0..) |*walker, index| {
            var name: [16]u8 = undefined;
            walker.* = try match.make(try std.fmt.bufPrint(&name, "Walker{d}", .{index}), placeAt(index, @floatFromInt(match.hostSync().tick)), .{ .rate = options.rate });
        }
        const sync = test_match.clientSync(client);
        var seen = Seen{};
        var was: [count]?[3]f32 = @splat(null);
        var frames: f64 = 0;
        var from: u64 = 0;
        for (0..600) |frame| {
            // The tick it is about to run is the snapshot's after it.
            const tick: f64 = @floatFromInt(match.hostSync().tick + 1);
            for (walkers, 0..) |walker, index| {
                const at = placeAt(index, tick);
                match.host.world.getComponentMut(walker, components.Transform).?.position = math.vec3(at[0], at[1], at[2]);
            }
            match.run(1);
            if (frame < 120) {
                from = match.host.net_live.?.net.stats.bytes_sent;
                continue;
            }
            frames += 1;
            for (0..count) |index| {
                var buffer: [16]u8 = undefined;
                const name = try std.fmt.bufPrint(&buffer, "Walker{d}", .{index});
                const at = placeOf(client, name) orelse return error.TestUnexpectedResult;
                const remote = sync.remoteOf(client.findEntityByName(name).?).?;
                const should = placeAt(index, sync.render_tick - @as(f64, @floatFromInt(remote.late)));
                const off = distance(at, should);
                seen.mean += off / count;
                if (index < columns) seen.near += off / columns;
                if (index >= count - columns) seen.far += off / columns;
                seen.most = @max(seen.most, off);
                if (was[index]) |last| seen.step = @max(seen.step, distance(at, last));
                was[index] = at;
            }
        }
        for ([_]*f64{ &seen.mean, &seen.near, &seen.far }) |sum| sum.* /= frames;
        seen.bytes = @as(f64, @floatFromInt(match.host.net_live.?.net.stats.bytes_sent - from)) / (frames / 60);
        return seen;
    }

    fn distance(one: [3]f32, other: [3]f32) f64 {
        var squared: f64 = 0;
        for (one, other) |left, right| squared += @as(f64, left - right) * (left - right);
        return @sqrt(squared);
    }

    fn print(seen: Seen, name: []const u8) void {
        std.debug.print("40 walkers, {s}: {d:.0} bytes/s to one client; drawn {d:.1} mm off on average ({d:.1} the nearest row, {d:.1} the farthest), {d:.0} mm at most; the longest step in a frame {d:.0} mm (30 when they walk)\n", .{ name, seen.bytes, seen.mean * 1000, seen.near * 1000, seen.far * 1000, seen.most * 1000, seen.step * 1000 });
    }
};

test "a crowd sent ten times a second costs less than half, and walks as smoothly" {
    const every = try Crowd.play(.{});
    const ten = try Crowd.play(.{ .rate = 10 });
    Crowd.print(every, "every snapshot");
    Crowd.print(ten, "ten times a second");
    try expect(ten.bytes < every.bytes * 0.45);
    try expect(ten.mean < 0.02 and ten.step < 0.1);
}

test "the project's budget holds, and what is near is the most right" {
    const small = try Crowd.play(.{ .net = "{\"bytes_per_second\":5000}" });
    Crowd.print(small, "5000 bytes a second");
    // The packets' own headers are not the snapshots'.
    try expect(small.bytes < 5000 * 1.35);
    try expect(small.near < small.far);
    try expect(small.near < 0.05);
}

test "a flight that is sent ten times a second is seen from the muzzle to the wall" {
    // Nothing is lost: until the word that it is gone comes, nobody can know.
    var match = try Match.begin(.{ .players = 2, .crates = 0, .dropper = false, .files = stillPlayers() }, .{ .latency_ms = 75, .jitter_ms = 15 });
    defer match.deinit();
    const client = try match.join();
    const world = &match.host.world;
    const shot = try match.make("Shot", .{ -20, 1, 12 }, .{ .rate = 10 });
    const wall = 21.3;
    var frames: u32 = 0;
    var standing: u32 = 0;
    var first: ?f32 = null;
    var last: f32 = 0;
    for (0..160) |_| {
        // 40 m/s, and the wall is where it gets just before its next turn.
        if (world.isAlive(shot)) {
            const transform = world.getComponentMut(shot, components.Transform).?;
            transform.position[0] += 40.0 / 60.0;
            if (transform.position[0] >= wall) world.destroyEntity(shot);
        }
        match.run(1);
        const at = placeOf(client, "Shot") orelse continue;
        if (first == null) first = at[0] else if (@abs(at[0] - last) < 0.01) standing += 1;
        last = at[0];
        frames += 1;
    }
    std.debug.print("a flight from -20 to {d:.1} m, sent ten times a second: drawn for {d} frames of 62, from {d:.1} m to {d:.1} m, standing still in {d}\n", .{ wall, frames, first orelse 0, last, standing });
    try expect(first != null and first.? < -17 and last > 20 and last < 22);
    try expect(standing <= 2);
    try expect(!test_match.has(client, "Shot"));
}

test "a thing sent once a second that stops is where it stopped, however much the network loses" {
    var match = try Match.begin(.{ .players = 2, .crates = 0, .dropper = false, .files = stillPlayers() }, .{ .latency_ms = 75, .jitter_ms = 15, .loss_percent = 30 });
    defer match.deinit();
    const client = try match.join();
    const lift = try match.make("Lift", .{ 0, 1, 10 }, .{ .rate = 1 });
    match.run(120);
    var longest: u32 = 0;
    for (0..25) |stop| {
        const height: f32 = @floatFromInt(2 + stop);
        match.host.world.getComponentMut(lift, components.Transform).?.position[1] = height;
        var frames: u32 = 0;
        while (@abs(placeOf(client, "Lift").?[1] - height) > 0.002) : (frames += 1) {
            if (frames > 600) return error.TestUnexpectedResult;
            match.run(1);
        }
        longest = @max(longest, frames);
        match.run(65);
    }
    // A second because it is sent once a second, a dozen frames of network and
    // interpolation, and a dozen more each time the word is lost: not another
    // second for each.
    std.debug.print("a lift sent once a second stops 25 times, 30 % lost: {d} frames until it stands there at most\n", .{longest});
    try expect(longest < 125);
}

// ─── The rays of a snapshot ─────────────────────────────────────────────────

/// Players in a row before a long wall, in a project that tells only of what a
/// player could see, and things behind the wall.
const Row = struct {
    const wall = "{\"Transform\":{\"position\":[0,10,-6]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"size\":[60,10,0.2]}}";

    fn begin(players: u8, hidden: usize) !Match {
        var match = try Match.begin(.{
            .players = players,
            .crates = 0,
            .dropper = false,
            .files = stillPlayers(),
            .net = "{\"sight\":true}",
            .extra = &.{.{ .name = "Wall", .json = wall }},
        }, .{ .latency_ms = 20 });
        errdefer match.deinit();
        for (0..hidden) |index| {
            var name: [16]u8 = undefined;
            const column: f32 = @floatFromInt(index % 40);
            const row: f32 = @floatFromInt(index / 40);
            _ = try match.make(try std.fmt.bufPrint(&name, "Guard{d}", .{index}), .{ column - 20, 1, -12 - row }, .{});
        }
        return match;
    }

    fn nameOf(buffer: []u8, slot: usize) []const u8 {
        const first = [_][]const u8{ "One", "Two", "Three" };
        if (slot <= first.len) return first[slot - 1];
        return std.fmt.bufPrint(buffer, "P{d}", .{slot}) catch unreachable;
    }

    /// The clients that have not got `name`.
    fn without(match: *const Match, name: []const u8) usize {
        var count: usize = 0;
        for (match.clients[0..match.count]) |client| count += @intFromBool(!test_match.has(client, name));
        return count;
    }
};

test "three clients with four hundred hidden things each: whoever joined last still has all that is in plain view" {
    var match = try Row.begin(4, 400);
    defer match.deinit();
    _ = try match.make("Ball", .{ 3, 1, 4 }, .{});
    for (0..3) |_| try match.joinAtOnce();
    match.run(150);
    for ([_][]const u8{ "One", "Two", "Three", "P4", "Ball" }) |name| try std.testing.expectEqual(@as(usize, 0), Row.without(&match, name));
    try std.testing.expectEqual(@as(usize, 3), Row.without(&match, "Guard0"));
}

test "sixteen players and two hundred hidden things: who comes out from behind the wall is on every screen within half a second" {
    var match = try Row.begin(16, 200);
    defer match.deinit();
    match.put("P16", .{ 0, 0.4, -14 });
    for (0..15) |_| try match.joinAtOnce();
    match.run(120);
    var buffer: [16]u8 = undefined;
    // From behind the wall the sixteenth sees nobody, and nobody sees them.
    for (1..16) |slot| try std.testing.expectEqual(@as(usize, 1), Row.without(&match, Row.nameOf(&buffer, slot)));
    try std.testing.expectEqual(@as(usize, 14), Row.without(&match, "P16"));
    match.put("P16", .{ 0, 0.4, -3 });
    var frames: usize = 0;
    while (Row.without(&match, "P16") > 0) : (frames += 1) {
        if (frames > 120) return error.TestUnexpectedResult;
        match.run(1);
    }
    std.debug.print("sixteen players, two hundred hidden things: one who comes out is on all fifteen screens after {d} frames\n", .{frames});
    try expect(frames <= 30);
    match.run(30 - frames);
    for (1..16) |slot| try std.testing.expectEqual(@as(usize, 0), Row.without(&match, Row.nameOf(&buffer, slot)));
}
