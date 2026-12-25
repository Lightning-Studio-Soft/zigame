//! **What the engine knows about itself**, as entries: read from the sources of
//! truth when the index is built, never from a list kept by hand, so a new
//! component, tool, command, Lua function, recipe, template or docs paragraph
//! is found the day it lands.
//!
//! - components: the registry's `ComponentMeta` (`components.builtin_metas`);
//! - MCP tools: `api.tools`, with their command line from `cli/args.zig`;
//! - commands with no tool: `args.usage_lines`;
//! - the scripts' API and the events: the table rows of docs/SCRIPTING.md, the
//!   play tests' of docs/TESTING.md (`knowhow_lua_tests.zig` walks the real
//!   `zigame` table and fails on a function with no row);
//! - recipes: `agent_recipes.all`; templates: `templates.all`;
//! - what zigame can do and what people ask about it: `features.all`,
//!   `facts.all`, a list of their own (`about`);
//! - everything else a doc says: each paragraph, list item and table row of the
//!   docs a project holds (`engine_docs.shipped`), under its heading, with the
//!   lines it has in the project's copy.
const std = @import("std");
const components = @import("../components/mod.zig");
const api = @import("../ops/api.zig");
const cli_args = @import("../cli/args.zig");
const recipes = @import("../project/agent_recipes.zig");
const templates = @import("../project/templates.zig");
const agent_files = @import("../project/agent_files.zig");
const engine_docs = @import("../project/engine_docs.zig");
const features_page = @import("../project/features_page.zig");
const facts = @import("../project/facts.zig");
const features = @import("../project/features.zig");
const moves_format = @import("../fighting/moves_format.zig");
const component_meta = @import("../ecs/component_meta.zig");
const entry_mod = @import("entry.zig");

const Allocator = std.mem.Allocator;
const Entry = entry_mod.Entry;
const Block = entry_mod.Block;

pub const Lists = struct {
    entries: std.ArrayList(Entry) = .empty,
    blocks: std.ArrayList(Block) = .empty,
};

/// The bridge the agent's host calls, never the agent, and the question itself.
const unlisted_tools = [_][]const u8{ "approve", "how_to" };

/// Every entry the engine itself has. `arena` keeps them.
pub fn engine(arena: Allocator) error{OutOfMemory}!Lists {
    var lists: Lists = .{};
    for (&components.builtin_metas) |*meta| {
        try lists.entries.append(arena, try componentEntry(arena, meta, agent_files.componentsPathFor(meta.category) orelse ""));
    }
    for (&api.tools) |*tool| {
        if (for (unlisted_tools) |name| {
            if (std.mem.eql(u8, name, tool.name)) break true;
        } else false) continue;
        const cli = recipes.cliSyntaxFor(tool.name);
        try lists.entries.append(arena, .{
            .kind = .tool,
            .names = try one(arena, tool.name),
            .signature = cli orelse "",
            .text = tool.description,
            .source = .{ .tool = tool },
        });
    }
    inline for (cli_args.usage_lines) |line| {
        if (line.tool == null) try lists.entries.append(arena, .{
            .kind = .command,
            .names = try one(arena, commandName(line.syntax)),
            .signature = line.syntax,
            .text = line.description(),
            .path = engine_docs.dir_path ++ "/COMMANDS.md",
        });
    }
    for (&recipes.all, recipes.paths) |*recipe, path| {
        try lists.entries.append(arena, .{
            .kind = .recipe,
            .names = try one(arena, recipe.title),
            .text = recipe.intro,
            .also = try std.fmt.allocPrint(arena, "{s} {s} {s}", .{ recipe.key, recipe.when, recipe.outro }),
            .path = path,
            .source = .{ .recipe = recipe },
        });
    }
    for (&templates.all) |*template| {
        try lists.entries.append(arena, .{
            .kind = .game,
            .names = try one(arena, template.name),
            .text = template.description,
            .also = template.controls,
            .path = engine_docs.dir_path ++ "/TEMPLATES.md",
            .source = .{ .game = template },
        });
    }
    for (engine_docs.all) |doc| {
        // Its rows are entries of their own (`about`).
        if (std.mem.eql(u8, doc.path, features_page.shipped_path)) continue;
        const folder: engine_docs.Folder = if (isBeside(doc.name)) .parent else .docs;
        var out: std.Io.Writer.Allocating = .init(arena);
        engine_docs.writeShipped(&out.writer, doc.bytes, folder) catch return error.OutOfMemory;
        const path = if (folder == .parent) try std.fmt.allocPrint(arena, ".zigame/{s}", .{doc.name}) else doc.path;
        try readDoc(arena, &lists, path, out.written());
    }
    var moves: std.Io.Writer.Allocating = .init(arena);
    moves_format.write(&moves.writer) catch return error.OutOfMemory;
    try readDoc(arena, &lists, moves_format.dir_path ++ "/moves.md", moves.written());
    return lists;
}

/// What zigame can do (`project/features.zig`) and what else people ask about it
/// (`project/facts.zig`): entries of a list of their own, so a question about
/// zigame is weighed among these and one about a name of the API among the
/// engine's.
pub fn about(arena: Allocator) error{OutOfMemory}![]const Entry {
    var entries: std.ArrayList(Entry) = .empty;
    for (features.all) |*feature| {
        var rest: std.ArrayList(u8) = .empty;
        try rest.print(arena, "{s} {s} {s}", .{ feature.how, feature.ask, feature.area.title() });
        for (feature.needs) |need| {
            // Every third row needs an agent: its name would tell none from another.
            if (need != .agent) try rest.print(arena, " {s}", .{need.title()});
        }
        try entries.append(arena, .{
            .kind = .feature,
            .names = try one(arena, feature.name),
            .text = feature.what,
            .fields = feature.also,
            .also = rest.items,
            .path = try docPath(arena, feature.doc.file),
            .section = feature.doc.heading,
            .source = .{ .feature = feature },
        });
    }
    for (facts.all) |*fact| try entries.append(arena, .{
        .kind = .fact,
        .names = try one(arena, fact.name),
        .text = fact.found_by orelse try withoutAddresses(arena, fact.answer),
        .fields = fact.also,
        .path = if (fact.doc) |doc| try docPath(arena, doc.file) else "",
        .section = if (fact.doc) |doc| doc.heading else "",
        .source = .{ .fact = fact },
    });
    return entries.items;
}

/// `text` without the web addresses in it, whose words are nobody's question:
/// `github.com/Lightning-Studio-Soft` is not about lightning.
fn withoutAddresses(arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitScalar(u8, text, ' ');
    while (parts.next()) |part| {
        if (!std.mem.startsWith(u8, part, "https://")) try out.print(arena, "{s} ", .{part});
    }
    return out.items;
}

/// Where a project holds the doc `name`.
fn docPath(arena: Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    const folder = if (isBeside(name)) ".zigame" else engine_docs.dir_path;
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ folder, name });
}

/// The two references that sit beside the folder too, where the guide names them.
fn isBeside(name: []const u8) bool {
    return std.mem.eql(u8, name, "SCRIPTING.md") or std.mem.eql(u8, name, "TESTING.md");
}

fn one(arena: Allocator, name: []const u8) error{OutOfMemory}![]const []const u8 {
    return arena.dupe([]const u8, &.{name});
}

/// `zigame trust` of `zigame trust ls | add <dir>`: the words before the first
/// argument.
fn commandName(syntax: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, syntax, "<[-|") orelse syntax.len;
    return std.mem.trimEnd(u8, syntax[0..end], " ");
}

/// A component's entry; the words of its fields' tooltips are `also`.
pub fn componentEntry(arena: Allocator, meta: *const component_meta.ComponentMeta, path: []const u8) error{OutOfMemory}!Entry {
    var names: std.ArrayList(u8) = .empty;
    var also: std.ArrayList(u8) = .empty;
    try also.print(arena, "{s} ", .{meta.category});
    for (meta.fields) |field| try writeField(arena, &names, &also, &field);
    for (meta.rows) |table| {
        // Reaction rows are many components' alike, so their words say nothing
        // about which one to use.
        if (std.mem.eql(u8, table.name, "reactions")) continue;
        try names.print(arena, "{s} {s} ", .{ table.name, table.row_name });
        try also.print(arena, "{s} ", .{table.tooltip});
        for (table.fields) |field| try writeField(arena, &names, &also, &field);
    }
    return .{
        .kind = .component,
        .names = try one(arena, meta.name),
        .text = meta.description,
        .fields = names.items,
        .also = also.items,
        .path = path,
        .source = .{ .component = meta },
    };
}

fn writeField(arena: Allocator, names: *std.ArrayList(u8), also: *std.ArrayList(u8), field: *const component_meta.FieldDescriptor) error{OutOfMemory}!void {
    // What the engine sets and sends along with another field is nothing
    // anybody asks for: an effect's `starts` answered "from the start".
    if (field.sent_with.len > 0) return;
    try names.print(arena, "{s} ", .{field.name});
    try also.print(arena, "{s} ", .{field.tooltip});
    for (field.enum_names) |variant| try also.print(arena, "{s} ", .{variant});
}

// ─── Docs ───────────────────────────────────────────────────────────────────

/// The entries of one doc as a project holds it, `bytes` kept by the caller.
pub fn readDoc(arena: Allocator, lists: *Lists, path: []const u8, bytes: []const u8) error{OutOfMemory}!void {
    var headings: [4][]const u8 = @splat("");
    var reader: Reader = .{ .arena = arena, .lists = lists, .path = path };
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var number: u32 = 0;
    var fence: ?struct { language: []const u8, line: u32, start: usize } = null;
    while (lines.next()) |raw| {
        number += 1;
        const start = @intFromPtr(raw.ptr) - @intFromPtr(bytes.ptr);
        const line = std.mem.trimEnd(u8, raw, "\r");
        const bare = std.mem.trimStart(u8, line, " ");
        if (fence) |open| {
            if (std.mem.startsWith(u8, bare, "```")) {
                try lists.blocks.append(arena, .{ .language = open.language, .text = bytes[open.start..start], .path = path, .line = open.line });
                fence = null;
            }
            continue;
        }
        if (std.mem.startsWith(u8, bare, "```")) {
            fence = .{ .language = std.mem.trim(u8, bare[3..], " "), .line = number + 1, .start = @min(start + raw.len + 1, bytes.len) };
            continue;
        }
        if (std.mem.startsWith(u8, line, "#")) {
            const level = std.mem.indexOfNone(u8, line, "#") orelse continue;
            if (level <= headings.len and line.len > level and line[level] == ' ') {
                try reader.flush();
                headings[level - 1] = std.mem.trim(u8, line[level..], " ");
                for (headings[level..]) |*deeper| deeper.* = "";
                reader.section = try sectionName(arena, &headings);
                reader.table = .none;
                continue;
            }
        }
        if (bare.len == 0) {
            try reader.flush();
            reader.table = .none;
            continue;
        }
        if (bare[0] == '|') {
            try reader.flush();
            try reader.row(bare, number);
            continue;
        }
        reader.table = .none;
        if (startsItem(bare)) try reader.flush();
        try reader.add(bare, number);
    }
    try reader.flush();
}

/// `Physics → A platformer player`: the headings under the doc's title, the
/// title itself for what comes before the first.
fn sectionName(arena: Allocator, headings: *const [4][]const u8) error{OutOfMemory}![]const u8 {
    if (headings[1].len == 0) return headings[0];
    var out: std.ArrayList(u8) = .empty;
    for (headings[1..]) |heading| {
        if (heading.len == 0) continue;
        if (out.items.len != 0) try out.appendSlice(arena, " → ");
        try out.appendSlice(arena, heading);
    }
    return out.items;
}

fn startsItem(bare: []const u8) bool {
    if (std.mem.startsWith(u8, bare, "- ") or std.mem.startsWith(u8, bare, "* ")) return true;
    const digits = std.mem.indexOfNone(u8, bare, "0123456789") orelse return false;
    return digits > 0 and digits < 3 and std.mem.startsWith(u8, bare[digits..], ". ");
}

const Reader = struct {
    arena: Allocator,
    lists: *Lists,
    path: []const u8,
    section: []const u8 = "",
    words: std.ArrayList(u8) = .empty,
    first: u32 = 0,
    last: u32 = 0,
    /// Where in a table the next row is.
    table: enum { none, header, body } = .none,
    /// Whether its rows are events: its second column is "emitted by".
    events: bool = false,

    fn add(self: *Reader, bare: []const u8, number: u32) error{OutOfMemory}!void {
        if (self.words.items.len == 0) self.first = number else try self.words.append(self.arena, ' ');
        try self.words.appendSlice(self.arena, bare);
        self.last = number;
    }

    /// The paragraph or item gathered so far, as an entry.
    fn flush(self: *Reader) error{OutOfMemory}!void {
        const words = self.words.items;
        self.words = .empty;
        if (words.len == 0) return;
        const text = if (startsItem(words)) std.mem.trimStart(u8, words[std.mem.indexOfScalar(u8, words, ' ').?..], " ") else words;
        try self.lists.entries.append(self.arena, .{
            .kind = .doc,
            .text = text,
            .path = self.path,
            .line = self.first,
            .last_line = self.last,
            .section = self.section,
        });
    }

    fn row(self: *Reader, line: []const u8, number: u32) error{OutOfMemory}!void {
        const inner = std.mem.trim(u8, line, "| ");
        switch (self.table) {
            .none => {
                self.table = .header;
                // `| name | emitted by | other |`
                self.events = std.mem.indexOf(u8, line, "mitted by") != null;
                return;
            },
            .header => {
                self.table = .body;
                if (inner.len != 0 and std.mem.indexOfNone(u8, inner, "-:| ") == null) return;
            },
            .body => {},
        }
        const first = cellEnd(line, 1);
        const head = std.mem.trim(u8, line[1..first], " ");
        const rest = try self.cells(line, first);
        const names = try self.namesOf(head);
        // A component's own entry says what its row does, from the same words.
        if (names.len == 1 and for (&components.builtin_metas) |*meta| {
            if (std.mem.eql(u8, meta.name, names[0])) break true;
        } else false) return;
        const kind: entry_mod.Kind = kind: {
            if (names.len == 0) break :kind .doc;
            if (self.isLuaName(names[0])) break :kind .lua;
            if (std.mem.startsWith(u8, names[0], "t.")) break :kind .play_test;
            if (self.events) break :kind .event;
            break :kind .doc;
        };
        try self.lists.entries.append(self.arena, .{
            .kind = kind,
            .names = if (kind == .doc) &.{} else names,
            .signature = if (kind == .doc) "" else try plain(self.arena, head),
            .text = switch (kind) {
                .doc => try std.fmt.allocPrint(self.arena, "{s}: {s}", .{ head, rest }),
                .event => try std.fmt.allocPrint(self.arena, "emitted by {s}", .{rest}),
                else => rest,
            },
            .path = self.path,
            .line = number,
            .last_line = number,
            .section = self.section,
        });
    }

    /// The cells after the one that ends at `first`, the empty ones left out.
    fn cells(self: *Reader, line: []const u8, first: usize) error{OutOfMemory}![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var at = first + 1;
        while (at < line.len) {
            const end = cellEnd(line, at);
            const cell = std.mem.trim(u8, line[at..end], " ");
            at = end + 1;
            if (cell.len == 0 or std.mem.eql(u8, cell, "—")) continue;
            if (out.items.len != 0) try out.appendSlice(self.arena, "; ");
            try out.appendSlice(self.arena, cell);
        }
        return unescaped(self.arena, out.items);
    }

    /// The names in a row's first cell, each in code marks: the word before
    /// its `(`, `{` or space. A name written `.balance(root, b)` after another
    /// is that one's sibling.
    fn namesOf(self: *Reader, cell: []const u8) error{OutOfMemory}![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        var parts = std.mem.splitScalar(u8, cell, '`');
        var inside = false;
        while (parts.next()) |part| : (inside = !inside) {
            if (!inside or part.len == 0) continue;
            const end = std.mem.indexOfAny(u8, part, "({ [") orelse part.len;
            var name = part[0..end];
            if (name.len == 0) continue;
            if (name[0] == '.' and names.items.len != 0) {
                const sibling = names.items[0];
                const dot = std.mem.lastIndexOfScalar(u8, sibling, '.') orelse continue;
                name = try std.fmt.allocPrint(self.arena, "{s}{s}", .{ sibling[0..dot], name });
            }
            try names.append(self.arena, name);
        }
        return names.items;
    }

    /// Whether a row is of Lua. A script's own functions (`on_start`) are in
    /// the scripting reference; elsewhere a field may be called that too, as
    /// `on_hit` of an effect is.
    fn isLuaName(self: *const Reader, name: []const u8) bool {
        if (std.mem.startsWith(u8, name, "on_")) return std.mem.endsWith(u8, self.path, "/SCRIPTING.md");
        return std.mem.startsWith(u8, name, "zigame.") or std.mem.startsWith(u8, name, "self.") or
            std.mem.startsWith(u8, name, "self:") or std.mem.startsWith(u8, name, "math.");
    }
};

/// Where the cell that starts at `from` ends: the next `|` that is not
/// escaped and not inside code marks.
fn cellEnd(line: []const u8, from: usize) usize {
    var code = false;
    var at = from;
    while (at < line.len) : (at += 1) switch (line[at]) {
        '`' => code = !code,
        '|' => if (!code and line[at - 1] != '\\') return at,
        else => {},
    };
    // An odd code mark: take the first bar there is.
    return std.mem.indexOfScalarPos(u8, line, from, '|') orelse line.len;
}

/// `text` without its code marks and escaped bars.
fn plain(arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    const bars = try unescaped(arena, text);
    return std.mem.replaceOwned(u8, arena, bars, "`", "");
}

fn unescaped(arena: Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.replaceOwned(u8, arena, text, "\\|", "|");
}

test "a doc's rows, items and paragraphs are entries with their heading and lines" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lists: Lists = .{};
    try readDoc(arena, &lists, ".zigame/SCRIPTING.md",
        \\# Scripting
        \\
        \\Plain Lua.
        \\
        \\## Physics
        \\
        \\| | |
        \\| --- | --- |
        \\| `zigame.physics.jump(entity, speed)` | leave the ground |
        \\| `zigame.ragdoll.strength(root, s)` / `.balance(root, b)` | its dials |
        \\| `zigame.ragdoll.limp(root, true\|false)` | go limp |
        \\
        \\- one thing,
        \\  on two lines
        \\- another
        \\
        \\```lua
        \\zigame.physics.jump(self, 5)
        \\```
        \\
    );
    const expectEqualStrings = std.testing.expectEqualStrings;
    try std.testing.expectEqual(@as(usize, 6), lists.entries.items.len);
    const jump = lists.entries.items[1];
    try std.testing.expectEqual(entry_mod.Kind.lua, jump.kind);
    try expectEqualStrings("zigame.physics.jump", jump.name());
    try expectEqualStrings("zigame.physics.jump(entity, speed)", jump.signature);
    try expectEqualStrings("leave the ground", jump.text);
    try expectEqualStrings("Physics", jump.section);
    try std.testing.expectEqual(@as(u32, 9), jump.line);
    try expectEqualStrings("zigame.ragdoll.balance", lists.entries.items[2].names[1]);
    try expectEqualStrings("zigame.ragdoll.limp(root, true|false)", lists.entries.items[3].signature);
    try expectEqualStrings("go limp", lists.entries.items[3].text);
    try expectEqualStrings("one thing, on two lines", lists.entries.items[4].text);
    try std.testing.expectEqual(@as(u32, 14), lists.entries.items[4].last_line);
    try std.testing.expectEqual(@as(usize, 1), lists.blocks.items.len);
    try expectEqualStrings("zigame.physics.jump(self, 5)\n", lists.blocks.items[0].text);
    try std.testing.expectEqual(@as(u32, 18), lists.blocks.items[0].line);
}

test "a field whose name begins with on_ is no Lua function outside the scripting reference" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const table =
        \\| Field | What it does |
        \\| --- | --- |
        \\| `on_hit` | bounce, stick or die |
        \\
    ;
    var lists: Lists = .{};
    try readDoc(arena, &lists, ".zigame/docs/EFFECTS.md", table);
    try readDoc(arena, &lists, ".zigame/SCRIPTING.md", table);
    try std.testing.expectEqual(@as(usize, 2), lists.entries.items.len);
    try std.testing.expectEqual(entry_mod.Kind.doc, lists.entries.items[0].kind);
    try std.testing.expectEqual(entry_mod.Kind.lua, lists.entries.items[1].kind);
}
