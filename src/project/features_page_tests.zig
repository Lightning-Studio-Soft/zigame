//! `docs/FEATURES.md` is what the list says today, and reads right: every row is
//! on it, what is typed is set as code, and a link leads to a heading.
const std = @import("std");
const doc_sections = @import("doc_sections.zig");
const engine_docs = @import("engine_docs.zig");
const page = @import("features_page.zig");

const Writer = std.Io.Writer;
const testing = std.testing;

test "features page: docs/FEATURES.md is what the list says today" {
    var now: Writer.Allocating = .init(testing.allocator);
    defer now.deinit();
    try page.write(&now.writer);
    const kept = doc_sections.find("FEATURES.md") orelse "";
    if (std.mem.eql(u8, kept, now.written())) return;
    var line: usize = 1;
    var old = std.mem.splitScalar(u8, kept, '\n');
    var new = std.mem.splitScalar(u8, now.written(), '\n');
    while (new.next()) |wanted| : (line += 1) {
        const found = old.next() orelse "(the end)";
        if (std.mem.eql(u8, found, wanted)) continue;
        std.debug.print("{s}:{d} says\n  {s}\nand the list says\n  {s}\n", .{ page.path, line, found, wanted });
        break;
    }
    std.debug.print("Write it again: zig-out/bin/{s}\n", .{page.command});
    return error.FeaturesPageIsOld;
}

test "features page: it is in every project, under the name the answers give" {
    try testing.expectEqualStrings(engine_docs.dir_path ++ "/FEATURES.md", page.shipped_path);
    for (engine_docs.shipped) |name| {
        if (std.mem.eql(u8, name, "FEATURES.md")) return;
    }
    return error.NotShipped;
}

fn expectWritten(wanted: []const u8, text: []const u8, reader: page.Reader) !void {
    var buffer: [256]u8 = undefined;
    var writer: Writer = .fixed(&buffer);
    try page.writeText(&writer, text, reader);
    try testing.expectEqualStrings(wanted, writer.buffered());
}

fn expectText(wanted: []const u8, text: []const u8) !void {
    return expectWritten(wanted, text, .page);
}

test "features page: what is typed is set as code, and nothing else is markup" {
    try expectText("`/blender` finds it. See `.zigame/videos`.", "/blender finds it. See .zigame/videos.");
    try expectText("Then `zigame net host <project>` opens a match.", "Then zigame net host <project> opens a match.");
    try expectText("`zigame build <project> --web`.", "zigame build <project> --web.");
    try expectText("`zigame capture <project> --size 1920x1080`, then `--update <address>` with it", "zigame capture <project> --size 1920x1080, then --update <address> with it");
    try expectText("`zigame --help` lists them. zigame makes games.", "zigame --help lists them. zigame makes games.");
    try expectText("Then `--update https://…` with each release.", "Then --update https://… with each release.");
    // Behind a colon a command is what is left of the sentence, its last word included.
    try expectText("In a terminal: `zigame publish <project> connect`. zigame waits.", "In a terminal: zigame publish <project> connect. zigame waits.");
    try expectText("Run `zigame publish <project>` in one.", "Run zigame publish <project> in one.");
    // A key, a folder and a star are text.
    try expectText("Type / or press Ctrl+\\` in zigame/\\<its name> \\*", "Type / or press Ctrl+` in zigame/<its name> *");
}

test "features page: the chat gets the same code, without a backslash it would show" {
    try expectWritten("Then `zigame net host <project>` opens it in zigame/<its name>.", "Then zigame net host <project> opens it in zigame/<its name>.", .chat);
    // The key would begin a code that ends at the next command.
    try expectWritten("``Ctrl+` `` opens the log. `/check` reads the project.", "Ctrl+` opens the log. /check reads the project.", .chat);
}

test "features page: a heading's anchor is the one the pages give it" {
    var buffer: [128]u8 = undefined;
    for ([_][2][]const u8{
        .{ "The chat", "the-chat" },       .{ "Tripo (on the person's own account)", "tripo-on-the-persons-own-account" },
        .{ "Play tests — `tests/*.lua`", "play-tests--testslua" },
        .{ "FBX and OBJ", "fbx-and-obj" },
        .{ "Examples — finished small games to open as a copy", "examples--finished-small-games-to-open-as-a-copy" },
    }) |pair| {
        var writer: Writer = .fixed(&buffer);
        try page.writeAnchor(&writer, pair[0]);
        try testing.expectEqualStrings(pair[1], writer.buffered());
    }
}
