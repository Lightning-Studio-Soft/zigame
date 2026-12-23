//! Tests for how a trigger pushes back (`runtime/trigger_feel.zig`).
const std = @import("std");
const trigger_feel = @import("trigger_feel.zig");

const Feel = trigger_feel.Feel;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

fn readText(text: []const u8) !?Feel {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    return trigger_feel.read(parsed.value);
}

fn writeText(feel: Feel, buffer: []u8) ![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    var jws: std.json.Stringify = .{ .writer = &writer, .options = .{} };
    try trigger_feel.write(&jws, &feel);
    return writer.buffered();
}

test "a feel is a word, or its numbers, and is written as short as it can be" {
    var buffer: [256]u8 = undefined;
    for ([_][]const u8{
        "\"weapon\"",
        "\"none\"",
        "{\"kind\":\"weapon\",\"from\":0.2,\"to\":0.7,\"strength\":1}",
        "{\"kind\":\"buzz\",\"hertz\":45}",
        "{\"kind\":\"resist\",\"from\":0}",
    }) |text| {
        const feel = (try readText(text)).?;
        try std.testing.expectEqualStrings(text, try writeText(feel, &buffer));
    }
    try std.testing.expectEqualStrings("\"resist\"", try writeText((try readText("{\"kind\":\"resist\",\"strength\":0.8}")).?, &buffer));
    for ([_][]const u8{ "7", "\"wall\"", "{}", "{\"kind\":3}", "{\"kind\":\"weapon\",\"from\":2}", "{\"kind\":\"weapon\",\"to\":\"far\"}", "{\"kind\":\"buzz\",\"hertz\":0}", "{\"kind\":\"buzz\",\"hertz\":1e9}", "{\"kind\":\"weapon\",\"strength\":-1}", "[]", "null" }) |wrong| {
        errdefer std.debug.print("{s}\n", .{wrong});
        try expectEqual(@as(?Feel, null), try readText(wrong));
    }
}

test "two feels are the same when a finger could not tell them apart" {
    const weapon: Feel = .{ .kind = .weapon };
    try expect(weapon.eql(&.{ .kind = .weapon, .hertz = 90 }));
    try expect(!weapon.eql(&.{ .kind = .weapon, .to = 0.9 }));
    try expect(!weapon.eql(&.{ .kind = .resist }));
    const none: Feel = .{};
    try expect(none.eql(&.{ .kind = .weapon, .strength = 0 }));
    try expect(!none.eql(&weapon));
}

test "what a DualSense is sent: which triggers, where, how hard, how fast" {
    const bytes = trigger_feel.packet(&.{ .left = .{ .kind = .buzz, .from = 0.5, .strength = 0.5, .hertz = 40 }, .right = .{ .kind = .weapon, .from = 0.3, .to = 0.6, .strength = 1 } });
    try expectEqual(@as(usize, 47), bytes.len);
    // Both triggers count, and nothing else of its state does.
    try expectEqual(@as(u8, 0x0c), bytes[0]);
    for (bytes[1..10]) |byte| try expectEqual(@as(u8, 0), byte);
    for (bytes[32..]) |byte| try expectEqual(@as(u8, 0), byte);
    // The weapon: a wall from the third step to the sixth, as hard as it goes.
    try std.testing.expectEqualSlices(u8, &.{ 0x25, 0b0100_1000, 0, 7, 0, 0, 0, 0, 0, 0, 0 }, bytes[10..21]);
    // The buzz: steps five to nine, each at half (three of seven), 40 a second.
    const forces: u32 = 3 << 15 | 3 << 18 | 3 << 21 | 3 << 24 | 3 << 27;
    var wanted: [11]u8 = .{ 0x26, 0b1110_0000, 0b11, 0, 0, 0, 0, 0, 0, 40, 0 };
    std.mem.writeInt(u32, wanted[3..7], forces, .little);
    try std.testing.expectEqualSlices(u8, &wanted, bytes[21..32]);

    const off = trigger_feel.packet(&.{});
    try expectEqual([2]u8{ 0x05, 0x05 }, .{ off[10], off[21] });
    try std.testing.expectEqualSlices(u8, off[10..21], off[21..32]);
}

test "a wall ends after it begins wherever the numbers put it, and stays where the trigger has steps" {
    for ([_]f32{ 0, 0.05, 0.3, 0.7, 0.95, 1 }) |from| for ([_]f32{ 0, 0.3, 0.71, 1 }) |to| {
        const bytes = trigger_feel.packet(&.{ .right = .{ .kind = .weapon, .from = from, .to = to } });
        const which = std.mem.readInt(u16, bytes[11..13], .little);
        try expectEqual(@as(u16, 2), @popCount(which));
        try expect(@ctz(which) >= 2 and 15 - @clz(which) <= 8);
    };
    const all = trigger_feel.packet(&.{ .left = .{ .kind = .resist, .from = 0, .strength = 1 } });
    try expectEqual(@as(u16, 0x3ff), std.mem.readInt(u16, all[22..24], .little));
    try expectEqual(@as(u32, 0x3fff_ffff), std.mem.readInt(u32, all[24..28], .little));
}

test "a trigger that only shakes kicks once as the wall gives way, and buzzes while it is held" {
    var one: trigger_feel.Imitation = .{};
    const weapon: Feel = .{ .kind = .weapon, .to = 0.6, .strength = 1 };
    var frames: usize = 0;
    for ([_]f32{ 0.1, 0.4, 0.59, 0.61, 0.8, 1, 1, 1, 1, 1, 0.9, 0.4, 0 }) |pull| {
        const level = one.step(&weapon, pull);
        if (level > 0) frames += 1;
        if (pull < 0.6) try expectEqual(@as(f32, 0), level);
    }
    try expectEqual(@as(usize, 4), frames);
    // Pulled through again: again.
    try expectEqual(@as(f32, 1), one.step(&weapon, 0.7));
    // Another feel ends what was left of the kick.
    try expectEqual(@as(f32, 0), one.step(&.{}, 0.7));
    try expectEqual(@as(f32, 0), one.step(&weapon, 0.7));

    const buzz: Feel = .{ .kind = .buzz, .from = 0.5, .strength = 0.5 };
    try expectEqual(@as(f32, 0), one.step(&buzz, 0.5));
    for (0..10) |_| try expect(one.step(&buzz, 0.6) > 0);
    const resist: Feel = .{ .kind = .resist, .from = 0.2 };
    try expect(one.step(&resist, 0.8) > 0);
    try expectEqual(@as(f32, 0), one.step(&resist, 0.8));
    try expectEqual(@as(f32, 0), one.step(&resist, 0.3));
}

const action_map = @import("action_map.zig");
const action_context = @import("action_context.zig");

fn mapFrom(text: []const u8) !action_map.ActionMap {
    return action_map.fromManifestJson(allocator, text);
}

test "a trigger feels like the action behind it says, and an action on a button says it to nobody" {
    var map = try mapFrom(
        \\{ "input": {
        \\  "fire":  { "axes": ["righttrigger"], "keys": ["F"], "feel": "weapon" },
        \\  "brake": { "axes": ["lefttrigger"], "feel": { "kind": "resist", "from": 0.1 } },
        \\  "jump":  { "buttons": ["south"], "feel": "buzz" },
        \\  "throw": { "axes": ["leftshoulder+righttrigger"], "feel": "buzz" }
        \\} }
    );
    defer map.deinit();
    try expect(map.hasFeels());
    var said: trigger_feel.Said = .{};
    const pair = trigger_feel.pairOf(&map, 0, &said, 1);
    try expectEqual(trigger_feel.Kind.weapon, pair.right.kind);
    try expectEqual(trigger_feel.Kind.resist, pair.left.kind);
    try expectEqual(@as(f32, 0.1), pair.left.from);
    // A script has the last word, for the player it names.
    try expect(said.set(1, "Fire", .{ .kind = .buzz, .hertz = 12 }));
    try expect(said.set(1, "brake", .{ .kind = .none }));
    const other = trigger_feel.pairOf(&map, 0, &said, 1);
    try expectEqual(trigger_feel.Kind.buzz, other.right.kind);
    try expect(other.left.isNone());
    try expect(trigger_feel.pairOf(&map, 0, &said, 2).eql(&pair));
    // And takes it back.
    try expect(said.set(1, "fire", null));
    try expect(said.set(1, "brake", null));
    try expectEqual(@as(usize, 0), said.count);
    try expect(trigger_feel.pairOf(&map, 0, &said, 1).eql(&pair));
}

test "the action whose context is on, and the highest, has the trigger" {
    var map = try mapFrom(
        \\{ "input": {
        \\  "contexts": [ { "name": "on_foot", "on": true }, { "name": "driving", "priority": 10 } ],
        \\  "fire": { "axes": ["righttrigger"], "feel": "weapon", "contexts": ["on_foot"] },
        \\  "gas":  { "axes": ["righttrigger"], "kind": "axis", "contexts": ["driving"] },
        \\  "brake": { "axes": ["lefttrigger"], "kind": "axis", "feel": "resist", "contexts": ["driving"] }
        \\} }
    );
    defer map.deinit();
    const said: trigger_feel.Said = .{};
    const on_foot = action_context.bit(0);
    const driving = action_context.bit(1);
    const walking = trigger_feel.pairOf(&map, on_foot, &said, 1);
    try expectEqual(trigger_feel.Kind.weapon, walking.right.kind);
    try expect(walking.left.isNone());
    // The car has the trigger while both are on, and says nothing of it.
    const both = trigger_feel.pairOf(&map, on_foot | driving, &said, 1);
    try expect(both.right.isNone());
    try expectEqual(trigger_feel.Kind.resist, both.left.kind);
    try expect(trigger_feel.pairOf(&map, 0, &said, 1).isNone());
}

test "what a script says of its actions has room for a few and says when it has none" {
    var said: trigger_feel.Said = .{};
    var buffer: [16]u8 = undefined;
    for (0..trigger_feel.Said.max_rows) |index| {
        try expect(said.set(1, try std.fmt.bufPrint(&buffer, "action{d}", .{index}), .{ .kind = .resist }));
    }
    try expect(!said.set(1, "one_more", .{ .kind = .resist }));
    // The same one again takes no more room, and nothing said is nothing to take back.
    try expect(said.set(1, "action3", .{ .kind = .buzz }));
    try expect(said.set(1, "never", null));
}
