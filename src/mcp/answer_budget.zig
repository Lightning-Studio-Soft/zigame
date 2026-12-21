//! **Lean answers** (round 16): what an engine tool
//! answers the agent stays in its context for the rest of the turn, so a list
//! or a report answers a summary by default and the whole of it on request —
//! `detail: true`, a filter, an offset, `since`. A compact answer stops adding
//! rows once its text reaches `rows_chars` and says how to read the rest, which
//! keeps it under `ceiling`, the budget `lean_answers_tests.zig` holds each of
//! the lean tools to (`list_entities`, `list_assets`, `import_assets` and
//! `fetch_asset`, `get_schema`, `run_tests`, `run_lua`, `logs`, `upgrade_report`, and
//! `get_art_style`, whose default is each style's name, label and summary).
const std = @import("std");

/// What every default answer of a lean tool is held to, in characters.
pub const ceiling: usize = 4_000;

/// Where a compact answer stops adding rows. What is left of `ceiling` is room
/// for the row that crossed it, the counts and the line naming the arguments
/// that read the rest.
pub const rows_chars: usize = 3_000;

/// Whether `text` holds `needle`, ignoring ASCII case; "" matches everything.
/// A list's `filter`: part of a name or a path, as a person types it.
pub fn matches(text: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    return std.ascii.findIgnoreCase(text, needle) != null;
}

/// `text` cut to at most `limit` bytes, never inside a UTF-8 sequence.
pub fn cut(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var end = limit;
    // Back off continuation bytes (10xxxxxx) to the start of a character.
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

test "a filter matches part of a name in any case, and an empty one matches all" {
    try std.testing.expect(matches("Coin 25", "coin 2"));
    try std.testing.expect(matches("assets/Kit/Fox.glb", "KIT/fox"));
    try std.testing.expect(!matches("Coin 25", "coin 3"));
    try std.testing.expect(matches("anything", ""));
    try std.testing.expect(!matches("ab", "abc"));
}

test "a cut never splits a character" {
    try std.testing.expectEqualStrings("ab", cut("ab", 5));
    try std.testing.expectEqualStrings("ab", cut("abcd", 2));
    // "é" is two bytes: a cut at its second byte keeps it whole out.
    try std.testing.expectEqualStrings("a", cut("a\u{e9}b", 2));
    try std.testing.expectEqualStrings("a\u{e9}", cut("a\u{e9}b", 3));
}
