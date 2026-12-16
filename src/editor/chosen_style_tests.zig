//! `chosen_style.zig`: which `set_art_style` requests name a style the
//! person chose — by key or label, in any case and spelling of the gaps,
//! whole words only, in a chosen label or in the person's own words.
const std = @import("std");
const chosen_style = @import("chosen_style.zig");
const ask_ops = @import("../ops/ask_ops.zig");
const art_styles = @import("../project/art_styles.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

/// `answers` normalised, as the bridge keeps them; free with `freeAll`.
fn normalizeAll(answers: []const []const u8) ![][]u8 {
    const out = try allocator.alloc([]u8, answers.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |text| allocator.free(text);
        allocator.free(out);
    }
    for (answers) |answer| {
        out[filled] = try chosen_style.normalize(allocator, answer);
        filled += 1;
    }
    return out;
}

fn freeAll(answers: [][]u8) void {
    for (answers) |text| allocator.free(text);
    allocator.free(answers);
}

fn chosenLabel(answers: []const []const u8, style: []const u8) !?[]const u8 {
    const normalized = try normalizeAll(answers);
    defer freeAll(normalized);
    const look = chosen_style.chosenLook(normalized, style) orelse return null;
    return look.label;
}

test "an answer is normalised to lower-case words between single spaces" {
    const text = try chosen_style.normalize(allocator, "Toon, with  OUTLINES!");
    defer allocator.free(text);
    try expectEqualStrings(" toon with outlines ", text);
    const empty = try chosen_style.normalize(allocator, "");
    defer allocator.free(empty);
    try expectEqualStrings(" ", empty);
    const accented = try chosen_style.normalize(allocator, "Peinture à l'huile");
    defer allocator.free(accented);
    try expectEqualStrings(" peinture à l huile ", accented);
}

test "a style the person picked is found by its label or its key, in any case and spelling of the gap" {
    // The agent's own labels on the card, as the journey asks.
    try expectEqualStrings("Low poly", (try chosenLabel(&.{ "One level", "Low-poly" }, "low_poly")).?);
    try expectEqualStrings("Toon", (try chosenLabel(&.{"Toon, with outlines"}, "toon")).?);
    // The engine's label, and its key, as the person might type them.
    try expectEqualStrings("Cel anime", (try chosenLabel(&.{"cel ANIME please"}, "anime")).?);
    try expectEqualStrings("Pixel art", (try chosenLabel(&.{"PIXEL_ART"}, "pixel")).?);
    try expectEqualStrings("Retro CRT", (try chosenLabel(&.{"something retro"}, "retro")).?);
}

test "every style is found by its own label and by its own key, so none is out of reach" {
    for (std.enums.values(art_styles.Style)) |style| {
        const look = art_styles.look(.{ .style = style });
        try expectEqualStrings(look.label, (try chosenLabel(&.{look.label}, @tagName(style))).?);
        try expectEqualStrings(look.label, (try chosenLabel(&.{@tagName(style)}, @tagName(style))).?);
    }
}

test "the person's own words count: they ride with the last answer after the joiner, or are the whole answer" {
    try expectEqualStrings("Comic", (try chosenLabel(&.{ "One level", "Low-poly" ++ ask_ops.own_words_joiner ++ "actually, make it comic" }, "comic")).?);
    try expectEqualStrings("Painterly", (try chosenLabel(&.{"something painterly, like a storybook"}, "painterly")).?);
}

test "a style the person did not pick is not chosen, and nor is a word inside another word" {
    try expect((try chosenLabel(&.{ "One level", "Low-poly" }, "toon")) == null);
    try expect((try chosenLabel(&.{"cartoony"}, "toon")) == null);
    try expect((try chosenLabel(&.{"Pixelated"}, "pixel")) == null);
    try expect((try chosenLabel(&.{}, "toon")) == null);
}

test "none and a name that is no style are never chosen" {
    try expect((try chosenLabel(&.{"None"}, "none")) == null);
    try expect((try chosenLabel(&.{"Toon"}, "Toon")) == null);
    try expect((try chosenLabel(&.{"sparkly"}, "sparkly")) == null);
}
