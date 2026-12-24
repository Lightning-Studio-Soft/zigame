//! **The keyboard a pad types with** (docs/UI.md -> "Typing"): it comes up while a
//! field is typed in and the hands are on a pad, and goes when the field is done with
//! or somebody presses a real key.
//!
//! It is a screen like a game's own (`ui/keyboard_screen.json` beside the engine's
//! code), in the game's theme, and its keys are buttons with `type_text` and
//! `type_key` rows, which any screen may have: ten of them are the keypad of a door.
//! A game with a screen called `on_screen_keyboard` gets that one instead. The engine
//! fills in what it finds there by name: `Keys` (the first row in it, and the first
//! key in that, say how all of them look), `Echo` (a field that shows what is typed),
//! and `Shift`, `Symbols` and `Space`, which go when they would do nothing.
const std = @import("std");
const components = @import("../components/mod.zig");
const api = @import("api.zig");
const serialization = @import("../scene/serialization.zig");
const world_mod = @import("../ecs/world.zig");
const ui = @import("../ui/mod.zig");
const player_ops = @import("player_ops.zig");
const typing_ops = @import("typing_ops.zig");
const screen_ops = @import("screen_ops.zig");
const Session = @import("ops.zig").Session;
const log = @import("../util/log.zig").scoped(.ops);

const World = world_mod.World;
const Entity = ui.layout.Entity;
const Word = ui.keyboard.Word;
const Button = components.Button;
const TextField = components.TextField;
const null_entity = ui.stack.null_entity;

/// What every door calls it (`get_screens`, `zigame screen <p> layout on_screen_keyboard`).
pub const screen_name = "on_screen_keyboard";
/// What stands for its file, which the project does not have.
const engine_path = "zigame:on_screen_keyboard";
const screen_json = @embedFile("../ui/keyboard_screen.json");

/// A button of the pad that presses a key wherever the focus is: by its raw name, as
/// people call it, and what `Hint` says it does (nothing: the same as the next).
const Shortcut = struct { button: []const u8, called: []const u8, says: []const u8, word: ?Word = null, text: []const u8 = "", repeats: bool = false };
const shortcuts = [_]Shortcut{
    .{ .button = "west", .called = "X", .says = "erase", .word = .Backspace, .repeats = true },
    .{ .button = "north", .called = "Y", .says = "space", .text = " ", .repeats = true },
    .{ .button = "leftshoulder", .called = "LB", .says = "", .word = .Left, .repeats = true },
    .{ .button = "rightshoulder", .called = "RB", .says = "move", .word = .Right, .repeats = true },
    .{ .button = "leftstick", .called = "L3", .says = "shift", .word = .Shift },
    .{ .button = "lefttrigger", .called = "LT", .says = "symbols", .word = .Symbols },
    .{ .button = "start", .called = "Start", .says = "done", .word = .Done },
};
/// Frames one is held before it presses again, and between two times after that.
const repeat_delay: u32 = 24;
const repeat_interval: u32 = 3;
/// What is left between the keyboard and the window's edge, in pixels at 1080p.
const edge_room: f32 = 24;
/// Held since before the keyboard was there: no press on it.
const stale: u32 = std.math.maxInt(u32);

/// Capitals for one letter, or until it is pressed again.
const Shift = enum { off, once, locked };

/// What of it a `Session` keeps.
pub const State = struct {
    page: ui.keyboard.Page = .letters,
    shift: Shift = .off,
    /// The field it was opened for.
    field: Entity = null_entity,
    /// How long each shortcut is held.
    held: [shortcuts.len]u32 = @splat(0),
    /// It could not be shown for this field; once is enough to say so.
    has_failed: bool = false,
};

// ─── Up and down ─────────────────────────────────────────────────────────────

/// **Once a stepped frame, before the screens have their hands**: up while a pad
/// types, its keys as the field and the language want them. True when it came up now:
/// the press that brought it is none on it.
pub fn tick(self: *Session) bool {
    if (self.resimulating) return false;
    const state = &self.screen_state.keyboard;
    const typed_in = self.screens.typingIn();
    if (typed_in == null or !self.screen_state.typing.is_pad) {
        state.has_failed = false;
        takeDown(self);
        return false;
    }
    if (self.screens.keyboard()) |instance| {
        follow(self, instance, typed_in.?);
        pressShortcuts(self, instance);
        return false;
    }
    if (state.has_failed) return false;
    const instance = show(self) catch |err| {
        state.has_failed = true;
        log.err("the keyboard for a pad did not come up ({s})", .{@errorName(err)});
        return false;
    };
    follow(self, instance, typed_in.?);
    return true;
}

/// After them: nobody types any more, and it is gone before the frame is drawn.
pub fn settle(self: *Session) void {
    if (!self.resimulating and self.screens.typingIn() == null) takeDown(self);
}

/// Whether `name` is the engine's own keyboard: the game has no screen called that.
pub fn isEngineScreen(self: *const Session, name: []const u8) bool {
    if (!std.mem.eql(u8, name, screen_name)) return false;
    var buffer: [components.screens_mod.max_path_len + 32]u8 = undefined;
    return screen_ops.screenPath(self, name, &buffer) == null;
}

fn show(self: *Session) api.Error!*ui.Instance {
    if (!isEngineScreen(self, screen_name)) {
        if (self.screens.find(screen_name) == null) try screen_ops.showScreenNamed(self, screen_name, false);
        return adopt(self, self.screens.find(screen_name) orelse return error.NotFound);
    }
    const instance = self.screens.push(screen_name, engine_path) catch |err| switch (err) {
        error.TooManyScreens => return error.InvalidField,
        error.OutOfMemory => return error.OutOfMemory,
    };
    errdefer _ = self.screens.remove(screen_name);
    try load(self, &instance.world);
    self.event_log.recordFmt(.script_event, null, "", "{{\"event\":\"screen_shown\",\"screen\":\"{s}\"}}", .{screen_name});
    if (self.scripts) |scripts| scripts.queueScreenEvent(components.screen_mod.shown_event, screen_name);
    return adopt(self, instance);
}

fn adopt(self: *Session, instance: *ui.Instance) *ui.Instance {
    const state = &self.screen_state.keyboard;
    state.* = .{};
    const menu = screen_ops.MenuInput.of(self);
    for (shortcuts, &state.held) |shortcut, *held| held.* = if (isDown(menu, shortcut.button)) stale else 0;
    become(self, instance);
    // In a network match its presses are this player's, and nobody else's action.
    instance.own = true;
    self.screens.comeBack(instance);
    self.screens.sort();
    return instance;
}

fn become(self: *const Session, instance: *ui.Instance) void {
    instance.keyboard = .{};
    instance.adopt();
    if (!std.mem.eql(u8, instance.path(), engine_path) or self.theme.style("keyboard") != null) return;
    // A game whose theme says nothing of it has an edge around it all the same: it
    // lies over other panels.
    const sheet = ui.bindings.findByName(&instance.world, "Sheet") orelse return;
    const panel = instance.world.getComponentMut(sheet, components.Panel) orelse return;
    panel.border = 2;
    components.ui_common.setString(&panel.border_color, &panel.border_color_len, "muted");
}

fn takeDown(self: *Session) void {
    const instance = self.screens.keyboard() orelse return;
    _ = screen_ops.hideOwn(self, instance.name());
}

/// **The engine's own in a world of its own, for measuring**
/// (`zigame screen <p> layout on_screen_keyboard`): as it is for a field that lets
/// everything in.
pub fn openScratch(self: *Session) api.Error!*ui.Instance {
    const instance = try self.allocator.create(ui.Instance);
    errdefer self.allocator.destroy(instance);
    instance.* = .init(self.allocator);
    errdefer instance.deinit();
    instance.setName(screen_name);
    instance.setPath(engine_path);
    try load(self, &instance.world);
    dress(self, instance);
    return instance;
}

/// The same for a game's own: its keys as they are for a field that lets everything
/// in.
pub fn dress(self: *Session, instance: *ui.Instance) void {
    become(self, instance);
    fill(self, instance, .{}, &.{});
}

fn load(self: *Session, world: *World) api.Error!void {
    var diag = serialization.Diag{};
    serialization.worldFromJsonDiag(self.allocator, world, &self.registry, screen_json, &diag) catch |err| {
        log.err("the keyboard for a pad: {s}", .{if (diag.message().len > 0) diag.message() else @errorName(err)});
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
    };
}

// ─── What its keys say ───────────────────────────────────────────────────────

/// It says what the field that is typed in says, with the keys that field lets in.
fn follow(self: *Session, instance: *ui.Instance, typed_in: *ui.Instance) void {
    const state = &self.screen_state.keyboard;
    const entity = typed_in.view.typing;
    const field = typed_in.world.getComponent(entity, TextField) orelse return;
    if (state.field != entity) {
        state.field = entity;
        state.page = .letters;
        state.shift = .off;
        keepAway(self, instance, typed_in);
    }
    fill(self, instance, state.*, field);
    echo(instance, field, typed_in.view.typed() orelse return);
}

/// The engine's own comes up in the half of the window where the field is not, so that
/// what is above a chat's line can still be read.
fn keepAway(self: *Session, instance: *ui.Instance, typed_in: *ui.Instance) void {
    if (!std.mem.eql(u8, instance.path(), engine_path)) return;
    const nodes = screen_ops.screenNodes(self, typed_in, self.ui_width, self.ui_height) catch return;
    const field = nodes[ui.interact.indexOf(nodes, .{ .entity = typed_in.view.typing }) orelse return].rect;
    const sheet = ui.bindings.findByName(&instance.world, "Sheet") orelse return;
    const panel = instance.world.getComponentMut(sheet, components.Panel) orelse return;
    const is_low = field.y + field.h / 2 > @as(f32, @floatFromInt(self.ui_height)) / 2;
    panel.anchor = if (is_low) .top else .bottom;
    panel.pivot = panel.anchor;
    panel.offset[1] = if (is_low) edge_room else -edge_room;
}

/// The face the keys' letters are drawn with.
fn fontOf(self: *const Session) []const u8 {
    if (self.theme.style("key")) |look| if (look.getFont().len != 0) return look.getFont();
    return self.theme.getFont();
}

fn askFor(self: *Session, state: State, field: *const TextField) ui.keyboard.Ask {
    return .{
        .page = state.page,
        .is_shifted = state.shift != .off,
        .letters = self.strings.lookup("keyboard.letters") orelse "",
        .capitals = self.strings.lookup("keyboard.capitals") orelse "",
        .allow = field.getAllow(),
        .metrics = self.screen_state.fonts.find(fontOf(self), false),
    };
}

/// The keys as this field and this moment want them, when they are not already so.
fn fill(self: *Session, instance: *ui.Instance, state: State, field: *const TextField) void {
    const ask = askFor(self, state, field);
    const board = &instance.keyboard.?;
    const asked = stampOf(self, ask, state.shift);
    if (board.made_for == asked) return;
    const world = &instance.world;
    if (board.made_for == 0) if (buttonOf(world, "Shift")) |shift| {
        board.shift_look = shift.*;
    };
    board.made_for = asked;
    const rows = ui.keyboard.rowsOf(ask);
    if (ui.bindings.findByName(world, "Keys")) |keys| {
        setKeys(instance, keys, &rows) catch |err| log.err("the keyboard for a pad has no keys ({s})", .{@errorName(err)});
    }

    var other = ask;
    other.is_shifted = !ask.is_shifted;
    const others = ui.keyboard.rowsOf(other);
    if (buttonOf(world, "Shift")) |shift| {
        setWords(shift, if (state.shift == .locked) self.strings.lookup("keyboard.caps") orelse "Caps" else self.strings.lookup("keyboard.shift") orelse "Shift");
        shift.visible = !sameLetters(&rows, &others);
        shift.color = board.shift_look.color;
        shift.color_len = board.shift_look.color_len;
        shift.text_color = board.shift_look.text_color;
        shift.text_color_len = board.shift_look.text_color_len;
        if (ask.is_shifted) {
            components.ui_common.setString(&shift.color, &shift.color_len, "accent");
            components.ui_common.setString(&shift.text_color, &shift.text_color_len, ui.contrast.readable(&self.theme, "accent", "text", "background"));
        }
    }
    const next = ui.keyboard.after(ask);
    if (buttonOf(world, "Symbols")) |symbols| {
        var buffer: [32]u8 = undefined;
        const key = switch (next) {
            .letters => "keyboard.abc",
            .symbols => "keyboard.symbols",
            .accents => "keyboard.accents",
        };
        setWords(symbols, self.strings.lookup(key) orelse firstLetters(ask, next, &buffer));
        symbols.visible = next != ask.page;
    }
    if (buttonOf(world, "Space")) |space| {
        if (self.strings.lookup("keyboard.space")) |words| setWords(space, words);
        space.visible = ui.text_rules.allows(ask.allow, ' ');
    }
    if (self.strings.lookup("keyboard.erase")) |words| if (buttonOf(world, "Erase")) |erase| setWords(erase, words);
    if (self.strings.lookup("keyboard.done")) |words| if (buttonOf(world, "Done")) |done| setWords(done, words);
    const metrics = ask.metrics.?;
    for ([_]struct { name: []const u8, plain: []const u8, drawn: []const u8, letter: u21 }{
        .{ .name = "Left", .plain = "<", .drawn = "\u{2190}", .letter = 0x2190 },
        .{ .name = "Right", .plain = ">", .drawn = "\u{2192}", .letter = 0x2192 },
    }) |arrow| {
        const button = buttonOf(world, arrow.name) orelse continue;
        if (std.mem.eql(u8, button.getLabel(), arrow.plain) and metrics.glyph(arrow.letter).index != 0) button.setLabel(arrow.drawn);
    }
    const hint = ui.bindings.findByName(world, "Hint") orelse return;
    const text = world.getComponentMut(hint, components.Text) orelse return;
    var line: [components.ui_common.max_text_len]u8 = undefined;
    if (self.strings.lookup("keyboard.hint")) |words| text.setText(words) else if (text.getText().len == 0) text.setText(hintOf(self, &line));
}

/// What the pad's own buttons do here, for those that do it.
fn hintOf(self: *const Session, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    for (shortcuts) |shortcut| {
        if (isMenuButton(self, shortcut.button)) continue;
        writer.print("{s} {s}{s}", .{ shortcut.called, shortcut.says, if (shortcut.says.len == 0) "" else "    " }) catch break;
    }
    const back = player_ops.mapOf(self, 1).find("ui_back");
    if (back) |action| for (action.slice()) |*binding| {
        const called = for ([_][2][]const u8{ .{ "east", "B" }, .{ "south", "A" }, .{ "west", "X" }, .{ "north", "Y" }, .{ "back", "Back" } }) |known| {
            if (std.ascii.eqlIgnoreCase(known[0], binding.getName())) break known[1];
        } else continue;
        writer.print("{s} close", .{called}) catch {};
        break;
    };
    return std.mem.trimEnd(u8, writer.buffered(), " ");
}

fn stampOf(self: *const Session, ask: ui.keyboard.Ask, shift: Shift) u64 {
    var hasher = std.hash.Wyhash.init(self.strings.stamp);
    for ([_][]const u8{ ask.letters, ask.capitals, ask.allow, fontOf(self) }) |words| {
        hasher.update(words);
        hasher.update(&.{0});
    }
    hasher.update(&.{ @backingInt(ask.page), @backingInt(shift) });
    return hasher.final() | 1;
}

fn sameLetters(rows: *const ui.keyboard.Rows, others: *const ui.keyboard.Rows) bool {
    if (!rows.isAlike(others)) return false;
    for (0..rows.len) |index| if (!std.mem.eql(u21, rows.row(index), others.row(index))) return false;
    return true;
}

/// What the key to a page says: its first three letters.
fn firstLetters(ask: ui.keyboard.Ask, page: ui.keyboard.Page, buffer: []u8) []const u8 {
    var there = ask;
    there.page = page;
    const rows = ui.keyboard.rowsOf(there);
    var least: [3]u21 = @splat(std.math.maxInt(u21));
    var writer: std.Io.Writer = .fixed(buffer);
    if (page == .symbols) {
        // The digits are on the first page too.
        const row = rows.row(@min(1, rows.len -| 1));
        for (row[0..@min(row.len, 3)]) |letter| writer.print("{u}", .{letter}) catch {};
        return writer.buffered();
    }
    for (0..rows.len) |index| for (rows.row(index)) |letter| {
        if (letter < 'A' or !ui.graphemes.isWord(letter)) continue;
        var candidate = letter;
        for (&least) |*held| if (candidate < held.*) std.mem.swap(u21, held, &candidate);
    };
    for (least) |letter| if (letter != std.math.maxInt(u21)) writer.print("{u}", .{ui.keyboard.capitalOf(letter)}) catch {};
    return writer.buffered();
}

fn buttonOf(world: *World, name: []const u8) ?*Button {
    return world.getComponentMut(ui.bindings.findByName(world, name) orelse return null, Button);
}

/// A letter on a key is no name of a value.
fn setWords(button: *Button, words: []const u8) void {
    button.setLabel(if (std.mem.eql(u8, words, "{")) "{{" else words);
}

/// The rows of keys, made of the first row there is and the first key in it.
fn setKeys(instance: *ui.Instance, keys: Entity, rows: *const ui.keyboard.Rows) !void {
    const world = &instance.world;
    if (hasRows(world, keys, rows)) {
        for (world.getChildren(keys).?, 0..) |row, index| {
            for (world.getChildren(row).?, rows.row(index)) |key, letter| setKey(world, key, letter);
        }
        return;
    }
    const first_row = firstOf(world, keys);
    const first_key = if (first_row) |row| firstOf(world, row) else null;
    const row_look = if (first_row) |row| world.getComponent(row, components.Panel) else null;
    const key_look = if (first_key) |key| world.getComponent(key, Button) else null;
    var row_like: components.Panel = if (row_look) |look| look.* else .{ .layout = .row, .width_mode = .fit, .height_mode = .fit, .size = @splat(0), .padding = 0 };
    row_like.visible = true;
    var key_like: Button = if (key_look) |look| look.* else .{ .size = .{ 84, 64, 0, 0 } };
    key_like.visible = true;
    const at = placeOf(world, keys, instance.focus);
    destroyUnder(world, keys);
    var focus: Entity = null_entity;
    for (0..rows.len) |row_index| {
        const row = try world.createEntity();
        try world.setParent(row, keys);
        try world.setComponent(row, components.Panel, row_like);
        for (rows.row(row_index), 0..) |letter, key_index| {
            const key = try world.createEntity();
            var name: [8]u8 = undefined;
            try world.setName(key, std.fmt.bufPrint(&name, "Key {u}", .{letter}) catch "Key");
            try world.setParent(key, row);
            try world.setComponent(key, Button, key_like);
            setKey(world, key, letter);
            // Where the focus was, or on the first letter under the digits.
            const wanted: [2]usize = if (at) |place| .{ @min(place[0], rows.len - 1), place[1] } else .{ @min(1, rows.len - 1), 0 };
            if (row_index == wanted[0] and key_index <= wanted[1]) focus = key;
        }
    }
    if (at != null or !instance.focus_seeded) {
        instance.setFocus(focus);
        instance.focus_seeded = focus != null_entity;
    }
}

fn hasRows(world: *const World, keys: Entity, rows: *const ui.keyboard.Rows) bool {
    const children = world.getChildren(keys) orelse return rows.len == 0;
    if (children.len != rows.len) return false;
    for (children, 0..) |row, index| {
        const own = world.getChildren(row) orelse return false;
        if (own.len != rows.row(index).len) return false;
    }
    return true;
}

fn setKey(world: *World, key: Entity, letter: u21) void {
    const button = world.getComponentMut(key, Button) orelse return;
    var buffer: [4]u8 = undefined;
    const length = std.unicode.utf8Encode(letter, &buffer) catch return;
    setWords(button, buffer[0..length]);
    // Its sounds and whatever else the game gave it stay; what it types is this.
    const rows = button.reactions[0..button.reaction_count];
    const own = for (rows) |*row| {
        if (row.do == .type_text) break row;
    } else blk: {
        if (rows.len == button.reactions.len) return;
        button.reaction_count += 1;
        break :blk &button.reactions[rows.len];
    };
    own.* = .{ .on = .click, .do = .type_text, .value_len = @intCast(length) };
    @memcpy(own.value[0..length], buffer[0..length]);
}

fn firstOf(world: *const World, parent: Entity) ?Entity {
    const children = world.getChildren(parent) orelse return null;
    return if (children.len == 0) null else children[0];
}

/// The row and the place in it of a key; null for any other widget.
fn placeOf(world: *const World, keys: Entity, key: Entity) ?[2]usize {
    if (key == null_entity) return null;
    const row = world.getParent(key) orelse return null;
    if (world.getParent(row) != keys) return null;
    const row_index = std.mem.indexOfScalar(Entity, world.getChildren(keys).?, row) orelse return null;
    return .{ row_index, std.mem.indexOfScalar(Entity, world.getChildren(row).?, key) orelse return null };
}

fn destroyUnder(world: *World, parent: Entity) void {
    while (firstOf(world, parent)) |child| {
        destroyUnder(world, child);
        world.destroyEntity(child);
    }
}

/// The keyboard may lie over the field: it shows what stands in it, caret and all.
fn echo(instance: *ui.Instance, field: *const TextField, held: *const ui.view.Field) void {
    const world = &instance.world;
    const entity = ui.bindings.findByName(world, "Echo") orelse return;
    const own = world.getComponent(entity, TextField) orelse return;
    const view = &instance.view;
    view.mirror = entity;
    if (own.multiline != field.multiline or own.password != field.password or !std.mem.eql(u8, own.getPattern(), field.getPattern()) or !std.mem.eql(u8, own.getPlaceholder(), field.getPlaceholder())) {
        const mine = world.getComponentMut(entity, TextField).?;
        mine.multiline = field.multiline;
        mine.password = field.password;
        mine.setPattern(field.getPattern());
        mine.setPlaceholder(field.getPlaceholder());
        // Of many lines it shows three.
        mine.height_mode = if (field.multiline) .pixels else .fit;
        mine.size[1] = if (field.multiline) 132 else 0;
    }
    const shown = view.fieldOf(entity, "", .{ .is_multiline = field.multiline }) catch return;
    const edit = &held.edit;
    if (std.mem.eql(u8, shown.edit.getText(), edit.getText()) and std.meta.eql(shown.edit.caret, edit.caret) and shown.edit.anchor == edit.anchor) return;
    shown.edit.setText(edit.getText(), .{ .is_multiline = field.multiline }) catch return;
    shown.edit.caret = edit.caret;
    shown.edit.anchor = edit.anchor;
    view.caret_at = view.clock;
    view.touch();
}

// ─── Its keys pressed ────────────────────────────────────────────────────────

fn pressShortcuts(self: *Session, instance: *ui.Instance) void {
    const state = &self.screen_state.keyboard;
    const menu = screen_ops.MenuInput.of(self);
    for (shortcuts, &state.held) |shortcut, *held| {
        if (!isDown(menu, shortcut.button)) {
            held.* = 0;
            continue;
        }
        if (held.* == stale or isMenuButton(self, shortcut.button)) continue;
        held.* += 1;
        const again = shortcut.repeats and held.* > repeat_delay and (held.* - repeat_delay) % repeat_interval == 0;
        if (held.* != 1 and !again) continue;
        if (shortcut.word) |word| press(self, instance, "", word) else put(self, instance, "", shortcut.text);
    }
}

fn isDown(menu: screen_ops.MenuInput, button: []const u8) bool {
    return menu.keyHeld(button) or menu.axis(button) > 0.5;
}

/// A game may have put accept or back on that button.
fn isMenuButton(self: *const Session, button: []const u8) bool {
    for ([_][]const u8{ "ui_accept", "ui_back" }) |name| {
        const action = player_ops.mapOf(self, 1).find(name) orelse continue;
        for (action.slice()) |*binding| if (std.ascii.eqlIgnoreCase(binding.getName(), button)) return true;
    }
    return false;
}

/// **A `type_text` or a `type_key` row** (`components/reactions.zig`), on whatever
/// screen.
pub fn typeRow(ctx: *anyopaque, world: *World, target: []const u8, value: []const u8, is_key: bool) void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    for (self.screens.shown()) |instance| {
        if (&instance.world != world) continue;
        if (!is_key) return put(self, instance, target, value);
        const word = std.meta.stringToEnum(Word, value) orelse return log.warn("type_key: no key is called \"{s}\"", .{value});
        return press(self, instance, target, word);
    }
}

const Meant = struct { instance: *ui.Instance, entity: Entity };

/// The field a row on `from` means: one of that screen's by its name, else the one
/// that is typed in.
fn meantBy(self: *Session, from: *ui.Instance, target: []const u8) ?Meant {
    if (target.len != 0) {
        const entity = ui.bindings.findByName(&from.world, target) orelse return null;
        return if (from.world.hasComponent(entity, TextField)) .{ .instance = from, .entity = entity } else null;
    }
    const instance = self.screens.typingIn() orelse return null;
    return .{ .instance = instance, .entity = instance.view.typing };
}

fn put(self: *Session, from: *ui.Instance, target: []const u8, text: []const u8) void {
    const meant = meantBy(self, from, target) orelse return log.warn("type_text: no field called \"{s}\" is there, and none is typed in", .{target});
    _ = typeInto(self, meant, &.{ .text = text });
    const state = &self.screen_state.keyboard;
    if (from.keyboard != null and state.shift == .once and !std.mem.eql(u8, text, " ")) state.shift = .off;
}

fn press(self: *Session, from: *ui.Instance, target: []const u8, word: Word) void {
    const state = &self.screen_state.keyboard;
    switch (word) {
        .Shift => {
            state.shift = switch (state.shift) {
                .off => .once,
                .once => .locked,
                .locked => .off,
            };
            return;
        },
        .Symbols => {
            const meant = meantBy(self, from, "") orelse return;
            const field = meant.instance.world.getComponent(meant.entity, TextField) orelse return;
            state.page = ui.keyboard.after(askFor(self, state.*, field));
            return;
        },
        else => {},
    }
    const meant = meantBy(self, from, target) orelse return log.warn("type_key: no field called \"{s}\" is there, and none is typed in", .{target});
    const field = meant.instance.world.getComponent(meant.entity, TextField) orelse return;
    const key: ui.typing.Key = switch (word) {
        .Backspace, .Clear => .backspace,
        .Delete => .delete,
        .Return, .Done => .enter,
        .Left => .left,
        .Right => .right,
        .Up => .up,
        .Down => .down,
        .Home => .home,
        .End => .end,
        .Shift, .Symbols => unreachable,
    };
    if (word == .Clear) if (meant.instance.view.fields.get(meant.entity)) |held| held.edit.chooseAll();
    // In a field of many lines Enter is a new one, and with Ctrl it is done.
    const said = typeInto(self, meant, &.{ .pressed = .initOne(key), .control = word == .Done and field.multiline });
    if (word != .Done) return;
    const is_empty = if (meant.instance.view.fields.get(meant.entity)) |held| held.edit.getText().len == 0 else true;
    if ((said.submitted or is_empty) and meant.instance.view.typing == meant.entity) meant.instance.stopTyping();
}

fn typeInto(self: *Session, meant: Meant, keys: *const ui.typing.Keys) ui.typing.Said {
    const nodes = screen_ops.screenNodes(self, meant.instance, self.ui_width, self.ui_height) catch return .{};
    return ui.interact.typeInto(meant.instance, nodes, meant.entity, .{
        .typed = keys,
        .tables = &self.screen_state.tables,
        .fonts = &self.screen_state.fonts,
        .scale = screen_ops.scaleOf(self, meant.instance),
    });
}

test {
    _ = @import("keyboard_ops_tests.zig");
}
