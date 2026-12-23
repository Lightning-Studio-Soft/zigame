//! The list of what zigame can do (`project/features.zig`) and the editor agree:
//! every sheet, settings page and `/` command belongs to a row, every door a row
//! opens is there, and a row's words name only commands, pages and keys that
//! exist. A command, a sheet or a page added without a word about it fails here,
//! by its name.
//!
//! The recipes, templates, components and documents are held by
//! `project/features_tests.zig`, which needs no editor.
const std = @import("std");
const features = @import("../project/features.zig");
const cli_args = @import("../cli/args.zig");
const mentions = @import("mentions.zig");
const perf_overlay = @import("perf_overlay.zig");
const preview_sheets = @import("preview_sheets.zig");
const settings_catalog = @import("settings_catalog.zig");
const shortcuts = @import("shortcuts.zig");
const slash_commands = @import("slash_commands.zig");

const testing = std.testing;
const Page = settings_catalog.Page;
const Setting = settings_catalog.Setting;
const Sheet = preview_sheets.Sheet;

/// Every line of what is wrong, printed at once.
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

    fn claimed(self: *Problems, kind: features.Kind, name: []const u8) !void {
        if (features.ownerOf(kind, name) != null or features.isNoFeature(kind, name)) return;
        try features.writeUnclaimed(&self.text.writer, kind, name);
    }

    fn none(self: *Problems) !void {
        if (self.text.written().len == 0) return;
        std.debug.print("\n{s}", .{self.text.written()});
        return error.FeatureListNotWhole;
    }
};

fn isCommand(name: []const u8) bool {
    for (mentions.commands) |command| {
        if (std.mem.eql(u8, command.name, name)) return true;
    }
    return slash_commands.find(name) != null;
}

test "feature_doors: every sheet, settings page and / command is in a row" {
    var problems: Problems = .init();
    defer problems.deinit();
    for (std.enums.values(Sheet)) |sheet| try problems.claimed(.sheet, @tagName(sheet));
    for (std.enums.values(Page)) |page| try problems.claimed(.settings_page, @tagName(page));
    for (mentions.commands) |command| try problems.claimed(.command, command.name);
    for (&slash_commands.commands) |*command| try problems.claimed(.command, command.name);
    try problems.none();
}

test "feature_doors: every name a row gives covers something that is there" {
    var problems: Problems = .init();
    defer problems.deinit();
    for (features.all) |*feature| {
        for (feature.sheets) |name| {
            if (std.meta.stringToEnum(Sheet, name) == null) try problems.add("{s}: no sheet \"{s}\"", .{ feature.key, name });
        }
        for (feature.settings) |name| {
            if (std.meta.stringToEnum(Page, name) == null) try problems.add("{s}: no settings page \"{s}\"", .{ feature.key, name });
        }
        for (feature.commands) |pattern| {
            const used = for (mentions.commands) |command| {
                if (features.covers(pattern, command.name)) break true;
            } else for (&slash_commands.commands) |*command| {
                if (features.covers(pattern, command.name)) break true;
            } else false;
            if (!used) try problems.add("{s}: no / command \"{s}\"", .{ feature.key, pattern });
        }
    }
    for (features.no_feature) |entry| switch (entry.kind) {
        .command => if (!isCommand(entry.name)) try problems.add("no_feature: no / command \"{s}\"", .{entry.name}),
        .sheet => if (std.meta.stringToEnum(Sheet, entry.name) == null) try problems.add("no_feature: no sheet \"{s}\"", .{entry.name}),
        .settings_page => if (std.meta.stringToEnum(Page, entry.name) == null) try problems.add("no_feature: no settings page \"{s}\"", .{entry.name}),
        .recipe, .template, .component_category, .doc => {},
    };
    try problems.none();
}

test "feature_doors: every door opens onto something" {
    var problems: Problems = .init();
    defer problems.deinit();
    for (features.all) |*feature| switch (feature.opens) {
        .none => {},
        .sheet => |name| if (std.meta.stringToEnum(Sheet, name) == null) {
            try problems.add("{s} opens the sheet \"{s}\", which there is not", .{ feature.key, name });
        },
        .command => |name| if (!isCommand(name)) {
            try problems.add("{s} opens /{s}, which there is not", .{ feature.key, name });
        },
        .settings => |place| {
            const page = std.meta.stringToEnum(Page, place.page) orelse {
                try problems.add("{s} opens the settings page \"{s}\", which there is not", .{ feature.key, place.page });
                continue;
            };
            if (place.row.len == 0) continue;
            const row = std.meta.stringToEnum(Setting, place.row) orelse {
                try problems.add("{s} opens the setting \"{s}\", which there is not", .{ feature.key, place.row });
                continue;
            };
            if (row.info().page != page) try problems.add("{s}: the setting \"{s}\" is on the page {t}, not {t}", .{ feature.key, place.row, row.info().page, page });
        },
    };
    try problems.none();
}

test "feature_doors: every page of the performance panel is told in its row" {
    var problems: Problems = .init();
    defer problems.deinit();
    const row = features.find("performance") orelse return error.RowMissing;
    for (std.enums.values(perf_overlay.Page)) |page| {
        if (std.mem.indexOf(u8, row.how, page.label()) == null) try problems.add("the performance panel has a page \"{s}\", and its row does not say so", .{page.label()});
    }
    try problems.none();
}

/// `word` as it stands in a sentence, without the punctuation after it: `F1.`
/// is `F1`, and `Ctrl+,` stays whole.
fn bare(word: []const u8) []const u8 {
    var end = word.len;
    while (end > 1 and std.mem.indexOfScalar(u8, ".,:;()", word[end - 1]) != null and word[end - 2] != '+') end -= 1;
    return std.mem.trimStart(u8, word[0..end], "(");
}

fn isChord(word: []const u8) bool {
    for ([_][]const u8{ "Ctrl+", "Cmd+", "Shift+" }) |start| {
        if (std.mem.startsWith(u8, word, start)) return true;
    }
    return word.len >= 2 and word[0] == 'F' and std.ascii.isDigit(word[1]);
}

/// Whether the editor's table of keys has it.
fn isBound(word: []const u8) bool {
    var buffer: [64]u8 = undefined;
    for (&shortcuts.table) |*entry| {
        var chords: [shortcuts.digit_keys.len]shortcuts.Chord = undefined;
        for (shortcuts.chordsOf(entry.binding, &chords)) |chord| {
            var writer: std.Io.Writer = .fixed(&buffer);
            shortcuts.writeChord(&writer, chord) catch continue;
            if (std.mem.eql(u8, writer.buffered(), word)) return true;
        }
    }
    return false;
}

test "feature_doors: a row's words name only commands, pages and keys that are there" {
    var problems: Problems = .init();
    defer problems.deinit();
    var commands: usize = 0;
    var pages: usize = 0;
    var keys: usize = 0;
    for (features.all) |*feature| {
        for ([_][]const u8{ feature.what, feature.how }) |text| {
            var words = std.mem.tokenizeScalar(u8, text, ' ');
            while (words.next()) |raw| {
                const word = bare(raw);
                if (word.len > 1 and word[0] == '/') {
                    commands += 1;
                    if (!isCommand(word[1..])) try problems.add("{s} says {s}, which is no command", .{ feature.key, word });
                } else if (isChord(word)) {
                    keys += 1;
                    if (!isBound(word)) try problems.add("{s} says {s}, which is no key of the editor's", .{ feature.key, word });
                }
            }
            const settings_arrow = "Settings → ";
            var at: usize = 0;
            while (std.mem.indexOfPos(u8, text, at, settings_arrow)) |found| {
                at = found + settings_arrow.len;
                pages += 1;
                const known = for (std.enums.values(Page)) |page| {
                    if (std.mem.startsWith(u8, text[at..], page.title())) break true;
                } else false;
                if (!known) try problems.add("{s} says \"{s}…\", which is no page of Settings", .{ feature.key, text[found..@min(text.len, at + 16)] });
            }
            // `zigame net host <project>`: a command line, by its usage in `--help`.
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, text, from, "zigame ")) |found| {
                from = found + "zigame ".len;
                const end = std.mem.indexOfPos(u8, text, from, " <") orelse continue;
                if (std.mem.indexOfAny(u8, text[from..end], ".,;:") != null) continue;
                const line = text[found..end];
                const known = for (cli_args.usage_lines) |usage| {
                    if (std.mem.startsWith(u8, usage.syntax, line) and usage.syntax.len > line.len and usage.syntax[line.len] == ' ') break true;
                } else false;
                if (!known) try problems.add("{s} says \"{s}\", which is no command line of zigame's", .{ feature.key, line });
            }
        }
    }
    // The walk itself: these are in the list today, so a parser that finds none is broken.
    try testing.expect(commands > 25 and pages > 10 and keys > 8);
    // Keys without a modifier are words a sentence could hold, so they are named here.
    var buffer: [32]u8 = undefined;
    try testing.expectEqualStrings("I", shortcuts.chordText(&buffer, .toggle_drawer));
    try testing.expectEqualStrings(features.Keys.here.photo, shortcuts.photo_mode_key);
    try testing.expectEqualStrings(features.Keys.here.photo_save, shortcuts.photo_capture_key);
    try testing.expectEqualStrings(features.Keys.here.mod, shortcuts.primary_name);
    try problems.none();
}
