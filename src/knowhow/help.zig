//! **The same answers for a person**: `/help <words>` in the chat and `zigame
//! features [words]` in a terminal, with no agent and at no cost. They ask only
//! what zigame can do and what people ask about it (`about.zig`), never the
//! API: who looks for a trailer has no use for the tool `edit_trail`.
const std = @import("std");
const about = @import("about.zig");
const search = @import("search.zig");
const spelling = @import("spelling.zig");
const words = @import("words.zig");
const facts = @import("../project/facts.zig");
const features = @import("../project/features.zig");
const features_page = @import("../project/features_page.zig");

const Allocator = std.mem.Allocator;

/// Rows an answer holds: the best one whole, the others in a line each.
const most_rows = 3;
/// A row under this share of the best one's score is left out.
const row_floor: f32 = 0.5;
/// The share of the question the best row has words for, from which on it is the
/// answer and not only near it. Under half of it the row is as often another thing.
const answered_share: f32 = 0.5;

/// What a question finds, before it is written.
pub const Found = struct {
    /// The question without what stands around it.
    text: []const u8,
    /// Best first.
    rows: []const search.Hit = &.{},
    /// It asks for everything zigame can do, so for no row.
    everything: bool = false,
    /// How its misspelt words were read, as a line of the answer; or empty.
    read_as: []const u8 = "",
};

/// The rows `asked` reaches.
pub fn find(arena: Allocator, list: *const about.List, asked: []const u8) error{OutOfMemory}!Found {
    var found: Found = .{ .text = std.mem.trim(u8, asked, " \t\r\n?.!\"'`/") };
    if (about.isOverview(found.text)) {
        found.everything = true;
        return found;
    }
    const read = try spelling.correct(arena, &list.vocabulary, found.text, Known{ .list = list }, &found.read_as);
    if (try about.troubleRows(arena, &list.index, read)) |rows| {
        found.rows = rows;
        return found;
    }
    const rows = try about.rank(arena, &list.index, read);
    var count: usize = 0;
    while (count < rows.len and count < most_rows and rows[count].score >= rows[0].score * row_floor) count += 1;
    found.rows = rows[0..count];
    return found;
}

/// What a word of a question is known by.
const Known = struct {
    list: *const about.List,

    pub fn hasTerm(self: Known, term: words.Term) bool {
        return self.list.index.known(term) != 0;
    }

    pub fn says(self: Known, word: []const u8) bool {
        return self.list.vocabulary.known.contains(word);
    }
};

/// Where it is asked, and so how the answer is set and what else is at hand.
pub const Door = enum {
    /// Markdown, drawn like a reply of the agent's; a file it names opens.
    chat,
    /// Plain text.
    terminal,

    /// How everything is told, and where it is listed.
    fn overview(self: Door) about.Overview {
        return switch (self) {
            .chat => .{ .whole = "`" ++ features_page.shipped_path ++ "`", .strong = "**", .gap = "\n" },
            .terminal => .{ .whole = "zigame features" },
        };
    }

    /// Who else to ask, to follow "Try another word for it, or ".
    fn otherwise(self: Door) []const u8 {
        return switch (self) {
            .chat => "ask your agent",
            .terminal => "zigame features for everything",
        };
    }
};

/// The answer to `asked`, `allocator`'s: where it is, what it needs and whether
/// `here` has it, or that zigame has nothing of the kind.
pub fn answer(allocator: Allocator, door: Door, asked: []const u8, here: about.Here) error{OutOfMemory}![]u8 {
    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const list: about.List = try .build(arena);
    const found = try find(arena, &list, asked);
    var out: std.ArrayList(u8) = .empty;
    if (found.everything) {
        try about.writeOverview(arena, &out, door.overview());
        return allocator.dupe(u8, out.items);
    }
    try out.appendSlice(arena, found.read_as);
    if (found.rows.len == 0) {
        try out.print(arena, "Nothing here is about \"{s}\". Try another word for it, or {s}.\n", .{ found.text, door.otherwise() });
    } else if (found.rows[0].covered < answered_share) {
        try out.print(arena, "Nothing here is quite \"{s}\". The nearest:\n", .{found.text});
    }
    for (found.rows, 0..) |row, index| {
        if (index == 1) try out.appendSlice(arena, "\nAlso:\n");
        switch (row.entry.source) {
            .feature => |feature| if (index != 0)
                try writeAlso(arena, &out, door, feature.name, feature.how)
            else switch (door) {
                .chat => try writeFeature(arena, &out, feature, here),
                .terminal => try about.writeFeature(arena, &out, feature, here, .person, true),
            },
            .fact => |fact| if (index != 0)
                try writeAlso(arena, &out, door, fact.name, fact.answer)
            else switch (door) {
                .chat => try out.print(arena, "### {s}\n\n{s}\n", .{ fact.name, try marked(arena, fact.answer) }),
                .terminal => try about.writeFact(arena, &out, fact),
            },
            // The list has no others.
            else => {},
        }
    }
    return allocator.dupe(u8, out.items);
}

/// A row after the first, in a line.
fn writeAlso(arena: Allocator, out: *std.ArrayList(u8), door: Door, name: []const u8, text: []const u8) error{OutOfMemory}!void {
    switch (door) {
        .chat => try out.print(arena, "- **{s}**: {s}\n", .{ name, try marked(arena, text) }),
        .terminal => try out.print(arena, "- {s}: {s}\n", .{ name, text }),
    }
}

/// The first row in the chat: `about.writeFeature`, set as on the page.
fn writeFeature(arena: Allocator, out: *std.ArrayList(u8), feature: *const features.Feature, here: about.Here) error{OutOfMemory}!void {
    const new = if (std.mem.eql(u8, feature.since, facts.newest)) " *New in " ++ facts.newest ++ ".*" else "";
    try out.print(arena, "### {s}\n\n{s}{s}\n\n- **Where:** {s}\n", .{ feature.name, try marked(arena, feature.what), new, try marked(arena, feature.how) });
    for (feature.needs) |need| {
        if (try about.needText(arena, need, here, .person)) |text| try out.print(arena, "- **Needs:** {s}\n", .{try marked(arena, text)});
    }
    try out.print(arena, "- **Say:** \u{201C}{s}\u{201D}\n", .{try marked(arena, feature.ask)});
}

/// A row's text for the chat, with what is typed set as code.
fn marked(arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    features_page.writeText(&out.writer, text, .chat) catch return error.OutOfMemory;
    return out.written();
}

/// Everything zigame can do, area by area, and what people ask first.
pub fn writeAll(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    for (std.enums.values(features.Area)) |area| {
        try writer.print("{s}\n", .{area.title()});
        for (features.all) |*feature| {
            if (feature.area == area) try writer.print("  {s}: {s}\n", .{ feature.name, feature.what });
        }
        try writer.writeByte('\n');
    }
    try writer.writeAll("What people ask first\n");
    for (facts.all) |*fact| try writer.print("  {s}: {s}\n", .{ fact.name, fact.answer });
}

test {
    _ = @import("help_tests.zig");
}
