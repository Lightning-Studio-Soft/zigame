//! Tests for the Morph component (struct and descriptors; the weights are
//! applied by `animation/morph.zig`).
const std = @import("std");
const components = @import("mod.zig");

test "Morph defaults: every weight 0, added not replacing" {
    const morph = components.Morph{};
    for (0..8) |index| try std.testing.expectEqual(@as(f32, 0), morph.weight(index));
    try std.testing.expect(!morph.replace);
}

test "Morph.weight reads targets 0-3 from weights and 4-7 from more_weights" {
    const morph = components.Morph{ .weights = .{ 0.1, 0.2, 0.3, 0.4 }, .more_weights = .{ 0.5, 0.6, 0.7, 0.8 } };
    try std.testing.expectEqual(@as(f32, 0.1), morph.weight(0));
    try std.testing.expectEqual(@as(f32, 0.4), morph.weight(3));
    try std.testing.expectEqual(@as(f32, 0.5), morph.weight(4));
    try std.testing.expectEqual(@as(f32, 0.8), morph.weight(7));
    try std.testing.expectEqual(@as(f32, 0), morph.weight(8));
}

test "morph_meta describes every field" {
    try std.testing.expectEqualStrings("Morph", components.morph_meta.name);
    try std.testing.expectEqualStrings("Animation", components.morph_meta.category);
    try std.testing.expectEqual(@as(usize, 4), components.morph_meta.fields.len);
}

fn expectPair(iterator: *components.morph_mod.NamedIterator, name: []const u8, weight: f32) !void {
    const pair = iterator.next() orelse return error.TestExpectedPair;
    try std.testing.expectEqualStrings(name, pair.name);
    try std.testing.expectEqual(weight, pair.weight);
}

test "Morph.named reads name=weight pairs in order, a bare name as 1, any separator" {
    var morph = components.Morph{};
    morph.setNamed("blink=1  happy=0.5,aa;ee=0.25\toh=-0.5");
    var pairs = morph.namedWeights();
    try expectPair(&pairs, "blink", 1);
    try expectPair(&pairs, "happy", 0.5);
    try expectPair(&pairs, "aa", 1);
    try expectPair(&pairs, "ee", 0.25);
    try expectPair(&pairs, "oh", -0.5);
    try std.testing.expect(pairs.next() == null);
}

test "Morph.named skips a pair whose weight is not a number, and an empty name" {
    var morph = components.Morph{};
    morph.setNamed("blink=lots =1 smile=nan happy=0.75");
    var pairs = morph.namedWeights();
    try expectPair(&pairs, "happy", 0.75);
    try std.testing.expect(pairs.next() == null);
    // Empty: nothing at all.
    var empty = (components.Morph{}).namedWeights();
    try std.testing.expect(empty.next() == null);
}

test "Morph.setNamed cuts a text too long at the last whole pair" {
    var morph = components.Morph{};
    var long: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&long);
    for (0..40) |index| try writer.print("target{d}=1 ", .{index});
    morph.setNamed(writer.buffered());
    const kept = morph.namedText();
    try std.testing.expect(kept.len < components.morph_mod.named_capacity);
    var pairs = morph.namedWeights();
    var count: usize = 0;
    while (pairs.next()) |pair| : (count += 1) try std.testing.expectEqual(@as(f32, 1), pair.weight);
    // Every pair kept is whole: ten "targetN=1 " (10 bytes) and twelve
    // "targetNN=1 " (11) end at byte 231; the 23rd would cross byte 239.
    try std.testing.expectEqual(@as(usize, 22), count);
}
