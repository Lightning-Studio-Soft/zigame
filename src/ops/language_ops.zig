//! **The language a game speaks** (docs/UI.md -> "In more than one language"): the one the
//! player chose, else the first one their machine asks for that the game has, else the
//! game's own. Its lines go before those of `strings.json` (`ui.strings.Table.over`).
//!
//! It is this machine's alone, like all of a screen: no match sends it. A recording says
//! in which one it was made (`Replay.Header`), for a longer line moves what is pressed.
const std = @import("std");
const blocking_io = @import("../util/blocking_io.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const harness = @import("../harness/harness.zig");
const newer_file = @import("../project/newer_file.zig");
const behaviour = @import("../project/behaviour.zig");
const ui = @import("../ui/mod.zig");
const ui_bindings = @import("../scripting/ui_bindings.zig");
const Session = @import("ops.zig").Session;
const log = @import("../util/log.zig").scoped(.ops);

const languages = ui.languages;
const Language = languages.Language;
const Tag = languages.Tag;

/// As many as a machine is asked for.
const max_wished: usize = 8;
const max_file_bytes: usize = 1 << 20;

/// What somebody who measures asks for instead of a language: the game's own lines, longer
/// (`ui.languages.Long`).
pub const long_name = "long";

/// What goes before the player's choice: a recording's language, or a command's.
pub const Held = union(enum) { tag: Tag, long };

pub const State = struct {
    known: languages.Languages = .{},
    /// What the others call themselves is read when somebody asks for the list.
    are_named: bool = false,
    /// Another number for another list: the table a screen shows is made again.
    edition: u64 = 1,
    /// The one in force; null is the game's own.
    current: ?Tag = null,
    /// Its lines.
    lines: ui.Table,
    long: ?languages.Long = null,
    /// What the machine asks for, the first wish first. A host with no window asks for
    /// nothing, so a test and a command read the same on every machine.
    wished: [max_wished]Tag = undefined,
    wished_count: usize = 0,
    held: ?Held = null,
    /// `gameflow.revision` as it was when this was last looked at; null looks again.
    seen: ?u32 = null,

    pub fn init(allocator: std.mem.Allocator) State {
        return .{ .lines = ui.strings.empty(allocator) };
    }

    pub fn deinit(self: *State) void {
        self.lines.deinit();
        if (self.long) |*long| long.deinit();
    }
};

/// The project's languages, once its own lines are read.
pub fn open(self: *Session) void {
    list(self);
    follow(self);
}

/// Once a frame. Nothing for a game that speaks one language.
pub fn follow(self: *Session) void {
    const state = &self.language;
    if (state.known.count == 0 and state.held == null and state.current == null and state.long == null) return;
    if (state.seen == self.gameflow.revision) return;
    settle(self);
}

/// `strings.json` is another table now.
pub fn onOwnChanged(self: *Session) void {
    const state = &self.language;
    self.strings.speak(if (state.current != null) &state.lines else null, if (state.long) |*long| long else null);
    list(self);
    again(self);
}

/// A `strings.<tag>.json` came, went or says something else. What is wrong with it, or null;
/// then the lines that were read before stay.
pub fn onFileChanged(self: *Session, path: []const u8) ?anyerror {
    const state = &self.language;
    list(self);
    const tag = languages.tagOfFile(path) orelse return null;
    if (state.known.find(tag.get()) != null) if (state.current) |*speaking| if (speaking.is(tag.get())) {
        const lines = read(self, speaking) catch |err| return err;
        state.lines.deinit();
        state.lines = lines;
        self.strings.speak(&state.lines, null);
        sayAgain(self);
        return null;
    };
    again(self);
    return null;
}

/// The one in force.
pub fn current(self: *const Session) *const Language {
    const state = &self.language;
    const tag = if (state.current) |*tag| tag else return &state.known.own;
    return state.known.find(tag.get()) orelse &state.known.own;
}

/// The player chose: kept with their other options. "" is what their machine asks for. False
/// for a language this game does not speak.
pub fn choose(self: *Session, text: []const u8) bool {
    const state = &self.language;
    const tag: ?Tag = if (text.len == 0) null else (state.known.find(text) orelse return false).tag;
    // A rollback runs the step again, and nobody chooses a second time.
    if (self.resimulating) return true;
    gameflow_ops.progressOf(self).language = tag;
    // In a recording that is played again it is the recording's player who chose.
    if (state.held != null) state.held = .{ .tag = tag orelse state.known.own.tag };
    gameflow_ops.writeProgress(self);
    settle(self);
    return true;
}

/// What the person's machine asks for, the way it spells it: `de-AT,en;q=0.8`, `pt_BR.UTF-8`.
pub fn setWished(self: *Session, text: []const u8) void {
    const state = &self.language;
    state.wished_count = languages.wishesOf(text, &state.wished).len;
    again(self);
}

/// What a command's `language` asks for: one of this game's by its tag, or `long`.
pub fn heldOf(self: *const Session, comptime what: []const u8, text: []const u8) error{NotFound}!Held {
    if (std.mem.eql(u8, text, long_name)) return .long;
    if (self.language.known.find(text)) |one| return .{ .tag = one.tag };
    var buffer: [256]u8 = undefined;
    var known: std.Io.Writer = .fixed(&buffer);
    for (0..self.language.known.total()) |index| {
        known.print("{s}{s}", .{ if (index == 0) "" else ", ", self.language.known.at(index).tag.get() }) catch break;
    }
    log.err(what ++ ": this game does not speak \"{s}\"; it speaks {s}. A language is a file beside strings.json (strings.de.json); \"long\" is the game's own lines, longer", .{ text, known.buffered() });
    return error.NotFound;
}

/// This one whatever the player chose; null is theirs again. Answers what was held before.
pub fn hold(self: *Session, held: ?Held) ?Held {
    const before = self.language.held;
    self.language.held = held;
    again(self);
    return before;
}

/// A recording begins: which language is in force is a part of how it is pressed.
pub fn record(self: *const Session, recording: *harness.Replay) void {
    recording.header.language = self.language.current;
}

/// It is played again, on whichever machine.
pub fn playAgain(self: *Session, recording: *const harness.Replay) void {
    _ = hold(self, .{ .tag = recording.header.language orelse self.language.known.own.tag });
}

/// What `{setting.language}` and `{setting.language.name}` say; null for any other name.
pub fn wordsOf(self: *Session, name: []const u8, buffer: []u8) ?[]const u8 {
    const is_name = std.mem.eql(u8, name, ui.bindings.language_words_name);
    if (!is_name and !std.mem.eql(u8, name, ui.bindings.language_name)) return null;
    if (is_name) nameThem(self);
    const one = current(self);
    const words = if (is_name) one.label() else one.tag.get();
    const length = @min(words.len, buffer.len);
    @memcpy(buffer[0..length], words[0..length]);
    return buffer[0..length];
}

/// `zigame.ui.language()`.
pub fn forScript(ctx: *anyopaque) ui_bindings.Spoken {
    const self: *Session = @ptrCast(@alignCast(ctx));
    nameThem(self);
    const one = current(self);
    return .{ .tag = one.tag.get(), .name = one.label() };
}

/// `zigame.ui.set_language(tag)`: what the player's own choice does.
pub fn fromScript(ctx: *anyopaque, tag: []const u8) bool {
    const self: *Session = @ptrCast(@alignCast(ctx));
    return choose(self, tag);
}

/// `zigame.ui.words(key, values)`: the line a key names with its values in it, in `buffer`.
/// A key without a line is itself, as it is on a screen.
pub fn wordsForScript(ctx: *anyopaque, key: []const u8, given: []const ui.data.Field, buffer: []u8) []const u8 {
    const self: *Session = @ptrCast(@alignCast(ctx));
    var names = ui.names.Names{ .sources = .{ .game = &self.world, .registry = &self.registry, .strings = &self.strings, .extra = gameflow_ops.bindingSource(self), .time = self.elapsed } };
    var values = Given{ .fields = given, .rest = names.outside() };
    const scope = ui.words.Scope{ .outside = .{ .ctx = &values, .lookup = Given.lookup, .number = Given.number }, .strings = &self.strings };
    const line = self.strings.lookup(key) orelse return std.fmt.bufPrint(buffer, "@{s}", .{key}) catch "";
    return ui.words.into(buffer, line, &scope);
}

/// The values a script gives a line, before the game's: `{name}`, and `{item.name}` for a
/// line that a list says too.
const Given = struct {
    fields: []const ui.data.Field,
    rest: ui.words.Outside,

    fn find(self: *const Given, name: []const u8) ?ui.data.Value {
        const own = if (std.mem.startsWith(u8, name, "item.")) name["item.".len..] else name;
        for (self.fields) |*field| if (std.mem.eql(u8, field.name, own)) return field.value;
        return null;
    }

    fn lookup(ctx: *anyopaque, name: []const u8, buffer: []u8) ?ui.data.Value {
        const self: *const Given = @ptrCast(@alignCast(ctx));
        return self.find(name) orelse self.rest.find(name, buffer);
    }

    fn number(ctx: *anyopaque, name: []const u8) ?f64 {
        const self: *const Given = @ptrCast(@alignCast(ctx));
        if (self.find(name) != null) return null;
        const numberOf = self.rest.number orelse return null;
        return numberOf(self.rest.ctx, name);
    }
};

/// The table `setting.languages`, for a drop-down or a list to choose from.
pub fn fillTable(self: *Session) !void {
    const state = &self.language;
    const set = try self.screen_state.tables.open(languages.table_name);
    if (set.origin == state.edition) return;
    set.origin = state.edition;
    nameThem(self);
    var fields: [languages.max_count + 1][2]ui.data.Field = undefined;
    var rows: [languages.max_count + 1][]const ui.data.Field = undefined;
    const count = state.known.total();
    for (fields[0..count], rows[0..count], 0..) |*row, *slice, index| {
        const one = state.known.at(index);
        row.* = .{ .{ .name = "id", .value = .{ .text = one.tag.get() } }, .{ .name = "name", .value = .{ .text = one.label() } } };
        slice.* = row;
    }
    return set.replace(rows[0..count]);
}

/// Which files there are.
fn list(self: *Session) void {
    const state = &self.language;
    state.edition +%= 1;
    state.are_named = false;
    const own = self.strings.own();
    state.known = .of(own.find(languages.tag_key), own.find(languages.name_key));
    const io = blocking_io.io();
    var directory = std.Io.Dir.cwd().openDir(io, self.project.root, .{ .iterate = true }) catch return;
    defer directory.close(io);
    var walker = directory.iterate();
    while (walker.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        const tag = languages.tagOfFile(entry.name) orelse continue;
        // Its own lines are in strings.json; `check` says so.
        if (state.known.own.tag.is(tag.get())) continue;
        if (!state.known.add(.{ .tag = tag })) return log.warn("more than {d} languages: {s} is not looked at", .{ languages.max_count, entry.name });
    }
}

/// What each calls itself.
fn nameThem(self: *Session) void {
    const state = &self.language;
    if (state.are_named) return;
    state.are_named = true;
    for (state.known.others[0..state.known.count]) |*one| {
        var lines = read(self, &one.tag) catch continue;
        defer lines.deinit();
        if (lines.find(languages.name_key)) |text| one.setName(text);
    }
}

fn read(self: *Session, tag: *const Tag) !ui.Table {
    var buffer: [languages.max_file_len]u8 = undefined;
    const bytes = try self.project.readFile(self.allocator, languages.fileOf(tag, &buffer), max_file_bytes);
    defer self.allocator.free(bytes);
    return ui.strings.fromJson(self.strings.allocator, bytes);
}

/// What is wrong with a language's file that was not read, in words: in `buffer` where they
/// need room.
pub fn whyNot(self: *Session, path: []const u8, refused: anyerror, buffer: *[newer_file.max_words]u8) []const u8 {
    switch (refused) {
        error.NotJson, error.NewerFile => |known| {
            const bytes = self.project.readFile(self.allocator, path, max_file_bytes) catch return @errorName(refused);
            defer self.allocator.free(bytes);
            return ui.strings.whyNot(known, self.allocator, bytes, buffer);
        },
        else => return @errorName(refused),
    }
}

fn again(self: *Session) void {
    self.language.seen = null;
    follow(self);
}

/// Which one it is to be, and that one in force.
fn settle(self: *Session) void {
    const state = &self.language;
    const is_long = if (state.held) |held| held == .long else false;
    const wanted = wantedOf(self);
    state.seen = self.gameflow.revision;
    if (is_long == (state.long != null) and same(state.current, wanted)) return;
    var lines = ui.strings.empty(self.strings.allocator);
    if (wanted) |*tag| lines = read(self, tag) catch |err| {
        // The lines that are up stay; `check` names the file.
        var buffer: [languages.max_file_len]u8 = undefined;
        var words: [newer_file.max_words]u8 = undefined;
        const file = languages.fileOf(tag, &buffer);
        return log.warn("{s}: not read ({s})", .{ file, whyNot(self, file, err, &words) });
    };
    state.lines.deinit();
    state.lines = lines;
    state.current = wanted;
    if (state.long) |*long| long.deinit();
    state.long = if (is_long) .init(self.strings.allocator) else null;
    self.strings.speak(if (wanted != null) &state.lines else null, if (state.long) |*long| long else null);
    sayAgain(self);
}

/// Null is the game's own.
fn wantedOf(self: *Session) ?Tag {
    const state = &self.language;
    const known = &state.known;
    const own = &known.own;
    const one = if (state.held) |*held| switch (held.*) {
        .tag => |*tag| known.find(tag.get()) orelse own,
        .long => own,
    } else chosen: {
        if (gameflow_ops.progressOf(self).language) |*tag| if (known.find(tag.get())) |one| break :chosen one;
        // What a game of 1.0 has beside its lines was never read, and may be half done.
        if (!behaviour.of(self.project.manifest()).speak_translations) break :chosen own;
        break :chosen known.answerTo(state.wished[0..state.wished_count]);
    };
    return if (one == own) null else one.tag;
}

fn same(left: ?Tag, right: ?Tag) bool {
    const one = if (left) |*tag| tag else return right == null;
    return if (right) |*other| one.is(other.get()) else false;
}

/// Every line that is up, in the language that is in force now: also of what is made once
/// for a screen, the rows of a level select and a slot picker.
fn sayAgain(self: *Session) void {
    self.gameflow.revision +%= 1;
    self.saves_revision +%= 1;
    self.language.seen = self.gameflow.revision;
    self.resolveBindings();
}

test {
    _ = @import("language_ops_tests.zig");
}
