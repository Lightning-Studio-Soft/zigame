//! Which small glowing things count together (`glow_groups.zig`): tiles, blocks and
//! crystals as one large thing, a string of lights as nothing, and always the same as if
//! all of them were compared with each other.
const std = @import("std");
const testing = std.testing;
const steady_memory = @import("../util/steady_memory.zig");
const glow_share = @import("glow_share.zig");
const glow_groups = @import("glow_groups.zig");

const allocator = testing.allocator;
const GlowGroups = glow_groups.GlowGroups;

/// What each was last told it counts for.
const Told = struct {
    metres: [512]f32 = @splat(0),
    times: usize = 0,

    pub fn counts(self: *Told, id: u32, metres: f32) void {
        self.metres[id] = metres;
        self.times += 1;
    }

    fn throws(self: *const Told, count: usize) struct { f32, f32 } {
        var least: f32 = 1;
        var most: f32 = 0;
        for (self.metres[0..count]) |metres| {
            least = @min(least, glow_share.share(metres));
            most = @max(most, glow_share.share(metres));
        }
        return .{ least, most };
    }
};

test "glow_groups: a floor of tiles, a pool of blocks and a cluster of crystals throw their light, a string of bulbs none" {
    const cases = [_]struct { name: []const u8, across: usize, down: usize, step: f32, metres: f32, least: f32, most: f32 }{
        .{ .name = "floor of 256 tiles of 20 cm", .across = 16, .down = 16, .step = 0.2, .metres = 0.04, .least = 1, .most = 1 },
        .{ .name = "pool of 100 blocks of 25 cm", .across = 10, .down = 10, .step = 0.25, .metres = 0.0625, .least = 1, .most = 1 },
        .{ .name = "wall of 400 lamps of 5 cm, 8 cm apart", .across = 20, .down = 20, .step = 0.08, .metres = 0.0025, .least = 1, .most = 1 },
        .{ .name = "30 crystals of 8 cm, half a metre high", .across = 6, .down = 5, .step = 0.12, .metres = 0.04, .least = 1, .most = 1 },
        .{ .name = "neon letters of eight tubes", .across = 8, .down = 1, .step = 0.17, .metres = 0.01, .least = 0, .most = 0.01 },
        .{ .name = "string of 200 bulbs of 2 cm", .across = 200, .down = 1, .step = 0.05, .metres = 0.0003, .least = 0, .most = 0 },
        .{ .name = "strip of 2 cm in pieces of 25 cm", .across = 20, .down = 1, .step = 0.25, .metres = 0.005, .least = 0, .most = 0.01 },
        .{ .name = "lanterns of 20 cm along a path", .across = 10, .down = 2, .step = 3, .metres = 0.03, .least = 0, .most = 0 },
        .{ .name = "coins of 12 cm a metre apart", .across = 10, .down = 1, .step = 1, .metres = 0.011, .least = 0, .most = 0 },
    };
    for (cases) |case| {
        var groups: GlowGroups = .init(allocator);
        defer groups.deinit();
        for (0..case.across * case.down) |index| {
            const at = [2]f32{ @floatFromInt(index % case.across), @floatFromInt(index / case.across) };
            _ = groups.put(@intCast(index), .{ .at = .{ at[0] * case.step - 1.3, 0.7, at[1] * case.step - 40 }, .metres = case.metres, .shine = 6 });
        }
        var told: Told = .{};
        groups.renew(&told, null);
        const least, const most = told.throws(case.across * case.down);
        errdefer std.debug.print("{s}: each throws {d:.3} to {d:.3} of its glow\n", .{ case.name, least, most });
        try testing.expect(least >= case.least and most <= case.most);
        // Nothing is asked twice.
        const times = told.times;
        groups.renew(&told, null);
        try testing.expectEqual(times, told.times);
    }
}

test "glow_groups: a bright bulb among dim crystals stays small, and they count with it" {
    var groups: GlowGroups = .init(allocator);
    defer groups.deinit();
    _ = groups.put(0, .{ .at = .{ 0, 0, 0 }, .metres = 0.03, .shine = 100 });
    for (1..11) |index| _ = groups.put(@intCast(index), .{ .at = .{ 0.02 * @as(f32, @floatFromInt(index)), 0.1, 0 }, .metres = 0.03, .shine = 1 });
    var told: Told = .{};
    groups.renew(&told, null);
    try testing.expectApproxEqAbs(@as(f32, 0.033), told.metres[0], 1e-4);
    try testing.expectEqual(@as(f32, 1), glow_share.share(told.metres[5]));
}

test "glow_groups: whatever comes, goes, moves, grows or is refused memory, each counts as if all were compared" {
    var generator: std.Random.DefaultPrng = .init(0x676c6f77);
    const random = generator.random();
    var failing: testing.FailingAllocator = .init(steady_memory.allocator, .{});
    var groups: GlowGroups = .init(failing.allocator());
    defer groups.deinit();
    var things: [120]?glow_groups.Thing = @splat(null);
    var told: Told = .{};
    var origin: [3]f64 = @splat(0);
    for (0..600) |round| {
        const id = random.uintLessThan(u32, things.len);
        if (random.uintLessThan(u8, 4) == 0) {
            things[id] = null;
            groups.drop(id);
        } else {
            var at: [3]f32 = undefined;
            for (&at, origin) |*lane, off| lane.* = @floatCast((random.float(f32) - 0.5) * 5 + off);
            things[id] = .{ .at = at, .metres = random.float(f32) * 0.03 * @as(f32, if (random.boolean()) 1 else 4), .shine = 1 + random.float(f32) };
            if (groups.put(id, things[id].?)) |metres| told.metres[id] = metres;
        }
        // The floating origin.
        if (round % 97 == 96) {
            const by = [3]f64{ 1024, -7.5, 0.25 };
            groups.shift(by);
            for (&origin, by) |*lane, off| lane.* += off;
            for (&things) |*thing| if (thing.*) |*there| {
                for (&there.at, by) |*lane, off| lane.* = @floatCast(lane.* + off);
            };
        }
        groups.renew(&told, null);
        for (&things, 0..) |*thing, index| {
            const there = &(thing.* orelse continue);
            var metres = there.metres;
            if (metres < glow_share.all_from) for (&things, 0..) |*other, number| {
                if (number == index) continue;
                const beside = &(other.* orelse continue);
                if (beside.metres >= glow_share.all_from) continue;
                const off = @sqrt((there.at[0] - beside.at[0]) * (there.at[0] - beside.at[0]) + (there.at[1] - beside.at[1]) * (there.at[1] - beside.at[1]) + (there.at[2] - beside.at[2]) * (there.at[2] - beside.at[2]));
                metres += beside.metres * (1 - glow_share.share(beside.metres)) * std.math.clamp(1.5 - off, 0, 1) * @min(beside.shine / there.shine, 1);
            };
            // Past the border it doesn't matter by how much.
            try testing.expectApproxEqAbs(@min(metres, glow_share.all_from), @min(told.metres[index], glow_share.all_from), 1e-4);
        }
    }
    // Refused memory it counts by itself, and nothing is lost of what was there.
    failing.fail_index = failing.alloc_index;
    try testing.expectEqual(@as(?f32, 0.02), groups.put(400, .{ .at = .{ 900, 900, 900 }, .metres = 0.02, .shine = 1 }));
    groups.drop(400);
    failing.fail_index = std.math.maxInt(usize);
    // What is no place or no size is no neighbour.
    _ = groups.put(401, .{ .at = .{ std.math.nan(f32), 0, 0 }, .metres = 0.02, .shine = 1 });
    _ = groups.put(402, .{ .at = @splat(0), .metres = std.math.nan(f32), .shine = 1 });
    _ = groups.put(403, .{ .at = @splat(std.math.floatMax(f32)), .metres = 0.02, .shine = 1 });
    groups.renew(&told, null);
}

test "glow_groups: many fireflies that never rest have their turns, and once they do each counts for what is there" {
    var generator: std.Random.DefaultPrng = .init(0x666c79);
    const random = generator.random();
    var groups: GlowGroups = .init(allocator);
    defer groups.deinit();
    var flies: [400]glow_groups.Thing = undefined;
    for (&flies, 0..) |*fly, id| {
        fly.* = .{ .at = .{ random.float(f32) * 4, random.float(f32) * 2, random.float(f32) * 4 }, .metres = 0.002, .shine = 5 };
        _ = groups.put(@intCast(id), fly.*);
    }
    // A picture's share is a tenth of what all of them are, and in thirty pictures nobody is
    // left out, though each of them has moved in every one.
    var heard: Told = .{};
    for (0..30) |_| {
        for (&flies, 0..) |*fly, id| {
            for (&fly.at) |*lane| lane.* += (random.float(f32) - 0.5) * 0.05;
            _ = groups.put(@intCast(id), fly.*);
        }
        const before = heard.times;
        groups.renew(&heard, 16_000);
        try testing.expect(heard.times - before < flies.len / 4);
    }
    for (heard.metres[0..flies.len]) |metres| try testing.expect(metres > 0);
    // At rest they are told to the end, and then nobody is.
    var last: Told = heard;
    for (0..60) |_| groups.renew(&last, 16_000);
    const times = last.times;
    groups.renew(&last, null);
    try testing.expectEqual(times, last.times);
    var fresh: GlowGroups = .init(allocator);
    defer fresh.deinit();
    for (flies, 0..) |fly, id| _ = fresh.put(@intCast(id), fly);
    var right: Told = .{};
    fresh.renew(&right, null);
    for (right.metres[0..flies.len], last.metres[0..flies.len]) |expected, metres| try testing.expectApproxEqAbs(@min(expected, glow_share.all_from), @min(metres, glow_share.all_from), 1e-5);
}

test "glow_groups: things that fly on into new places in every picture keep nobody waiting for good" {
    var groups: GlowGroups = .init(allocator);
    defer groups.deinit();
    var heard: Told = .{};
    const resting = 300;
    for (0..2) |number| _ = groups.put(@intCast(resting + number), .{ .at = .{ 0.3 * @as(f32, @floatFromInt(number)), 0, 0 }, .metres = 0.03, .shine = 1 });
    for (0..40) |picture| {
        // Each is somewhere else in every picture, and one picture's share is a quarter of what they are.
        for (0..200) |id| {
            const off: f32 = @floatFromInt(id * 5);
            _ = groups.put(@intCast(id), .{ .at = .{ off, 50 + 3 * @as(f32, @floatFromInt(picture)), off }, .metres = 0.03, .shine = 1 });
        }
        if (picture == 10) _ = groups.put(resting, .{ .at = .{ 0, 0, 0 }, .metres = 0.05, .shine = 1 });
        groups.renew(&heard, 20_000);
    }
    try testing.expectApproxEqAbs(@as(f32, 0.08), heard.metres[resting + 1], 1e-5);
}

test "glow_groups: who leaves a crowded place leaves the others found" {
    var groups: GlowGroups = .init(allocator);
    defer groups.deinit();
    for (0..40) |id| _ = groups.put(@intCast(id), .{ .at = .{ 0.01 * @as(f32, @floatFromInt(id)), 0, 0 }, .metres = 0.001, .shine = 1 });
    // The first, one from the middle and the last go, one goes elsewhere, and one grows.
    for ([_]u32{ 0, 17, 39 }) |id| groups.drop(id);
    _ = groups.put(5, .{ .at = .{ 30, 0, 0 }, .metres = 0.001, .shine = 1 });
    _ = groups.put(38, .{ .at = .{ 0.38, 0, 0 }, .metres = 0.011, .shine = 1 });
    var told: Told = .{};
    groups.renew(&told, null);
    try testing.expectApproxEqAbs(@as(f32, 0.001), told.metres[5], 1e-6);
    for (0..40) |id| switch (id) {
        0, 5, 17, 39 => {},
        else => try testing.expectApproxEqAbs(@as(f32, 0.046), told.metres[id], 1e-5),
    };
}
