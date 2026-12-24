//! **What `zigame check` says about a game's languages** (docs/UI.md -> "In more than one
//! language"): a file that is never read, what a translation leaves out or gets wrong, and,
//! once there is one, the words of a screen that no translation reaches.
const std = @import("std");
const builtin = @import("builtin");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const languages = @import("../ui/languages.zig");
const rich = @import("../ui/rich.zig");
const strings_mod = @import("../ui/strings.zig");
const words = @import("../ui/words.zig");
const rules = @import("ui_validate_rules.zig");
const ui_validate = @import("ui_validate.zig");

const Allocator = std.mem.Allocator;
const Diagnostic = ui_validate.Diagnostic;
const Error = error{OutOfMemory};
const Judge = rules.Judge;
const Languages = languages.Languages;
const Project = ui_validate.Project;
const Table = strings_mod.Table;

const max_file_bytes: usize = 1 << 20;
/// A longer line is nothing a player reads, and is not compared: to look for each of its
/// brackets' ends would take minutes.
const max_line_bytes: usize = 8 << 10;
/// As many values and marks of one line as are looked for in the other: far more than a
/// line that is read has.
const max_compared: usize = 100;
/// How often two were looked at, for the test that counts it.
pub var compared: usize = 0;
/// As many lines of one file as are said to show something else; the rest are counted.
const max_told: usize = 8;

/// Every `strings.<tag>.json` of the project against its own lines; the answer is the
/// languages there are.
pub fn checkFiles(allocator: Allocator, list: *std.ArrayList(Diagnostic), project: *const Project, own: *const Table) Error!Languages {
    try checkOwn(allocator, list, project);
    var known = Languages.of(own.find(languages.tag_key), own.find(languages.name_key));
    if (own.find(languages.tag_key)) |text| if (languages.Tag.of(text) == null) {
        try ui_validate.add(allocator, list, .warn, strings_mod.file_name, "\"{s}\" is \"{s}\", which is no language's tag: they are like de, pt-BR or zh-Hans", .{ languages.tag_key, text });
    };
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (try filesOf(arena, project.root)) |file| {
        const tag = languages.tagOfFile(file) orelse {
            try ui_validate.add(allocator, list, .warn, file, "this file is never read: between strings. and .json goes a language's tag, like strings.de.json or strings.pt-BR.json", .{});
            continue;
        };
        if (known.own.tag.is(tag.get())) {
            try ui_validate.add(allocator, list, .warn, file, "this file is never read: {s} is the game's own language, and its lines are in {s} (when those are in another, say so there: \"{s}\": \"de\")", .{ tag.get(), strings_mod.file_name, languages.tag_key });
            continue;
        }
        if (!known.add(.{ .tag = tag })) {
            try ui_validate.add(allocator, list, .warn, file, "this file is never read: a game has at most {d} languages beside its own", .{languages.max_count});
            continue;
        }
        try checkFile(allocator, arena, list, project, own, file);
    }
    return known;
}

/// The game's own lines: a file that does not load says none of them, and every `@key` of the
/// screens would be told as missing in a file that has it.
fn checkOwn(allocator: Allocator, list: *std.ArrayList(Diagnostic), project: *const Project) Error!void {
    if (!project.exists(strings_mod.file_name)) return;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    _ = try linesOf(allocator, arena_state.allocator(), list, project, strings_mod.file_name);
}

/// The lines of a file, or null once it is said why there are none.
fn linesOf(allocator: Allocator, arena: Allocator, list: *std.ArrayList(Diagnostic), project: *const Project, file: []const u8) Error!?Table {
    const bytes = project.readFile(arena, file, max_file_bytes) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try ui_validate.add(allocator, list, .err, file, "this file could not be read ({s})", .{@errorName(err)});
        return null;
    };
    return strings_mod.fromJson(arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotJson => {
            try ui_validate.add(allocator, list, .err, file, "this is no flat JSON object of key and line, so the game says none of it", .{});
            return null;
        },
        // `newer_file.checkProject` says so, with both numbers.
        error.NewerFile => return null,
    };
}

/// The files that look like a language's, in the same order on every machine.
fn filesOf(arena: Allocator, root: []const u8) Error![]const []const u8 {
    const io = blocking_io.io();
    var found: std.ArrayList([]const u8) = .empty;
    var directory = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return &.{};
    defer directory.close(io);
    var walker = directory.iterate();
    while (walker.next(io) catch null) |entry| {
        if (entry.kind == .file and languages.isLikeFile(entry.name)) try found.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sortUnstable([]const u8, found.items, {}, comesFirst);
    return found.items;
}

fn comesFirst(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn checkFile(allocator: Allocator, arena: Allocator, list: *std.ArrayList(Diagnostic), project: *const Project, own: *const Table, file: []const u8) Error!void {
    const lines = try linesOf(allocator, arena, list, project, file) orelse return;
    var missing = Few{};
    var strange = Few{};
    var wrong: usize = 0;
    for (own.rows()) |*row| {
        if (languages.isAbout(row.key) or row.value.len == 0) continue;
        const said = lines.find(row.key) orelse "";
        if (said.len == 0) {
            missing.add(row.key);
            continue;
        }
        const left_out = firstMissing(row.value, said);
        const made_up = if (left_out == null) firstMissing(said, row.value) else null;
        if (left_out == null and made_up == null) continue;
        wrong += 1;
        if (wrong > max_told) continue;
        if (left_out) |shown| {
            try ui_validate.add(allocator, list, .warn, file, "\"{s}\" leaves out {s}, which the game's own line has", .{ row.key, shown });
        } else {
            try ui_validate.add(allocator, list, .warn, file, "\"{s}\" has {s}, which the game's own line does not", .{ row.key, made_up.? });
        }
    }
    if (wrong > max_told) try ui_validate.add(allocator, list, .warn, file, "and {d} more lines like that", .{wrong - max_told});
    for (lines.rows()) |*row| {
        if (!languages.isAbout(row.key) and own.find(row.key) == null and !isEngines(row.key)) strange.add(row.key);
    }
    if (missing.count != 0) {
        try ui_validate.add(allocator, list, .warn, file, "it lacks {d} of the {d} lines of {s}, which are said in the game's own language: {f}", .{ missing.count, countOf(own), strings_mod.file_name, missing });
    }
    if (strange.count != 0) {
        try ui_validate.add(allocator, list, .warn, file, "it has keys that {s} does not have, so nothing says their lines: {f}", .{ strings_mod.file_name, strange });
    }
}

/// A line the engine says by itself, in English until a game's file has it: a translation
/// has it though the game's own lines need not.
fn isEngines(key: []const u8) bool {
    for ([_][]const u8{ "keyboard.", "settings.", "options.", "controls.", "lost_controller." }) |head| if (std.mem.startsWith(u8, key, head)) return true;
    for ([_][]const u8{ "ask.yes", "ask.no", "talk.go_on", "talk.waiting", "talk.hold", "quest.optional", "quest.done", "quest.failed", "touch.skip" }) |known| if (std.mem.eql(u8, key, known)) return true;
    return false;
}

fn countOf(own: *const Table) usize {
    var count: usize = 0;
    for (own.rows()) |*row| if (!languages.isAbout(row.key) and row.value.len != 0) {
        count += 1;
    };
    return count;
}

/// The first value or mark of `line` that `other` has not.
fn firstMissing(line: []const u8, other: []const u8) ?[]const u8 {
    if (@max(line.len, other.len) > max_line_bytes) return null;
    var all = Shown{ .rest = line };
    for (0..max_compared) |_| {
        const one = all.next() orelse break;
        var there = Shown{ .rest = other };
        while (there.next()) |another| {
            if (builtin.is_test) compared += 1;
            if (one.is(another)) break;
        } else return one.text;
    }
    return null;
}

/// What a line has beside its words: `{item.price:,}`, `[b]`, `[link=rope]`.
const Shown = struct {
    rest: []const u8,

    const One = struct {
        text: []const u8,

        /// How a value is written is up to each language.
        fn is(self: One, other: One) bool {
            if (self.text[0] != '{' or other.text[0] != '{') return std.mem.eql(u8, self.text, other.text);
            return std.mem.eql(u8, nameOf(self.text), nameOf(other.text));
        }

        fn nameOf(text: []const u8) []const u8 {
            return std.mem.trim(u8, words.Name.of(text[1 .. text.len - 1]).name, " ");
        }
    };

    fn next(self: *Shown) ?One {
        while (std.mem.indexOfAny(u8, self.rest, "{[")) |at| {
            const is_value = self.rest[at] == '{';
            const end = std.mem.indexOfScalarPos(u8, self.rest, at, if (is_value) '}' else ']') orelse {
                self.rest = self.rest[at + 1 ..];
                continue;
            };
            const text = self.rest[at .. end + 1];
            if (!is_value and !rich.isMark(text[1 .. text.len - 1])) {
                self.rest = self.rest[at + 1 ..];
                continue;
            }
            self.rest = self.rest[end + 1 ..];
            return .{ .text = text };
        }
        return null;
    }
};

/// The words of a screen that are written in it, once the game has another language.
pub fn check(judge: *Judge) Error!void {
    const known = judge.languages orelse return;
    if (known.count == 0) return;
    var found = Few{ .is_quoted = true };
    inline for (.{
        components.Text,     components.Button,    components.TextField,   components.Toggle,      components.Tabs,
        components.Dropdown, components.List,      components.Tooltip,     components.ContextMenu, components.Window,
        components.Setting,  components.SaveSlots, components.LevelSelect,
    }) |Widget| {
        for (judge.screen.entitiesWith(Widget)) |entity| wordsOf(Widget, judge.screen.getComponent(entity, Widget).?, &found);
    }
    if (found.count == 0) return;
    try judge.warn("words are written in the screen itself, where no translation reaches them: {f}. Put each line in {s} and write its key in its place, like \"@shop.buy\"", .{ found, strings_mod.file_name });
}

/// The same for what is written in the open scene.
pub fn checkLabels(allocator: Allocator, list: *std.ArrayList(Diagnostic), world: *const ui_validate.World, known: *const Languages) Error!void {
    if (known.count == 0) return;
    var found = Few{ .is_quoted = true };
    for (world.entitiesWith(components.Label)) |entity| found.look(world.getComponent(entity, components.Label).?.getTemplate());
    if (found.count == 0) return;
    try ui_validate.add(allocator, list, .warn, null, "words are written in the open scene's Labels, where no translation reaches them: {f}. Put each line in {s} and write its key in its place, like \"@quest.find\"", .{ found, strings_mod.file_name });
}

fn wordsOf(comptime Widget: type, widget: *const Widget, found: *Few) void {
    switch (Widget) {
        components.Text => found.look(widget.getTemplate()),
        components.Button, components.Setting => found.look(widget.getLabel()),
        components.Toggle => found.look(widget.getLabel()),
        components.TextField => found.look(widget.getPlaceholder()),
        components.Tabs => for (widget.getTabs()) |*tab| found.look(tab.getLabel()),
        components.Dropdown => {
            found.look(widget.getPlaceholder());
            if (widget.items_len != 0) return found.look(widget.getItemLabel());
            for (widget.getOptions()) |*option| found.look(option.getLabel());
        },
        components.List => {
            found.look(widget.getEmptyText());
            for (widget.getColumns()) |*column| found.look(column.getTitle());
        },
        components.Tooltip => for ([_][]const u8{ widget.getText(), widget.getCompareTitle() }) |line| found.look(line),
        components.ContextMenu => {
            found.look(widget.getTitle());
            for (widget.getOptions()) |*option| found.look(option.getLabel());
        },
        components.Window => found.look(widget.getTitle()),
        components.SaveSlots => for ([_][]const u8{ widget.getRowText(), widget.getEmptyText(), widget.getDeleteText(), widget.getConfirmText(), widget.getPromptText() }) |line| found.look(line),
        components.LevelSelect => for ([_][]const u8{ widget.getRowText(), widget.getDoneText(), widget.getLockedText() }) |line| found.look(line),
        else => comptime unreachable,
    }
}

/// Whether a line says something in some language: two letters side by side that belong to
/// no value and no mark. `x2` and `{gold:,} / {most}` read the same in all of them.
pub fn hasWords(line: []const u8) bool {
    if (strings_mod.isKey(line)) return false;
    var letters: usize = 0;
    var index: usize = 0;
    while (index < line.len) {
        const byte = line[index];
        if (byte == '{' or byte == '[') {
            if (std.mem.indexOfScalarPos(u8, line, index, if (byte == '{') '}' else ']')) |end| {
                if (byte == '{' or rich.isMark(line[index + 1 .. end])) {
                    letters = 0;
                    index = end + 1;
                    continue;
                }
            }
        }
        const length = std.unicode.utf8ByteSequenceLength(byte) catch 1;
        const whole = line[index..@min(index + length, line.len)];
        const letter = std.unicode.utf8Decode(whole) catch 0;
        index += whole.len;
        letters = if (isLetter(letter)) letters + 1 else 0;
        // A sign of Chinese or Japanese is a word by itself.
        if (letters == 2 or letter >= 0x3041 and letter < 0xFF00 and letters == 1) return true;
    }
    return false;
}

/// Of any writing; arrows, stars, hearts and their like are none.
fn isLetter(letter: u21) bool {
    if (letter < 0x80) return std.ascii.isAlphabetic(@intCast(letter));
    if (letter < 0xC0 or letter == 0xD7 or letter == 0xF7) return false;
    if (letter >= 0x2000 and letter < 0x2C00) return false;
    return letter < 0x3000 or letter >= 0x3041 and letter < 0xFE00;
}

/// The first few of many, for a message.
pub const Few = struct {
    first: [most][]const u8 = undefined,
    count: usize = 0,
    is_quoted: bool = false,

    const most: usize = 5;
    const widest: usize = 40;

    fn add(self: *Few, name: []const u8) void {
        if (self.count < most) self.first[self.count] = name;
        self.count += 1;
    }

    /// A line that says something, once.
    pub fn look(self: *Few, line: []const u8) void {
        if (!hasWords(line)) return;
        for (self.first[0..@min(self.count, most)]) |before| if (std.mem.eql(u8, before, line)) return;
        self.add(line);
    }

    pub fn format(self: Few, out: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.first[0..@min(self.count, most)], 0..) |name, index| {
            if (index != 0) try out.writeAll(", ");
            if (!self.is_quoted) {
                try out.writeAll(name);
                continue;
            }
            var end = @min(name.len, widest);
            while (end < name.len and end > 0 and name[end] & 0xC0 == 0x80) end -= 1;
            try out.print("\"{s}{s}\"", .{ name[0..end], if (end < name.len) "..." else "" });
        }
        if (self.count > most) try out.print(" and {d} more", .{self.count - most});
    }
};

test {
    _ = @import("ui_validate_languages_tests.zig");
}
