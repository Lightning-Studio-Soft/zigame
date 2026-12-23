//! The list of what zigame can do is whole and true, as far as the core tier can
//! see: every recipe, template, example game, component category and document is
//! in a row, every doc section a row names is there, and every row is written the
//! way the others are. The editor's own doors (sheets, settings, `/` commands,
//! keys) are held by `editor/feature_doors_tests.zig`.
const std = @import("std");
const features = @import("features.zig");
const agent_files = @import("agent_files.zig");
const agent_recipes = @import("agent_recipes.zig");
const templates = @import("templates.zig");
const doc_sections = @import("doc_sections.zig");
const asked = @import("../knowhow/asked.zig");
const components = @import("../components/mod.zig");

const testing = std.testing;

/// What a test found wrong, printed whole before it fails: every line at once,
/// not the first one of ten.
const Problems = struct {
    text: std.Io.Writer.Allocating,

    fn init() Problems {
        return .{ .text = .init(testing.allocator) };
    }

    fn deinit(self: *Problems) void {
        self.text.deinit();
    }

    fn add(self: *Problems, comptime format: []const u8, args: anytype) !void {
        try self.text.writer.print(format ++ "\n", args);
    }

    /// `name` belongs to a row, or is no feature and says why.
    fn claimed(self: *Problems, kind: features.Kind, name: []const u8) !void {
        const owned = features.ownerOf(kind, name) != null;
        const excused = features.isNoFeature(kind, name);
        if (!owned and !excused) try features.writeUnclaimed(&self.text.writer, kind, name);
        if (owned and excused) try self.add("{s} \"{s}\" is in a row and in `no_feature`: one of them", .{ kind.says(), name });
    }

    fn none(self: *Problems) !void {
        if (self.text.written().len == 0) return;
        std.debug.print("\n{s}", .{self.text.written()});
        return error.FeatureListNotWhole;
    }
};

test "features: every recipe, template, example game, component category and document is in a row" {
    var problems: Problems = .init();
    defer problems.deinit();
    for (&agent_recipes.all) |*recipe| try problems.claimed(.recipe, recipe.key);
    for (&templates.all) |*template| try problems.claimed(.template, template.name);
    for (&templates.examples) |*example| try problems.claimed(.template, example.name);
    for (agent_files.component_categories) |category| try problems.claimed(.component_category, category);
    var docs: usize = 0;
    for (@import("docs_bundle").files) |file| {
        if (!std.mem.startsWith(u8, file.path, "docs/")) continue;
        try problems.claimed(.doc, file.path["docs/".len..]);
        docs += 1;
    }
    try testing.expect(docs > 20);
    try problems.none();
}

test "features: what a row names is there: recipes, templates, categories and doc sections" {
    var problems: Problems = .init();
    defer problems.deinit();
    for (features.all) |*feature| {
        for (feature.recipes) |key| {
            if (agent_recipes.find(key) == null) try problems.add("{s}: no recipe \"{s}\"", .{ feature.key, key });
        }
        for (feature.templates) |name| {
            if (templates.find(name) == null) try problems.add("{s}: no template or example game \"{s}\"", .{ feature.key, name });
        }
        for (feature.components) |name| {
            const known = for (agent_files.component_categories) |category| {
                if (std.mem.eql(u8, category, name)) break true;
            } else false;
            if (!known) try problems.add("{s}: no component category \"{s}\"", .{ feature.key, name });
        }
        try checkSection(&problems, feature.key, feature.doc);
        for (feature.more_docs) |section| try checkSection(&problems, feature.key, section);
    }
    for (features.no_feature) |entry| {
        if (entry.reason.len < 10) try problems.add("no_feature {s}: say why", .{entry.name});
        if (entry.kind == .doc and doc_sections.find(entry.name) == null) try problems.add("no_feature names docs/{s}, which is gone", .{entry.name});
    }
    try problems.none();
}

test "features: what a row adds by hand is in the group it names" {
    const opening = "Add component, ";
    var problems: Problems = .init();
    defer problems.deinit();
    var looked_up: usize = 0;
    for (features.all) |*feature| {
        const start = std.mem.indexOf(u8, feature.how, opening) orelse continue;
        const rest = feature.how[start + opening.len ..];
        var names = std.mem.tokenizeAny(u8, rest[0 .. std.mem.indexOfAny(u8, rest, ".;)") orelse rest.len], ", ");
        var group: []const u8 = "";
        while (names.next()) |name| {
            for (agent_files.component_categories) |category| {
                if (std.mem.eql(u8, category, name)) group = category;
            }
            for (&components.builtin_metas) |*meta| {
                if (!std.mem.eql(u8, meta.name, name)) continue;
                looked_up += 1;
                if (!std.mem.eql(u8, meta.category, group)) try problems.add("{s} has {s} under \"{s}\"; it is under \"{s}\"", .{ feature.key, name, group, meta.category });
            }
        }
    }
    if (looked_up < 9) try problems.add("{d} components are named by hand: the words looked for are not the rows' any more", .{looked_up});
    try problems.none();
}

fn checkSection(problems: *Problems, key: []const u8, section: features.Section) !void {
    const bytes = doc_sections.find(section.file) orelse return problems.add("{s}: no document docs/{s}", .{ key, section.file });
    if (!doc_sections.hasHeading(bytes, section.heading)) {
        try problems.add("{s}: docs/{s} has no section \"{s}\" (renamed? write its heading as it is now)", .{ key, section.file, section.heading });
    }
}

test "features: every row is written like the others" {
    var problems: Problems = .init();
    defer problems.deinit();
    var last_area: features.Area = .make;
    for (features.all, 0..) |*feature, index| {
        const key = feature.key;
        for (features.all[0..index]) |*other| {
            if (std.mem.eql(u8, other.key, key)) try problems.add("two rows are called {s}", .{key});
            if (std.mem.eql(u8, other.name, feature.name)) try problems.add("{s} and {s} have the same name", .{ other.key, key });
        }
        // The areas come one after the other: a reader goes down the list.
        if (@backingInt(feature.area) < @backingInt(last_area)) try problems.add("{s} stands outside its area", .{key});
        last_area = feature.area;

        if (feature.name.len > 52) try problems.add("{s}: a name of {d} letters; 52 fit a line of the list", .{ key, feature.name.len });
        if (std.mem.endsWith(u8, feature.name, ".")) try problems.add("{s}: a name ends without a full stop", .{key});
        try sentence(&problems, key, "what", feature.what, 300);
        try sentence(&problems, key, "how", feature.how, 300);
        if (feature.ask.len < 15 or feature.ask.len > 120) try problems.add("{s}: `ask` is one sentence somebody would type, 15 to 120 letters", .{key});
        if (std.mem.indexOfAny(u8, feature.ask[feature.ask.len - 1 ..], ".?") == null) try problems.add("{s}: `ask` ends like a sentence", .{key});
        if (std.mem.indexOfScalar(u8, feature.what, '`') != null or std.mem.indexOfScalar(u8, feature.how, '`') != null) {
            // The log drawer's key is the one place a backtick is a key.
            if (!std.mem.eql(u8, key, "faults")) try problems.add("{s}: no Markdown in a sentence: the editor shows it as it is", .{key});
        }
        const version = std.SemanticVersion.parse(try std.fmt.bufPrint(&version_buffer, "{s}.0", .{feature.since})) catch null;
        if (version == null) try problems.add("{s}: `since` is a version like 1.1", .{key});
    }
    for (std.enums.values(features.Area)) |area| {
        var count: usize = 0;
        for (features.all) |*feature| count += @intFromBool(feature.area == area);
        if (count < 3) try problems.add("the area \"{s}\" has {d} rows; \"what can it do\" shows three of each", .{ area.title(), count });
    }
    try problems.none();
}

var version_buffer: [32]u8 = undefined;

fn sentence(problems: *Problems, key: []const u8, field: []const u8, text: []const u8, most: usize) !void {
    if (text.len > most) try problems.add("{s}: `{s}` has {d} letters, {d} is the most: a person reads it in one go", .{ key, field, text.len, most });
    if (text.len < 3 or text[text.len - 1] != '.') try problems.add("{s}: `{s}` is whole sentences, with a full stop", .{ key, field });
    if (std.mem.indexOf(u8, text, "  ") != null) try problems.add("{s}: two spaces in `{s}`", .{ key, field });
    for ([_][]const u8{ ".zig ", ".zig.", ".zig,", "src/", " ops ", "—" }) |word| {
        if (std.mem.indexOf(u8, text, word) != null) try problems.add("{s}: `{s}` says \"{s}\", which is no word for a person", .{ key, field, word });
    }
}

test "features: a row that sends somebody to ask needs an agent, and one that goes back needs git" {
    // "Ask for one" is no door for whoever has no agent, and there is no Undo without git.
    var problems: Problems = .init();
    defer problems.deinit();
    var asking: usize = 0;
    for (features.all) |*feature| {
        const asks = for ([_][]const u8{ "sk for ", "sk the agent ", "Say that ", "Write it in the chat" }) |words| {
            if (std.mem.indexOf(u8, feature.how, words) != null) break true;
        } else false;
        if (!asks) continue;
        asking += 1;
        if (std.mem.indexOfAny(features.Need, feature.needs, &.{ .agent, .claude_code }) == null) try problems.add("{s} sends somebody to an agent and does not say that it needs one", .{feature.key});
    }
    if (asking < 15) try problems.add("{d} rows send somebody to an agent: the words looked for are not theirs any more", .{asking});
    for ([_][]const u8{ "undo", "history", "versions", "lanes", "packages" }) |key| {
        const feature = features.find(key) orelse return error.RowMissing;
        if (std.mem.indexOfScalar(features.Need, feature.needs, .git) == null) try problems.add("{s} does not say that it needs git", .{key});
    }
    try problems.none();
}

test "features: somebody asked for every row, and every question names a row" {
    // Whether the question FINDS its row is `knowhow/asked_tests.zig`'s.
    var problems: Problems = .init();
    defer problems.deinit();
    for (features.all) |*feature| {
        const found = for (&asked.all) |*question| {
            const named = for (question.rows) |row| {
                if (std.mem.eql(u8, row, feature.key)) break true;
            } else false;
            if (named) break true;
        } else false;
        if (!found) try problems.add("{s}: no question in src/knowhow/asked.zig finds it: write two or three a person would type", .{feature.key});
    }
    try problems.none();
}

test "features: the rows of an answer are known by the names its lines begin with" {
    var buffer: [2]*const features.Feature = undefined;
    for (features.all) |*feature| {
        inline for (.{ "1. {s}: What it is.\n   Where: here\n", "### {s}\n\nWhat it is.\n", "- **{s}**: how\n", "{s} (new in 1.1): What it is.\n" }) |format| {
            const answer = try std.fmt.allocPrint(testing.allocator, format, .{feature.name});
            defer testing.allocator.free(answer);
            const rows = features.rowsIn(answer, &buffer);
            try testing.expectEqual(1, rows.len);
            try testing.expectEqualStrings(feature.key, rows[0].key);
        }
    }
    const said = try std.fmt.allocPrint(testing.allocator, "It is near {s}: look there.\n{s} is not a row either.\n", .{ features.all[0].name, features.all[1].name });
    defer testing.allocator.free(said);
    try testing.expectEqual(0, features.rowsIn(said, &buffer).len);
}

test "features: a document says the same on every computer: Ctrl, never Cmd" {
    try testing.expectEqual(features.all.len, features.documented.len);
    var with_keys: usize = 0;
    for (features.all, features.documented) |*here, *documented| {
        try testing.expectEqualStrings(here.key, documented.key);
        try testing.expect(std.mem.indexOf(u8, documented.how, "Cmd") == null);
        with_keys += @intFromBool(std.mem.indexOf(u8, documented.how, "Ctrl+") != null);
    }
    try testing.expect(with_keys >= 5);
    try testing.expectEqualStrings("Shift+F11", features.Keys.others.photo_save);
}

test "features: a new thing nobody described fails by its name, and the words say what to do" {
    try testing.expect(features.ownerOf(.command, "teleport_everyone") == null);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try features.writeUnclaimed(&out.writer, .command, "teleport_everyone");
    for ([_][]const u8{ "the / command \"teleport_everyone\"", "src/project/features.zig", "`commands`", "A new row, in a minute", "`no_feature`" }) |words| {
        try testing.expect(std.mem.indexOf(u8, out.written(), words) != null);
    }
    // A pattern covers what starts like it, and nothing else.
    try testing.expectEqualStrings("tripo", features.ownerOf(.command, "tripo_generate").?.key);
    try testing.expect(features.ownerOf(.command, "tripod") == null);
    try testing.expectEqualStrings("tripo", features.find("tripo").?.key);
    try testing.expect(features.find("nothing") == null);
}
