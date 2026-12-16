//! **The art style the person chose**:
//! whether a `set_art_style` the agent asks to run
//! names a style the person picked on a question card in this session — its
//! key (`low_poly`) or its label (`Low poly`, `art_styles.looks`), found whole
//! and in any case among the answers' chosen labels and the person's own
//! words. Pure: the approve bridge keeps the answers (`AgentSession`) and asks
//! here.
//!
//! An answer and a name are compared NORMALISED (`normalize`): lower case,
//! every run of ASCII characters that is neither a letter nor a digit one
//! space, a space at each end — so "Low-poly", "low_poly" and "LOW POLY" are
//! the same words, and "toon" is found in "Toon, with outlines" but not in
//! "cartoony".
const std = @import("std");
const art_styles = @import("../project/art_styles.zig");

const Allocator = std.mem.Allocator;

/// The longest key or label a style has, normalised, with room to spare.
const max_name_bytes = 64;

/// `text` normalised (see the file's comment) into `allocator`; the caller
/// frees it.
pub fn normalize(allocator: Allocator, text: []const u8) Allocator.Error![]u8 {
    const buffer = try allocator.alloc(u8, text.len + 2);
    const length = normalizeInto(buffer, text).len;
    if (allocator.resize(buffer, length)) return buffer[0..length];
    defer allocator.free(buffer);
    return allocator.dupe(u8, buffer[0..length]);
}

/// A letter, a digit, or any byte of a non-ASCII character (a word in another
/// script stays a word).
fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte >= 0x80;
}

/// `text` normalised into `buffer`, which holds at least `text.len + 2`
/// bytes; the part of `buffer` written.
fn normalizeInto(buffer: []u8, text: []const u8) []u8 {
    buffer[0] = ' ';
    var length: usize = 1;
    for (text) |byte| {
        if (isWordByte(byte)) {
            buffer[length] = std.ascii.toLower(byte);
            length += 1;
        } else if (buffer[length - 1] != ' ') {
            buffer[length] = ' ';
            length += 1;
        }
    }
    if (buffer[length - 1] != ' ') {
        buffer[length] = ' ';
        length += 1;
    }
    return buffer[0..length];
}

/// `name` normalised into `buffer`; null when it might not fit.
fn normalizeName(buffer: []u8, name: []const u8) ?[]const u8 {
    if (name.len + 2 > buffer.len) return null;
    return normalizeInto(buffer, name);
}

/// **The look the person chose**, when `style_name` (a `set_art_style`
/// request's `style`) is a style — never `none` — whose key or label is found
/// whole in one of `normalized_answers` (each from `normalize`). Null
/// otherwise: the request asks on a card as any other.
pub fn chosenLook(normalized_answers: []const []const u8, style_name: []const u8) ?*const art_styles.Look {
    const choice = art_styles.Choice.parse(style_name) orelse return null;
    const style = switch (choice) {
        .none => return null,
        .style => |style| style,
    };
    const look = art_styles.look(.{ .style = style });
    var key_buffer: [max_name_bytes]u8 = undefined;
    var label_buffer: [max_name_bytes]u8 = undefined;
    const key = normalizeName(&key_buffer, @tagName(style)) orelse return null;
    const label = normalizeName(&label_buffer, look.label) orelse return null;
    for (normalized_answers) |answer| {
        if (std.mem.indexOf(u8, answer, key) != null) return look;
        if (std.mem.indexOf(u8, answer, label) != null) return look;
    }
    return null;
}

test {
    _ = @import("chosen_style_tests.zig");
}
