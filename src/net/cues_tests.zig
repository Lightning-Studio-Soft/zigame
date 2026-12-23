//! The cue messages (`cues.zig`): what goes in comes out, in few bytes, and
//! what a stranger sends is read or refused, never trusted.
const std = @import("std");
const cues = @import("cues.zig");
const cue_ops = @import("../ops/cue_ops.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

test "a cue arrives as it was sent, whatever it says" {
    const sent = [_]cues.Sent{
        .{ .number = 70_001, .tick = 200_010, .name = 3, .entity = 17 },
        .{ .number = 70_002, .tick = 200_012, .name = 40, .entity = 900_000, .at = .{ 0.5, 1.25, -0.25 }, .normal = .{ 0, 1, 0 } },
        .{ .number = 70_009, .tick = 200_004, .name = 0, .at = .{ -1234.5, 3, 8000.015625 }, .normal = .{ 0.6, -0.8, 0 }, .scale = 2, .seed = 16_384 },
        .{ .number = 70_010, .tick = 200_012, .name = 1000, .entity = 0, .seed = 0xDEAD_BEEF, .nth = 9, .part = .{ .slot = 4, .number = 300, .made = 2, .nth = 1 } },
        .{ .number = 70_011, .tick = 200_012, .name = 1, .at = .{ 0, 0, 0 }, .seed = 0, .scale = 0.25 },
    };
    var buffer: [320]u8 = undefined;
    const bytes = cues.encode(&buffer, &sent, 200_012).?;
    var out: [cues.max_count]cues.Sent = undefined;
    // The reader is a little behind, or a little ahead.
    for ([_]u64{ 199_990, 200_012, 200_100 }) |near| {
        const got = cues.decode(bytes, &out, near, 69_990, 4).?;
        try expectEqual(sent.len, got.len);
        for (&sent, got) |*one, *other| {
            try expectEqual(one.number, other.number);
            try expectEqual(one.tick, other.tick);
            try expectEqual(one.name, other.name);
            try expectEqual(one.entity, other.entity);
            try expectEqual(one.seed, other.seed);
            try expectEqual(one.nth, other.nth);
            try expectEqual(one.part, other.part);
            try expectApproxEqAbs(one.scale, other.scale, one.scale * 0.011);
            try expectEqual(one.at == null, other.at == null);
            if (one.at) |at| for (at, other.at.?) |lane, read| try expectApproxEqAbs(lane, read, 1.0 / 128.0);
            try expectEqual(one.normal == null, other.normal == null);
            if (one.normal) |normal| {
                var along: f32 = 0;
                for (normal, other.normal.?) |lane, read| along += lane * read;
                try expect(along > 0.9995);
            }
        }
    }
}

test "directions survive all round, and one of no length points up" {
    var buffer: [64]u8 = undefined;
    var out: [cues.max_count]cues.Sent = undefined;
    var worst: f32 = 1;
    for (0..500) |index| {
        const turn = @as(f32, @floatFromInt(index)) * 2.399963;
        const up = 1 - 2 * (@as(f32, @floatFromInt(index)) + 0.5) / 500;
        const out_by = @sqrt(1 - up * up);
        const direction = [3]f32{ @cos(turn) * out_by, up, @sin(turn) * out_by };
        const bytes = cues.encode(&buffer, &.{.{ .number = 1, .tick = 5, .normal = direction }}, 5).?;
        const read = cues.decode(bytes, &out, 5, 1, 1).?[0].normal.?;
        worst = @min(worst, direction[0] * read[0] + direction[1] * read[1] + direction[2] * read[2]);
    }
    // A degree at most, and what most cues are about comes through exactly.
    try expect(worst > 0.99984);
    for ([_][3]f32{ .{ 0, 1, 0 }, .{ 0, -1, 0 }, .{ 1, 0, 0 }, .{ 0, 0, -1 } }) |axis| {
        const bytes = cues.encode(&buffer, &.{.{ .number = 1, .tick = 5, .normal = axis }}, 5).?;
        try std.testing.expectEqual(axis, cues.decode(bytes, &out, 5, 1, 1).?[0].normal.?);
    }
    const none = cues.encode(&buffer, &.{.{ .number = 1, .tick = 5, .normal = .{ 0, 0, 0 } }}, 5).?;
    const read = cues.decode(none, &out, 5, 1, 1).?[0].normal.?;
    try expect(std.math.isFinite(read[0]) and std.math.isFinite(read[1]) and std.math.isFinite(read[2]));
}

test "a cue about somebody is three bytes, one at a place nine" {
    const about = cues.Sent{ .number = 2, .tick = 100, .name = 3, .entity = 40 };
    try expect(cues.sizeOf(&about, 1, 100) <= 24);
    const placed = cues.Sent{ .number = 2, .tick = 100, .name = 3, .at = .{ 12.5, 1, -40 }, .normal = .{ 0, 1, 0 } };
    try expect(cues.sizeOf(&placed, 1, 100) <= 80);
}

test "what is cut short or made up is refused, and never read past its end" {
    const sent = [_]cues.Sent{
        .{ .number = 9, .tick = 50, .name = 20, .entity = 900, .at = .{ 1, 2, 3 }, .normal = .{ 1, 0, 0 }, .scale = 3, .seed = 77, .nth = 1, .part = .{ .slot = 1, .number = 5 } },
        .{ .number = 10, .tick = 50, .name = 2 },
    };
    var buffer: [128]u8 = undefined;
    const bytes = cues.encode(&buffer, &sent, 50).?;
    var out: [cues.max_count]cues.Sent = undefined;
    for (0..bytes.len) |len| {
        if (cues.decode(bytes[0..len], &out, 50, 9, 1)) |got| try expect(got.len <= sent.len);
    }
    var random = std.Random.DefaultPrng.init(3);
    var noise: [64]u8 = undefined;
    for (0..4000) |_| {
        random.random().bytes(&noise);
        const got = cues.decode(noise[0..random.random().uintLessThan(usize, noise.len)], &out, 1000, 1000, 1) orelse continue;
        for (got) |*one| {
            try expect(one.name < cues.max_names and std.math.isFinite(one.scale) and one.scale > 0);
            if (one.at) |at| for (at) |lane| try expect(std.math.isFinite(lane));
        }
    }
    // Too many, or none, is no message.
    try expect(cues.encode(&buffer, &.{}, 1) == null);
}

test "names travel in order, a hostile list ends where it lies" {
    const names = [_]cue_ops.Name{ cue_ops.Name.of("hit"), cue_ops.Name.of("doors/slam"), cue_ops.Name.of("sounds/bell.wav") };
    var buffer: [24]u8 = undefined;
    var count: usize = 0;
    const bytes = cues.encodeNames(&buffer, &names, 7, &count);
    // The third does not fit: it goes with the next message.
    try expectEqual(@as(usize, 2), count);
    var reader = cues.NameReader.init(bytes).?;
    try expectEqual(@as(usize, 7), reader.first);
    try std.testing.expectEqualStrings("hit", reader.next().?.slice());
    try std.testing.expectEqualStrings("doors/slam", reader.next().?.slice());
    try expect(reader.next() == null);
    // A length past the end, a length of nothing, one longer than a name is.
    var long: [258]u8 = @splat('x');
    long[0..3].* = .{ 0, 0, 255 };
    for ([_][]const u8{ "\x00\x00\x05ab", "\x00\x00\x00abc", &long }) |hostile| {
        var lying = cues.NameReader.init(hostile).?;
        try expect(lying.next() == null);
        try expect(lying.next() == null);
    }
    try expect(cues.NameReader.init("\x01") == null);
}
