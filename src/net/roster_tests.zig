//! Tests for `roster.zig`: what one end tells the other reads, however the
//! messages cut it; what a thing like the last one costs; and bytes nobody told.
const std = @import("std");
const roster = @import("roster.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A bullet as a game describes one, the `index`th of them.
fn bullet(out: []u8, index: usize) []const u8 {
    const text =
        "{{\"Transform\":{{\"position\":[{d},1.2,{d}]}},\"MeshRenderer\":{{\"mesh\":\"sphere\",\"material\":\"gold\"}}," ++
        "\"RigidBody\":{{\"mass\":0.05,\"gravity_scale\":0}},\"Collider\":{{\"shape\":\"sphere\",\"radius\":0.05}}," ++
        "\"Projectile\":{{\"speed\":40,\"damage\":12,\"life\":2}},\"Replicated\":{{\"fields\":\"Transform\",\"relevance\":60}}}}";
    const along: f32 = @floatFromInt(index);
    return std.fmt.bufPrint(out, text, .{ along * 0.37 - 4, -along * 1.13 }) catch unreachable;
}

const Told = union(enum) {
    spawn: []u8,
    shown: []u8,
    /// And how many of its parts stay: 0 none, `all`.
    gone: struct { entity: u32, stay: usize = 0 },
    left: u32,
    scene: u32,
    away,
    together: bool,

    const all = std.math.maxInt(usize);
};

/// `stay` of a thing's parts.
fn staysOf(buffer: *[roster.max_parts]u32, entity: u32, stay: usize) roster.Stays {
    if (stay == 0) return .none;
    if (stay == Told.all) return .all;
    for (buffer[0..stay], 1..) |*part, index| part.* = entity +% @as(u32, @intCast(index * index * 97));
    return .{ .these = buffer[0..stay] };
}

/// The tick of the `number`th: some share one, some are far apart.
fn tickOf(number: usize) u64 {
    return 1000 + number / 3 * 7 + number / 20 * 5000;
}

/// Tell `told`, pass it on in messages of 1 to `limit` bytes, and check that
/// the other end reads the same.
fn passOn(told: []const Told, limit: usize, random: std.Random) !void {
    var teller = roster.Teller.init(allocator);
    defer teller.deinit();
    var listener = roster.Listener.init(allocator);
    defer listener.deinit();
    var next: usize = 0;
    for (told, 1..) |one, number| {
        switch (one) {
            .spawn => |text| {
                const before = teller.unsent();
                try expectEqual(try teller.spawn(text, tickOf(number)), teller.unsent() - before);
            },
            .shown => |text| _ = try teller.show(text, tickOf(number)),
            .gone => |gone| {
                var buffer: [roster.max_parts]u32 = undefined;
                try teller.gone(gone.entity, staysOf(&buffer, gone.entity, gone.stay), tickOf(number));
            },
            .left => |entity| try teller.left(entity, tickOf(number)),
            .scene => |load| try teller.scene(load, tickOf(number)),
            .away => try teller.away(tickOf(number)),
            .together => |begins| try teller.together(begins, tickOf(number)),
        }
        try expectEqual(number, teller.count);
        if (random.boolean() and number < told.len) continue;
        while (teller.unsent() > 0) {
            const message = teller.front(random.intRangeAtMost(usize, 1, limit));
            try listener.take(message);
            teller.took(message.len);
            while (try listener.next()) |entry| : (next += 1) {
                try expect(next < told.len);
                try expectEqual(tickOf(next + 1), entry.tick);
                switch (told[next]) {
                    .spawn => |text| try std.testing.expectEqualStrings(text, entry.what.spawn),
                    .shown => |text| try std.testing.expectEqualStrings(text, entry.what.shown),
                    .gone => |gone| {
                        var buffer: [roster.max_parts]u32 = undefined;
                        const stays = staysOf(&buffer, gone.entity, gone.stay);
                        try expectEqual(gone.entity, entry.what.gone.entity);
                        try expectEqual(std.meta.activeTag(stays), std.meta.activeTag(entry.what.gone.stays));
                        if (stays == .these) try std.testing.expectEqualSlices(u32, stays.these, entry.what.gone.stays.these);
                    },
                    .left => |entity| try expectEqual(entity, entry.what.left),
                    .scene => |load| try expectEqual(load, entry.what.scene),
                    .away => try expect(entry.what == .away),
                    .together => |begins| try expectEqual(begins, entry.what.together),
                }
            }
        }
        try expectEqual(number, next);
    }
    try expect(!listener.broken);
    try expectEqual(teller.count, listener.count);
}

test "what one end tells the other reads, however the messages cut it" {
    var prng = std.Random.DefaultPrng.init(0x605);
    const random = prng.random();
    for (0..30) |round| {
        var told: std.ArrayList(Told) = .empty;
        defer {
            for (told.items) |one| switch (one) {
                .spawn, .shown => |text| allocator.free(text),
                .gone, .left, .scene, .away, .together => {},
            };
            told.deinit(allocator);
        }
        for (0..60) |index| {
            var buffer: [600]u8 = undefined;
            const what = random.uintLessThan(u8, 12);
            try told.append(allocator, switch (what) {
                0 => .{ .gone = .{ .entity = random.int(u32), .stay = switch (random.uintLessThan(u8, 4)) {
                    0 => Told.all,
                    1 => 1 + random.uintLessThan(usize, roster.max_parts),
                    else => 0,
                } } },
                1 => .{ .left = std.math.maxInt(u32) - 1 },
                11 => .{ .together = random.boolean() },
                // Nothing like anything, and nothing at all.
                2 => blk: {
                    const noise = try allocator.alloc(u8, random.uintLessThan(usize, 3000));
                    random.bytes(noise);
                    break :blk .{ .spawn = noise };
                },
                // One letter over and over: a run that reaches into itself.
                3 => blk: {
                    const same = try allocator.alloc(u8, random.uintLessThan(usize, 5000));
                    @memset(same, 'a');
                    break :blk .{ .spawn = same };
                },
                4 => .{ .shown = try allocator.dupe(u8, bullet(&buffer, index)) },
                5 => if (random.uintLessThan(u8, 3) == 0) .away else .{ .scene = if (random.boolean()) std.math.maxInt(u32) else random.uintLessThan(u32, 3) },
                else => .{ .spawn = try allocator.dupe(u8, bullet(&buffer, index)) },
            });
        }
        try passOn(told.items, if (round % 3 == 0) 7 else 1168, random);
    }
}

test "more than the history, the longest there is, and it is all read again" {
    var prng = std.Random.DefaultPrng.init(7);
    const random = prng.random();
    var teller = roster.Teller.init(allocator);
    defer teller.deinit();
    var listener = roster.Listener.init(allocator);
    defer listener.deinit();
    const long = try allocator.alloc(u8, roster.max_description);
    defer allocator.free(long);
    for (0..200) |round| {
        // Letters in short words that come again, now and then the longest.
        const len = if (round % 50 == 49) long.len else random.uintLessThan(usize, 4000);
        for (long[0..len], 0..) |*byte, index| byte.* = 'a' + @as(u8, @intCast((index * (round % 5 + 1) / 3 + round % 7) % 26));
        for (0..len / 40) |_| long[random.uintLessThan(usize, len)] = random.int(u8);
        _ = try teller.spawn(long[0..len], round);
        while (teller.unsent() > 0) {
            const message = teller.front(1168);
            try listener.take(message);
            teller.took(message.len);
        }
        try std.testing.expectEqualStrings(long[0..len], (try listener.next()).?.what.spawn);
        try expect((try listener.next()) == null);
        // Both keep what the runs reach, and no more than that for long.
        try expect(teller.told.bytes.items.len <= 2 * roster.history_len + roster.max_description);
        try expect(listener.told.bytes.items.len <= 2 * roster.history_len + roster.max_description);
    }
}

test "what a line took is let go of, though some more always waits" {
    var teller = roster.Teller.init(allocator);
    defer teller.deinit();
    var most: usize = 0;
    for (0..2000) |number| {
        try teller.left(@intCast(number), number);
        teller.took(teller.front(teller.unsent() -| 8).len);
        most = @max(most, teller.waiting.items.len);
    }
    try expectEqual(@as(usize, 8), teller.unsent());
    try expect(most < 40);
}

test "a thing like the last one costs a small part of the first" {
    var teller = roster.Teller.init(allocator);
    defer teller.deinit();
    var buffer: [600]u8 = undefined;
    const text = bullet(&buffer, 0);
    const first = try teller.spawn(text, 100);
    var later: usize = 0;
    for (1..41) |index| later += try teller.spawn(bullet(&buffer, index), 100 + index * 6);
    std.debug.print("a bullet of {d} bytes: {d} told the first time, {d} on average after that\n", .{ text.len, first, later / 40 });
    try expect(first < text.len and first > text.len / 2);
    try expect(later / 40 < 36);
}

test "bytes nobody told end the stream, and nothing else happens" {
    const cases = [_][]const u8{
        // A kind there is none of; an entity past a u32; a spawn longer than any.
        &.{ 0x03, 0 },
        &.{ 0xFD, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F, 0 },
        &.{ 0x80, 0x80, 0x80, 0x80, 0x10, 0 },
        // A number that never ends, and a tick that does not.
        &.{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF },
        &.{ 5 << 2 | 1, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF },
        // The first tick no match gets to.
        &.{ 5 << 2 | 1, 0x81, 0x80, 0x80, 0x80, 0x80, 0x80, 0x40 },
        // Spawns whose runs: say too little, say too much, reach before the first
        // byte, are of no length, end inside a number.
        &.{ 2 << 2, 0, 5, 2 << 1 },
        &.{ 4 << 2, 0, 1, 2 << 1, 'a', 'b' },
        &.{ 3 << 2, 0, 6, 6 << 1 | 1, 1 },
        &.{ 3 << 2, 0, 0, 1, 1 },
        &.{ 2 << 2, 0, 3, 0x80 },
        // A description longer than any.
        &.{ 5 << 2, 0, 0x81, 0x80, 0x04, 1 << 1, 'a' },
        // A thing that leaves behind more parts than any has, and one that is
        // no entity.
        &.{ 5 << 3 | 1 << 2 | 1, 0, 0x81, 0x01, 1 },
        &.{ 5 << 3 | 1 << 2 | 1, 0, 1, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F },
        // A scene of a load past a u32.
        &.{ 0xFD, 0xFF, 0xFF, 0xFF, 0x7F, 0, 0x80, 0x80, 0x80, 0x80, 0x10 },
    };
    for (cases) |bytes| {
        var listener = roster.Listener.init(allocator);
        defer listener.deinit();
        try listener.take(bytes);
        try expect((try listener.next()) == null);
        try expect(listener.broken);
        // What comes after it is not read either.
        try listener.take(&.{ 5 << 3 | 1, 0 });
        try expect((try listener.next()) == null);
        try expectEqual(0, listener.count);
    }
    // Any bytes at all: read or ended, and never more kept than a spawn takes.
    var prng = std.Random.DefaultPrng.init(3);
    const random = prng.random();
    for (0..300) |_| {
        var listener = roster.Listener.init(allocator);
        defer listener.deinit();
        for (0..random.uintLessThan(usize, 90)) |_| {
            var bytes: [1168]u8 = undefined;
            const len = random.uintLessThan(usize, bytes.len);
            random.bytes(bytes[0..len]);
            // An entry that says it is long, and never comes.
            if (random.boolean()) @memcpy(bytes[0..3], &[_]u8{ 0xF0, 0xFF, 0x0F });
            try listener.take(bytes[0..len]);
            while (try listener.next()) |_| {}
            try expect(listener.waiting.items.len <= roster.max_description + 4096);
        }
    }
}
