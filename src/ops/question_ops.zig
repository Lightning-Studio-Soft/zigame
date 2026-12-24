//! **A question with a yes and a no** (docs/UI.md -> "Menus and questions"): what an `ask`
//! row of a screen or of the game says, and `zigame.ui.ask` in a script, over everything
//! else until somebody answers.
//!
//! The dialog is `ui/ask_screen.json` beside the engine's code, in the game's theme. A
//! game that wants its own has a screen called `ask`: it shows `{ask.question}`, and its
//! two buttons are called `Yes` and `No`. Back is no, and so is the button that has the
//! focus, so that a thing is not destroyed by pressing twice.
//!
//! Questions wait for one another. One whose asker is gone (its screen closed, its entity
//! destroyed, its script loaded again) goes too, and nobody is told anything.
const std = @import("std");
const api = @import("api.zig");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const controller_ops = @import("controller_ops.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const screen_ops = @import("screen_ops.zig");
const serialization = @import("../scene/serialization.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const ui = @import("../ui/mod.zig");
const ui_bindings = @import("../scripting/ui_bindings.zig");
const World = @import("../ecs/world.zig").World;
const Session = @import("ops.zig").Session;
const log = @import("../util/log.zig").scoped(.ops);

const Entity = sparse_set.Entity;

/// The dialog, as every door names it. A game's own screen of that name wins.
pub const screen_name = "ask";
/// What the engine's own is called where a file's path would be.
const engine_path = "zigame:ask";
const screen_json = @embedFile("../ui/ask_screen.json");

/// The most that wait at once; one more is refused with a line in the log.
pub const max_waiting: usize = 8;
const max_question_len = components.reactions.max_question_len;
const max_word_len: usize = 63;

/// What is asked.
pub const Given = struct {
    question: []const u8,
    /// The line it was made of, when it has values in it: with other numbers it is the same
    /// question.
    line: []const u8 = "",
    /// What it is called in the answer's event.
    name: []const u8 = "",
    title: []const u8 = "",
    yes: []const u8 = "",
    no: []const u8 = "",
    /// Yes has the focus when it comes up.
    starts_yes: bool = false,
    /// The game stands still while it is up. A screen's own question leaves that to the
    /// screen.
    pauses: bool = true,
};

/// Who asks, and is told the answer.
pub const Asker = union(enum) {
    /// A row of a widget, in a row of its list.
    widget: struct { instance: *const ui.Instance, entity: Entity, row: u32 },
    /// A row of something in the game.
    entity: Entity,
    /// The function a script gave, by the id of its listener.
    script: u32,
};

const Question = struct {
    asker: Asker,
    /// Which one it is, whatever its values are: `stampOf`.
    stamp: u64,
    starts_yes: bool,
    pauses: bool,
    name: Words(event_bus.max_name_len),
    question: Words(max_question_len),
    title: Words(max_word_len),
    yes: Words(max_word_len),
    no: Words(max_word_len),

    fn is(self: *const Question, asker: Asker, given: Given) bool {
        return std.meta.eql(self.asker, asker) and std.mem.eql(u8, self.name.get(), clipped(given.name, event_bus.max_name_len)) and
            self.stamp == stampOf(given);
    }

    fn stampOf(given: Given) u64 {
        return std.hash.Wyhash.hash(0, if (given.line.len != 0) given.line else given.question);
    }
};

fn Words(comptime room: usize) type {
    return struct {
        buffer: [room]u8 = undefined,
        len: u16 = 0,

        fn of(line: []const u8) @This() {
            var made: @This() = .{};
            const kept = clipped(line, room);
            @memcpy(made.buffer[0..kept.len], kept);
            made.len = @intCast(kept.len);
            return made;
        }

        fn get(self: *const @This()) []const u8 {
            return self.buffer[0..self.len];
        }
    };
}

/// As much of `line` as there is room for, whole letters.
fn clipped(line: []const u8, room: usize) []const u8 {
    if (line.len <= room) return line;
    var end = room;
    while (end > 0 and line[end] & 0xC0 == 0x80) end -= 1;
    return line[0..end];
}

pub const State = struct {
    waiting: [max_waiting]Question = undefined,
    count: usize = 0,
    /// The dialog is up with the first of them.
    is_up: bool = false,
    /// A question of the game's was refused in a match; once is enough to say so.
    has_refused: bool = false,

    /// The world they were asked in is gone.
    pub fn reset(self: *State) void {
        self.count = 0;
        self.is_up = false;
        self.has_refused = false;
    }

    fn first(self: *const State) ?*const Question {
        return if (self.count == 0) null else &self.waiting[0];
    }

    fn remove(self: *State, at: usize) void {
        std.mem.copyForwards(Question, self.waiting[at .. self.count - 1], self.waiting[at + 1 .. self.count]);
        self.count -= 1;
        if (at == 0) self.is_up = false;
    }
};

// ─── Asking ──────────────────────────────────────────────────────────────────

/// **Ask it**: it comes up at once, or when the ones before it are answered. The same
/// question of the same asker waits once. False when it was not taken.
pub fn ask(self: *Session, asker: Asker, given: Given) bool {
    if (self.resimulating) return false;
    const state = &self.screen_state.asks;
    if (std.mem.trim(u8, given.question, " \t\r\n").len == 0) {
        log.warn("ask: there is no question in it", .{});
        return false;
    }
    for (state.waiting[0..state.count]) |*waiting| if (waiting.is(asker, given)) return true;
    if (state.count == max_waiting) {
        log.warn("ask: {d} questions wait already; \"{s}\" is not asked", .{ max_waiting, given.question });
        return false;
    }
    state.waiting[state.count] = .{
        .asker = asker,
        .stamp = Question.stampOf(given),
        .starts_yes = given.starts_yes,
        .pauses = given.pauses and asker != .widget and controller_ops.matchPlayer(self) == null,
        .name = .of(given.name),
        .question = .of(given.question),
        .title = .of(given.title),
        .yes = .of(given.yes),
        .no = .of(given.no),
    };
    state.count += 1;
    return true;
}

/// **An `ask` row** (`components/reactions.zig`), of whatever screen or of the game.
pub fn askRow(ctx: *anyopaque, world: *World, source: Entity, row: u32, name: []const u8, question: []const u8) void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    if (world != &self.world) {
        for (self.screens.shown()) |instance| if (&instance.world == world) {
            // It is in the player's language, and its values are in it, where the row runs (`stack.zig`).
            _ = ask(self, .{ .widget = .{ .instance = instance, .entity = source, .row = row } }, .{ .question = question, .name = name });
            return;
        };
        return;
    }
    if (isInMatch(self, question)) return;
    var buffer: [max_question_len]u8 = undefined;
    _ = ask(self, .{ .entity = source }, .{ .question = filled(self, spoken(self, question), &buffer), .line = question, .name = name });
}

/// `line` with the game's values in it.
fn filled(self: *Session, line: []const u8, buffer: []u8) []const u8 {
    var names = ui.names.Names{ .sources = .{ .game = &self.world, .registry = &self.registry, .strings = &self.strings, .extra = gameflow_ops.bindingSource(self), .time = self.elapsed } };
    const scope = ui.words.Scope{ .outside = names.outside(), .strings = &self.strings };
    return ui.words.into(buffer, line, &scope);
}

/// Whether the game itself may not ask now: each machine of a match would ask its own
/// player, and go on with another answer.
fn isInMatch(self: *Session, question: []const u8) bool {
    if (controller_ops.matchPlayer(self) == null) return false;
    const state = &self.screen_state.asks;
    if (!state.has_refused) log.warn("ask: \"{s}\" is not asked: in a network match only a screen can ask, so put the row on a widget", .{question});
    state.has_refused = true;
    return true;
}

/// `@key` as the game's language says it.
fn spoken(self: *const Session, line: []const u8) []const u8 {
    return ui.strings.spoken(&self.strings, line);
}

// ─── The dialog ──────────────────────────────────────────────────────────────

/// What a screen called `ask` shows: `{ask.question}`, `{ask.title}`, `{ask.yes}`,
/// `{ask.no}`; null for any other name. Of a screen that is only measured, nobody asks.
pub fn wordsOf(self: *const Session, name: []const u8) ?[]const u8 {
    const question = self.screen_state.asks.first();
    if (std.mem.eql(u8, name, "question")) return if (question) |asked| asked.question.get() else "Are you sure?";
    if (std.mem.eql(u8, name, "title")) return if (question) |asked| asked.title.get() else "";
    if (std.mem.eql(u8, name, "yes")) return wordOf(self, if (question) |asked| asked.yes.get() else "", "ask.yes", "Yes");
    if (std.mem.eql(u8, name, "no")) return wordOf(self, if (question) |asked| asked.no.get() else "", "ask.no", "No");
    return null;
}

fn wordOf(self: *const Session, given: []const u8, key: []const u8, otherwise: []const u8) []const u8 {
    if (given.len != 0) return spoken(self, given);
    return self.strings.lookup(key) orelse otherwise;
}

/// Whether `name` is the engine's own dialog: the game has no screen called that.
pub fn isEngineScreen(self: *const Session, name: []const u8) bool {
    if (!std.mem.eql(u8, name, screen_name)) return false;
    var buffer: [components.screens_mod.max_path_len + 32]u8 = undefined;
    return screen_ops.screenPath(self, name, &buffer) == null;
}

/// The one that is up with a question of ours.
fn dialogOf(self: *Session) ?*ui.Instance {
    if (!self.screen_state.asks.is_up) return null;
    return self.screens.find(screen_name);
}

/// **Back is no, and does nothing else then.** True when it was that.
pub fn refuse(self: *Session) bool {
    if (self.resimulating) return false;
    const instance = dialogOf(self) orelse return false;
    if (self.screens.keys() != instance or !screen_ops.isBackOn(self, instance)) return false;
    answer(self, false);
    return true;
}

/// **After the screens had their hands**: an answer that was given goes to whoever asked,
/// and the next question comes up in the same frame.
pub fn settle(self: *Session) void {
    if (self.resimulating) return;
    const state = &self.screen_state.asks;
    if (state.is_up and self.screens.find(screen_name) == null) {
        // Somebody took the dialog down: that is no answer.
        state.remove(0);
    }
    if (dialogOf(self)) |instance| if (pressedIn(instance)) |is_yes| answer(self, is_yes);
    var index: usize = 0;
    while (index < state.count) {
        if (isThere(self, state.waiting[index].asker)) {
            index += 1;
            continue;
        }
        const was_up = index == 0 and state.is_up;
        state.remove(index);
        if (was_up) _ = screen_ops.hideOwn(self, screen_name);
    }
    if (state.is_up or state.count == 0) return;
    show(self) catch |err| {
        log.err("\"{s}\" is not asked: the dialog did not come up ({s})", .{ state.waiting[0].question.get(), @errorName(err) });
        state.remove(0);
    };
}

/// Which of the two was pressed this frame.
fn pressedIn(instance: *const ui.Instance) ?bool {
    for (instance.bus.queue.items) |event| {
        if (event.kind != .click) continue;
        const name = instance.world.getName(event.source) orelse continue;
        if (std.mem.eql(u8, name, "Yes")) return true;
        if (std.mem.eql(u8, name, "No")) return false;
    }
    return null;
}

fn isThere(self: *Session, asker: Asker) bool {
    return switch (asker) {
        .widget => |at| for (self.screens.shown()) |instance| {
            if (instance == at.instance) break instance.world.isAlive(at.entity);
        } else false,
        .entity => |entity| self.world.isAlive(entity),
        .script => |id| if (self.scripts) |scripts| scripts.waitsForAnswer(id) else false,
    };
}

fn answer(self: *Session, is_yes: bool) void {
    const state = &self.screen_state.asks;
    const asked = state.waiting[0];
    state.remove(0);
    _ = screen_ops.hideOwn(self, screen_name);
    var event = event_bus.Event{ .kind = if (is_yes) .yes else .no };
    event.setName(asked.name.get());
    switch (asked.asker) {
        .widget => |at| for (self.screens.shown()) |instance| {
            if (instance != at.instance) continue;
            event.source = at.entity;
            event.row = at.row;
            instance.bus.emitNextFrame(event);
        },
        .entity => |entity| {
            event.source = entity;
            self.bus.emitNextFrame(event);
        },
        .script => |id| if (self.scripts) |scripts| scripts.queueAnswer(id, is_yes),
    }
}

fn show(self: *Session) api.Error!void {
    const state = &self.screen_state.asks;
    if (self.screens.find(screen_name) == null) {
        if (isEngineScreen(self, screen_name)) try showOwn(self) else try screen_ops.showScreenNamed(self, screen_name, false);
    }
    const instance = self.screens.find(screen_name) orelse return error.NotFound;
    const asked = &state.waiting[0];
    state.is_up = true;
    // In a network match only a screen asks: one player is asked, and the others play on.
    instance.own = true;
    dress(self, instance);
    instance.pauses_world = instance.pauses_world or asked.pauses;
    // Over whatever asks, wherever that is.
    if (asked.asker == .widget) {
        const under = asked.asker.widget.instance;
        if (@backingInt(under.layer) > @backingInt(instance.layer)) instance.layer = under.layer;
        if (under.layer == instance.layer) instance.order = @max(instance.order, under.order +| 1);
    }
    if (asked.starts_yes) if (ui.layout.rootOf(&instance.world)) |root| {
        const screen = instance.world.getComponentMut(root, components.Screen) orelse return;
        components.ui_common.setString(&screen.focus, &screen.focus_len, "Yes");
    };
    self.screens.sort();
}

fn showOwn(self: *Session) api.Error!void {
    const instance = self.screens.push(screen_name, engine_path) catch |err| switch (err) {
        error.TooManyScreens => return error.InvalidField,
        error.OutOfMemory => return error.OutOfMemory,
    };
    errdefer _ = self.screens.remove(screen_name);
    try load(self, &instance.world);
    instance.adopt();
    self.event_log.recordFmt(.script_event, null, "", "{{\"event\":\"screen_shown\",\"screen\":\"{s}\"}}", .{screen_name});
    if (self.scripts) |scripts| scripts.queueScreenEvent(components.screen_mod.shown_event, screen_name);
}

/// A theme that says nothing of a `question` has an edge around the engine's own all the
/// same: it lies over other panels.
fn dress(self: *const Session, instance: *ui.Instance) void {
    if (!std.mem.eql(u8, instance.path(), engine_path) or self.theme.style("question") != null) return;
    const box = ui.bindings.findByName(&instance.world, "Box") orelse return;
    const panel = instance.world.getComponentMut(box, components.Panel) orelse return;
    panel.border = 2;
    components.ui_common.setString(&panel.border_color, &panel.border_color_len, "muted");
}

fn load(self: *Session, world: *World) api.Error!void {
    var diag = serialization.Diag{};
    serialization.worldFromJsonDiag(self.allocator, world, &self.registry, screen_json, &diag) catch |err| {
        log.err("the dialog of a question: {s}", .{if (diag.message().len > 0) diag.message() else @errorName(err)});
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidJson;
    };
}

/// **The engine's own in a world of its own, for measuring** (`zigame screen <p> layout
/// ask`).
pub fn openScratch(self: *Session) api.Error!*ui.Instance {
    const instance = try self.allocator.create(ui.Instance);
    errdefer self.allocator.destroy(instance);
    instance.* = .init(self.allocator);
    errdefer instance.deinit();
    instance.setName(screen_name);
    instance.setPath(engine_path);
    try load(self, &instance.world);
    instance.adopt();
    dress(self, instance);
    return instance;
}

// ─── Scripts ─────────────────────────────────────────────────────────────────

/// `zigame.ui.ask(question [, options], function(yes))`: `id` is the function's.
pub fn scriptAsk(ctx: *anyopaque, asked: *const ui_bindings.Asked, id: u32) ?u32 {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const scripts = self.scripts orelse return null;
    if (isInMatch(self, asked.question)) return null;
    var question: [max_question_len]u8 = undefined;
    var title: [max_word_len]u8 = undefined;
    const given = Given{
        .question = inWords(self, asked.question, &question),
        .line = asked.question,
        .title = inWords(self, asked.title, &title),
        .yes = asked.yes,
        .no = asked.no,
        .starts_yes = asked.starts_yes,
        .pauses = asked.pauses,
    };
    // A script that asks every frame until it is answered asks once.
    for (self.screen_state.asks.waiting[0..self.screen_state.asks.count]) |*waiting| {
        if (waiting.asker != .script or waiting.stamp != Question.stampOf(given)) continue;
        if (scripts.haveOneOwner(waiting.asker.script, id)) return waiting.asker.script;
    }
    return if (ask(self, .{ .script = id }, given)) id else null;
}

/// What a script says: the line its `@key` stands for has the game's values in it. Any
/// other words are as the script made them: a name in them may be what a player typed.
fn inWords(self: *Session, line: []const u8, buffer: []u8) []const u8 {
    const said = spoken(self, line);
    const key = ui.strings.keyOf(line) orelse return said;
    return if (self.strings.lookup(key) == null) said else filled(self, said, buffer);
}

test {
    _ = @import("question_ops_tests.zig");
}
