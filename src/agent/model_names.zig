//! **A model's name as people read it**: "Opus 5.6" for `claude-opus-5-6`.
//!
//! The CLIs name their models themselves (`models.ModelList`), so a caller
//! asks `ModelList.nameOf`, which uses the CLI's own name and comes here only
//! for a bare slug: the one a session reports it runs, a saved choice the CLI
//! no longer lists, a CLI that names a model by its slug. A slug of no family
//! below is shown as it is, never guessed at. Pure: no allocation.
//!
//! The slug itself stays where a program or a careful reader needs it: files,
//! the command line, MCP answers and the tooltips.
const std = @import("std");

/// Room for any name `format` writes.
pub const max_len = 96;

/// What the CLIs append to a model run with the million-token window.
const long_context = "[1m]";

/// **`slug` as a name**, in `buffer` (`max_len` always fits a slug the CLIs
/// use); `slug` itself when it is of no family known here.
pub fn format(buffer: []u8, slug: []const u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    const named = write(&writer, slug) catch return slug;
    return if (named) writer.buffered() else slug;
}

/// Whether `slug` is of a family this file names.
pub fn known(slug: []const u8) bool {
    var buffer: [max_len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    return write(&writer, slug) catch false;
}

fn write(writer: *std.Io.Writer, slug: []const u8) std.Io.Writer.Error!bool {
    var bare = slug;
    const long = std.ascii.endsWithIgnoreCase(bare, long_context);
    if (long) bare = bare[0 .. bare.len - long_context.len];
    // A provider's own path: `anthropic/…`, `models/…`, `us.anthropic.…`.
    if (std.mem.findScalarLast(u8, bare, '/')) |at| bare = bare[at + 1 ..];
    if (std.mem.find(u8, bare, "anthropic.")) |at| bare = bare[at + "anthropic.".len ..];

    const named = if (cutPrefix(bare, "claude-")) |rest|
        try writeClaude(writer, rest)
    else if (cutPrefix(bare, "gpt-")) |rest|
        try writeGpt(writer, rest)
    else if (cutPrefix(bare, "gemini-")) |rest|
        try writeGemini(writer, rest)
    else if (cutPrefix(bare, "codex-")) |rest|
        try writeWords(writer, "Codex", rest)
    else
        try writeAlias(writer, bare);
    if (named and long) try writer.writeAll(" (1M)");
    return named;
}

/// `opus-5-6`, `haiku-5-5-20260810`, `opus-4-1@20250805`, `opus-5-6-v1:0` and
/// the older order `3-5-sonnet-20241022`: the family, then its version.
fn writeClaude(writer: *std.Io.Writer, rest: []const u8) std.Io.Writer.Error!bool {
    var family: ?[]const u8 = null;
    var version: [2][]const u8 = undefined;
    var version_len: usize = 0;
    var ended = false;
    var parts = std.mem.tokenizeAny(u8, rest, "-@");
    while (parts.next()) |part| {
        // A date, `latest` or a cloud's revision ends the name.
        if (isDate(part) or std.mem.eql(u8, part, "latest") or isRevision(part)) {
            ended = true;
            continue;
        }
        if (ended) return false;
        if (isNumber(part)) {
            if (version_len == version.len) return false;
            version[version_len] = part;
            version_len += 1;
        } else if (family == null and isFamily(part)) {
            family = part;
        } else return false;
    }
    const word = family orelse return false;
    if (version_len == 0) return false;
    try writeCapitalised(writer, word);
    try writer.print(" {s}", .{version[0]});
    if (version_len == 2) try writer.print(".{s}", .{version[1]});
    return true;
}

/// `gpt-5.5` and `gpt-6-astra`, spelled as Codex's own catalog spells them:
/// "GPT-5.5", "GPT-6-Astra".
fn writeGpt(writer: *std.Io.Writer, rest: []const u8) std.Io.Writer.Error!bool {
    var parts = std.mem.tokenizeScalar(u8, rest, '-');
    const version = parts.next() orelse return false;
    if (!std.ascii.isDigit(version[0])) return false;
    try writer.print("GPT-{s}", .{version});
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "latest")) continue;
        try writer.writeByte('-');
        try writeCapitalised(writer, part);
    }
    return true;
}

/// `gemini-2.5-pro`, `gemini-3.5-flash-lite`: "Gemini 2.5 Pro", "Gemini 3.5
/// Flash-Lite", the way the models are sold.
fn writeGemini(writer: *std.Io.Writer, rest: []const u8) std.Io.Writer.Error!bool {
    if (rest.len == 0 or !std.ascii.isDigit(rest[0])) return false;
    try writer.writeAll("Gemini");
    var after_flash = false;
    var parts = std.mem.tokenizeScalar(u8, rest, '-');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "latest")) continue;
        const joined = after_flash and std.mem.eql(u8, part, "lite");
        try writer.writeByte(if (joined) '-' else ' ');
        try writeCapitalised(writer, part);
        after_flash = std.mem.eql(u8, part, "flash");
    }
    return true;
}

/// `codex-auto-review`: "Codex Auto Review".
fn writeWords(writer: *std.Io.Writer, first: []const u8, rest: []const u8) std.Io.Writer.Error!bool {
    try writer.writeAll(first);
    var parts = std.mem.tokenizeScalar(u8, rest, '-');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "latest")) continue;
        try writer.writeByte(' ');
        try writeCapitalised(writer, part);
    }
    return true;
}

/// Claude Code's family aliases (`--model opus`): the newest of each.
fn writeAlias(writer: *std.Io.Writer, slug: []const u8) std.Io.Writer.Error!bool {
    if (!isFamily(slug)) return false;
    try writeCapitalised(writer, slug);
    return true;
}

fn writeCapitalised(writer: *std.Io.Writer, word: []const u8) std.Io.Writer.Error!void {
    if (word.len == 0) return;
    try writer.writeByte(std.ascii.toUpper(word[0]));
    try writer.writeAll(word[1..]);
}

fn cutPrefix(text: []const u8, prefix: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, text, prefix)) text[prefix.len..] else null;
}

/// A version's number: one or two digits (`5`, `6`), never a date.
fn isNumber(part: []const u8) bool {
    if (part.len > 2) return false;
    for (part) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

fn isDate(part: []const u8) bool {
    if (part.len != 8) return false;
    for (part) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

/// A cloud's revision of a model: `v1:0`, `v2`.
fn isRevision(part: []const u8) bool {
    if (part.len < 2 or part[0] != 'v') return false;
    for (part[1..]) |byte| if (!std.ascii.isDigit(byte) and byte != ':') return false;
    return true;
}

/// Claude's families: a slug of another one is not guessed at (the CLI's own
/// list names it).
fn isFamily(part: []const u8) bool {
    for ([_][]const u8{ "fable", "opus", "sonnet", "haiku" }) |family| if (std.mem.eql(u8, part, family)) return true;
    return false;
}

test {
    _ = @import("model_names_tests.zig");
}
