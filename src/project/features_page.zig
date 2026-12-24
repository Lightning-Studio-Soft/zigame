//! **`docs/FEATURES.md`, written from the list** (`features.zig` and
//! `facts.zig`): everything zigame can do on one page, for a person who may not
//! have opened it yet. `zigame docs features --out docs/FEATURES.md` writes it, and
//! `features_page_tests.zig` holds the file to what this writes, so a new row is
//! on the page or a test says how to put it there.
const std = @import("std");
const features = @import("features.zig");
const facts = @import("facts.zig");

const Writer = std.Io.Writer;

/// The page, from the root of the engine's own repository.
pub const path = "docs/FEATURES.md";
/// The same page in a project (`engine_docs.shipped`).
pub const shipped_path = ".zigame/docs/FEATURES.md";
/// What writes it again.
pub const command = "zigame docs features --out " ++ path;

/// The heading over the facts.
const questions_title = "What people ask first";

/// Writes the page.
pub fn write(writer: *Writer) Writer.Error!void {
    try writer.writeAll("# What zigame can do\n\n<!-- generated: " ++ command ++ " -->\n\n" ++
        \\zigame makes games: you say what you want in the chat, a coding agent builds it, and you play
        \\it beside the chat while it grows. This page is everything it can do, then what people ask
        \\before they begin.
        \\
        \\**Looking for one thing?** Ask your agent in your own words, or type `/help` and a word in the
        \\chat (`/help trailer`): the answer says where to click, what it needs, and whether your
        \\computer has it. In a terminal it is `zigame features trailer`.
        \\
        \\Asking is how most of it is done, and that needs a coding agent: Claude Code, Codex or
        \\Antigravity CLI on your own account, or Gemini CLI with a paid API key. On a Mac, read Ctrl as Cmd.
        \\
        \\
    );
    for (std.enums.values(features.Area)) |area| {
        try writeLink(writer, area.title(), "");
        try writer.writeAll(" ·\n");
    }
    try writeLink(writer, questions_title, "");
    try writer.writeAll("\n");
    for (std.enums.values(features.Area)) |area| {
        try writer.print("\n## {s}\n\n{s}\n", .{ area.title(), area.about() });
        for (features.documented) |*feature| {
            if (feature.area == area) try writeFeature(writer, feature);
        }
    }
    try writer.print("\n## {s}\n", .{questions_title});
    for (facts.documented) |*fact| {
        try writer.print("\n### {s}\n\n", .{fact.name});
        try writeText(writer, fact.answer, .page);
        if (fact.doc) |doc| try writeMore(writer, doc);
        try writer.writeAll("\n");
    }
}

fn writeFeature(writer: *Writer, feature: *const features.Feature) Writer.Error!void {
    try writer.print("\n### {s}\n\n", .{feature.name});
    try writeText(writer, feature.what, .page);
    if (std.mem.eql(u8, feature.since, facts.newest)) try writer.writeAll(" *New in " ++ facts.newest ++ ".*");
    try writeMore(writer, feature.doc);
    try writer.writeAll("\n\n- **Where:** ");
    try writeText(writer, feature.how, .page);
    for (feature.needs) |need| {
        // Said once, at the top of the page.
        if (need == .agent) continue;
        try writer.writeAll("\n- **Needs:** ");
        try writeText(writer, need.says(), .page);
        try writer.writeAll(".");
    }
    try writer.writeAll("\n- **Say:** \u{201C}");
    try writeText(writer, feature.ask, .page);
    try writer.writeAll("\u{201D}\n");
}

fn writeMore(writer: *Writer, doc: features.Section) Writer.Error!void {
    try writer.print(" [Read more]({s}#", .{doc.file});
    try writeAnchor(writer, doc.heading);
    try writer.writeAll(")");
}

/// `[title](file#anchor)`.
fn writeLink(writer: *Writer, title: []const u8, file: []const u8) Writer.Error!void {
    try writer.print("[{s}]({s}#", .{ title, file });
    try writeAnchor(writer, title);
    try writer.writeAll(")");
}

/// What reads the Markdown.
pub const Reader = enum {
    /// A page of the docs: a `\` before a mark keeps it a character.
    page,
    /// The editor's chat, which knows no `\`.
    chat,
};

/// The rows are plain text. In Markdown what is typed is set as code (`/blender`,
/// `zigame build <project> --web`), and nothing else in them is markup.
pub fn writeText(writer: *Writer, text: []const u8, reader: Reader) Writer.Error!void {
    var at: usize = 0;
    while (at < text.len) {
        if (at == 0 or text[at - 1] == ' ') {
            const typed = typedLength(text[at..], at > 1 and text[at - 2] == ':');
            if (typed != 0) {
                try writer.print("`{s}`", .{text[at..][0..typed]});
                at += typed;
                continue;
            }
            // A key with a ` in it would begin a code of its own.
            const word = text[at .. std.mem.indexOfScalarPos(u8, text, at, ' ') orelse text.len];
            if (reader == .chat and std.mem.indexOfScalar(u8, word, '`') != null) {
                try writer.print("``{s} ``", .{word});
                at += word.len;
                continue;
            }
        }
        switch (text[at]) {
            '<', '*', '`', '[' => if (reader == .page) try writer.writeByte('\\'),
            else => {},
        }
        try writer.writeByte(text[at]);
        at += 1;
    }
}

/// How much of `text` is a command or a path of the project's, from its start; 0
/// when it begins with neither. `alone` is a command behind a colon, which goes on
/// to the end of its sentence: "In a terminal: zigame publish <project> connect."
fn typedLength(text: []const u8, alone: bool) usize {
    if (text.len > 1 and text[0] == '/' and std.ascii.isLower(text[1])) return wordLength(text, "_-/");
    if (std.mem.startsWith(u8, text, ".zigame/")) return wordLength(text, "_-/.");
    if (!std.mem.startsWith(u8, text, "zigame ") and !std.mem.startsWith(u8, text, "--")) return 0;
    // `zigame net host <project>`: words, then what they are given. The sentence
    // goes on after that.
    var length: usize = 0;
    var after_flag = false;
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    while (words.next()) |word| {
        const bare = std.mem.trimEnd(u8, word, ".,;:");
        const is_flag = std.mem.startsWith(u8, bare, "--");
        const is_value = std.mem.startsWith(u8, bare, "<") or
            (after_flag and (std.mem.indexOfAny(u8, bare, "0123456789") != null or std.mem.startsWith(u8, bare, "https://")));
        if (is_flag or is_value or (alone and length != 0)) length = words.index - word.len + bare.len else if (length != 0) break;
        if (bare.len != word.len) break;
        after_flag = is_flag;
    }
    return length;
}

/// The small letters, digits and `also` that `text` begins with, without a full
/// stop at their end.
fn wordLength(text: []const u8, also: []const u8) usize {
    var length: usize = 0;
    while (length < text.len and (std.ascii.isLower(text[length]) or std.ascii.isDigit(text[length]) or std.mem.indexOfScalar(u8, also, text[length]) != null)) length += 1;
    return std.mem.trimEnd(u8, text[0..length], ".").len;
}

/// The id a heading has on a page (`tools/docs_site/markdown.zig`'s `slugify`,
/// and GitHub's): small letters, a `-` for each space, no punctuation.
pub fn writeAnchor(writer: *Writer, heading: []const u8) Writer.Error!void {
    for (heading) |byte| switch (byte) {
        'A'...'Z' => try writer.writeByte(std.ascii.toLower(byte)),
        'a'...'z', '0'...'9', '-', '_' => try writer.writeByte(byte),
        ' ' => try writer.writeByte('-'),
        else => {},
    };
}

test {
    _ = @import("features_page_tests.zig");
}
