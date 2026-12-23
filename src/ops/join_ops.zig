//! **The join screen, in a running game** (docs/PROJECT_FORMAT.md → "The
//! join screen"): the session's end of `runtime/join.zig` — when the screen
//! comes up, drawing it with the game's own screens and theme, the
//! `players_joined` event when it goes (`join_cancelled` when Back left it
//! with nobody seated), and what a replay, a play test and a script do with
//! it.
//!
//! **When it comes up.** A game for two or more local players (`input.
//! local_players`, or `zigame.input.local_players(2)` from a title screen)
//! shows it as play begins, unless `input.join_screen` is false — but only
//! where people hold the controllers (`Session.local_people`: the editor's
//! preview, `zigame run`'s window, a packaged game, the browser) and only for
//! the person's own Play: a play test, a headless run and the agent's play
//! are dealt their seats as before, unless they ask for the screen
//! (`t.join_screen()`, the `controllers` op, `zigame.input.join()`). Never in a
//! network match. Whether it came up is recorded (`local_players.Recorded`),
//! so a replay shows it on the same frames whoever plays it back.
//!
//! **How it looks** is `ui/join_screen.json` beside the engine's code: a
//! screen like a game's own, in its own world, whose colours are theme roles —
//! so the game's `theme` styles it and nothing in the game has to change. A
//! game that wants its own lists a screen called `join` in its `Screens`; the
//! engine shows that one instead and fills the widgets it names as its own,
//! of any kind (`Seat1`…`Seat8` cards, `Seat1Name`… names, `Seat1Taken` and
//! `Seat1Empty` marks, `SeatsBottom`, `Hint`, `Leave`; `fill`).
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const harness = @import("../harness/harness.zig");
const join = @import("../runtime/join.zig");
const action_map = @import("../runtime/action_map.zig");
const button_names = @import("../runtime/button_names.zig");
const world_mod = @import("../ecs/world.zig");
const ui = @import("../ui/mod.zig");
const screen_ops = @import("screen_ops.zig");
const engine_screens = @import("engine_screens.zig");
const controller_ops = @import("controller_ops.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;
const World = world_mod.World;

/// The engine's screen, as every door names it (`get_screens`, a replay's
/// header, `zigame screen <p> layout join`). A game's own screen of that name
/// in its `Screens` list wins wherever a name is looked up.
pub const screen_name = "join";
/// The event a game hears when the screen goes (`zigame.on`, a reaction row's
/// `custom` event); its value is how many seats were taken.
pub const ended_event = "players_joined";
/// The event a game hears instead when Back left the screen with nobody
/// seated: it was dealt its seats as if the screen never came up, at the
/// project's own number of players, and goes back where it came from (its
/// title) if it listens.
pub const cancelled_event = "join_cancelled";
/// What the engine's screen is called where a file path would be (the lint, a
/// hot reload, which never matches it).
const engine_path = "zigame:join";
const engine_screen: engine_screens.Screen = .{ .name = screen_name, .path = engine_path, .json = @embedFile("../ui/join_screen.json") };

/// The words on it. Plain English like the rest of the engine's own text.
/// An empty seat says what takes it (`joinWords`), the buttons drawn: `Press
/// [A] or [Enter]`.
const empty_seat = "Press a button";
const hint_waiting = "Waiting for {d} more to join";
const hint_ready = "{s}: play";
const leave_line = "{s}: give your seat back";
/// The Leave line with nobody seated: Back leaves the screen.
const back_line = "{s}: back";
/// A game that bound nothing to `ui_join_start`: only a full table plays.
const hint_unbound = "Every seat taken: play";
/// Room for the pictures of what a person presses, and for a line with them.
const buttons_room = 160;
const line_room = 224;

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Whether this run puts the screen up on its own: people at the controls, the
/// person's own Play, two or more players, the game has not turned it off, no
/// network match, and people do not join as the game runs instead
/// (`input.drop_in`).
fn wanted(self: *const Session) bool {
    return self.controllers.people and self.input_map.join_screen and !self.controllers.dropsIn() and
        controller_ops.localPlayers(self) >= 2;
}

/// **Play begins** (Stopped to Playing): whether people hold the controllers
/// in this run, and the screen up if it wants it. `ops/play_ops.zig` calls it.
pub fn beginPlay(self: *Session) void {
    self.join_was_open = false;
    self.controllers.people = self.local_people and !self.agent_run;
    if (wanted(self)) open(self);
}

/// A script set how many play (`zigame.input.local_players(n)`): a game that
/// went from one player to two shows the screen then, as at Play.
pub fn playersChanged(self: *Session, before: u8) void {
    if (self.controllers.players == before or self.play_state == .stopped) return;
    if (wanted(self)) open(self);
}

/// Put the screen up now (every seat empty), whoever asked.
pub fn open(self: *Session) void {
    self.controllers.openJoin(self.input_map.join_minimum);
}

/// Stop: the next run starts from the seats dealt, not the ones picked.
pub fn runEnded(self: *Session) void {
    self.join_was_open = false;
    self.controllers.forgetJoin();
    self.controllers.people = false;
}

/// **At the start of a step**, after the controllers' own news: the screen up
/// while the table says so, its seats as they are, and the event the frame it
/// goes.
pub fn tick(self: *Session) void {
    const controllers = &self.controllers;
    // A match's players are its peers: nobody picks a seat here.
    if (controllers.joining and controller_ops.matchPlayer(self) != null) controllers.endJoinForMatch();
    if (controllers.joining) {
        const instance = self.screens.find(screen_name) orelse show(self) catch |err| blk: {
            log.err("the join screen did not come up ({s}); the seats are still picked by a press", .{@errorName(err)});
            break :blk null;
        };
        if (instance) |up| fill(up, controllers);
    } else if (self.join_was_open) {
        _ = screen_ops.hideScreenNamed(self, screen_name);
    }
    if (self.join_was_open and !controllers.joining) {
        // How many sat down: none when Back left it (the seats dealt after
        // are the project's, not anyone's choice).
        const seats: u8 = if (controllers.cancelled) 0 else controllers.taken();
        const name = if (controllers.cancelled) cancelled_event else ended_event;
        controllers.cancelled = false;
        var event = components.event_bus.Event{ .kind = .custom, .number = @floatFromInt(seats) };
        event.setName(name);
        // The start of a step, so "next" is this one (`Bus.beginFrame`).
        self.bus.emitNextFrame(event);
        self.event_log.recordFmt(.script_event, null, "", "{{\"event\":\"{s}\",\"seats\":{d},\"keyboard\":{d}}}", .{ name, seats, controllers.keyboard });
    }
    self.join_was_open = controllers.joining;
}

/// Whether `name` means the engine's screen in this scene: it is `join` and the
/// game lists no screen of its own by that name.
pub fn isEngineScreen(self: *Session, name: []const u8) bool {
    return std.mem.eql(u8, name, screen_name) and engine_screens.isOurs(self, name);
}

/// **Put the join screen up**: the game's own if its `Screens` list has one
/// called `join` (the engine fills the widgets it names as its own), else the
/// engine's, as `show_screen` does a game's.
pub fn show(self: *Session) api.Error!*ui.Instance {
    if (self.screens.find(screen_name)) |up| return up;
    if (!isEngineScreen(self, screen_name)) {
        try screen_ops.showScreenNamed(self, screen_name, false);
        const instance = self.screens.find(screen_name) orelse return error.NotFound;
        fill(instance, &self.controllers);
        return instance;
    }
    const instance = try engine_screens.put(self, engine_screen);
    fill(instance, &self.controllers);
    engine_screens.raise(self, instance);
    return instance;
}

/// **The engine's screen in a world of its own, for measuring**
/// (`zigame screen <p> layout join`); the caller closes it as any scratch
/// screen. It shows the seats as they are now.
pub fn openScratch(self: *Session) api.Error!*ui.Instance {
    const instance = try engine_screens.scratch(self, engine_screen);
    fill(instance, &self.controllers);
    return instance;
}

/// **The seats onto the screen**: a card for each player here, who holds it
/// or how to take it, and what Start does now. A game's own screen may make
/// these widgets of any kind (docs/UI.md -> "The join screen"): a card is shown
/// or hidden whatever it is, the words go into a `Text` or a `Button`'s label,
/// and `Seat1Taken` / `Seat1Empty` show while seat 1 is taken / free. A card's
/// border (`accent` taken, `muted` free) and a name's colour (`text` /
/// `muted`) change only while they hold one of those roles or none, so a
/// game's own colours stay.
fn fill(instance: *ui.Instance, controllers: *const Controllers) void {
    const world = &instance.world;
    var name_buffer: [32]u8 = undefined;
    var join_buffer: [line_room]u8 = undefined;
    const press_line = joinWords(controllers, &join_buffer);
    for (1..@as(usize, action_map.max_local_players) + 1) |seat| {
        const here = seat <= controllers.players;
        const holder = if (here) controllers.holder(@intCast(seat)) else null;
        if (findSeatWidget(world, &name_buffer, seat, "")) |card| {
            setShown(world, card, here);
            if (here) if (world.getComponentMut(card, components.Panel)) |panel| {
                recolor(&panel.border_color, &panel.border_color_len, if (holder != null) "accent" else "muted", &.{ "", "accent", "muted" });
            };
        }
        if (findSeatWidget(world, &name_buffer, seat, "Taken")) |mark| setShown(world, mark, holder != null);
        if (findSeatWidget(world, &name_buffer, seat, "Empty")) |mark| setShown(world, mark, here and holder == null);
        if (!here) continue;
        const label = findSeatWidget(world, &name_buffer, seat, "Name") orelse continue;
        setWords(world, label, if (holder) |found| found.name else press_line);
        const role = if (holder != null) "text" else "muted";
        const roles = &[_][]const u8{ "", "text", "muted" };
        if (world.getComponentMut(label, components.Text)) |text| recolor(&text.color, &text.color_len, role, roles);
        if (world.getComponentMut(label, components.Button)) |button| recolor(&button.text_color, &button.text_color_len, role, roles);
    }
    if (findEntity(world, "SeatsBottom")) |row| setShown(world, row, controllers.players > 4);
    var keys_buffer: [buttons_room]u8 = undefined;
    var line_buffer: [line_room]u8 = undefined;
    if (findEntity(world, "Hint")) |hint| {
        const taken = controllers.taken();
        const line = if (taken < controllers.minimum)
            std.fmt.bufPrint(&line_buffer, hint_waiting, .{controllers.minimum - taken}) catch ""
        else if (pressedWith(controllers, join.start_action, &keys_buffer)) |keys|
            std.fmt.bufPrint(&line_buffer, hint_ready, .{keys}) catch ""
        else
            hint_unbound;
        setWords(world, hint, line);
    }
    if (findEntity(world, "Leave")) |leave| {
        const keys = pressedWith(controllers, join.leave_action, &keys_buffer);
        const line = if (keys) |bound| (if (controllers.taken() == 0)
            std.fmt.bufPrint(&line_buffer, back_line, .{bound})
        else
            std.fmt.bufPrint(&line_buffer, leave_line, .{bound})) catch "" else "";
        setWords(world, leave, line);
    }
}

const Controllers = @import("../runtime/local_players.zig").Controllers;

/// **What takes a seat**, as an empty seat says it: a controller's button for
/// one of the game's join actions, then the keyboard's key, or with the
/// keyboard split each hand's own (`Press [A] or [Enter]`, `Press [A], [F] or
/// [J]`).
fn joinWords(controllers: *const Controllers, buffer: []u8) []const u8 {
    const map = controllers.bindings;
    var pressed: Pressed = .{};
    var name_buffer: [action_map.max_name_len * 2]u8 = undefined;
    const hands = if (controllers.split) @min(map.hand_count, action_map.max_hands) else 0;
    // The button: the first a join action binds, its own or a hand's
    // (`p1_light` on X).
    button: for (0..map.joinActionCount()) |index| {
        const name = map.joinAction(index);
        if (firstBound(map, name, .button)) |found| {
            pressed.addButton(controllers, found);
            break :button;
        }
        for (0..hands) |hand| {
            const prefixed = std.fmt.bufPrint(&name_buffer, "{s}{s}", .{ map.handPrefix(hand), name }) catch continue;
            if (firstBound(map, prefixed, .button)) |found| {
                pressed.addButton(controllers, found);
                break :button;
            }
        }
    }
    // A key whose hand (or the whole keyboard) holds a seat takes no
    // second one, so an empty seat stops offering it.
    if (controllers.split) {
        for (0..hands) |hand| {
            if (controllers.hands[hand] == 0) pressed.add(map.handJoinKey(hand) orelse continue, .keyboard);
        }
    } else if (controllers.keyboard == 0) {
        for (0..map.joinActionCount()) |index| {
            pressed.add(firstBound(map, map.joinAction(index), .key) orelse continue, .keyboard);
            break;
        }
    }
    if (pressed.count == 0) return empty_seat;
    var writer: std.Io.Writer = .fixed(buffer);
    writer.writeAll("Press ") catch return empty_seat;
    pressed.write(&writer) catch return empty_seat;
    return writer.buffered();
}

/// What a person may press, as pictures (`ui/button_run.zig`): no picture
/// twice.
const Pressed = struct {
    looks: [2 + action_map.max_hands + makers]button_names.Look = undefined,
    count: usize = 0,

    /// How many makes of controller can differ in one button.
    const makers = 4;

    fn add(self: *Pressed, name: []const u8, family: button_names.Family) void {
        const look = button_names.lookOf(name, false, family, .{});
        for (self.looks[0..self.count]) |have| {
            if (have.shape == look.shape and have.mark == look.mark and std.mem.eql(u8, have.legend, look.legend)) return;
        }
        if (self.count == self.looks.len) return;
        self.looks[self.count] = look;
        self.count += 1;
    }

    /// A controller's button as it is printed on every controller here (`A`
    /// beside a cross with two makes); as Xbox's while there is none.
    fn addButton(self: *Pressed, controllers: *const Controllers, name: []const u8) void {
        const before = self.count;
        for (controllers.slice()) |*row| {
            if (row.connected) self.add(name, button_names.familyOfName(row.name()));
        }
        if (self.count == before) self.add(name, .xbox);
    }

    /// `[A], [F] or [J]`.
    fn write(self: *const Pressed, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.looks[0..self.count], 0..) |look, index| {
            try writer.writeAll(if (index == 0) "" else if (index + 1 == self.count) " or " else ", ");
            try ui.button_run.write(writer, look);
        }
    }
};

/// The first `source` binding of `action` (the game's, else the engine's), by
/// its bound name.
fn firstBound(map: *const action_map.ActionMap, action: []const u8, source: action_map.Source) ?[]const u8 {
    const found = map.find(action) orelse action_map.builtin_map.find(action) orelse return null;
    for (found.slice()) |*binding| {
        if (binding.sign > 0 and binding.source == source and !binding.isChord()) return binding.getName();
    }
    return null;
}

/// `Seat{seat}{suffix}`, the widget of that name on the screen, if any.
fn findSeatWidget(world: *const World, buffer: []u8, seat: usize, suffix: []const u8) ?api.Entity {
    const name = std.fmt.bufPrint(buffer, "Seat{d}{s}", .{ seat, suffix }) catch return null;
    return findEntity(world, name);
}

const setShown = engine_screens.setShown;
const setWords = engine_screens.setWords;
const findEntity = engine_screens.find;

/// `role` into a colour field that holds one of `ours` (the roles the
/// engine's screen writes); any other colour is the game's and stays.
fn recolor(buffer: []u8, length: *u8, role: []const u8, ours: []const []const u8) void {
    const now = buffer[0..length.*];
    for (ours) |mine| {
        if (std.mem.eql(u8, now, mine)) return setString(buffer, length, role);
    }
}

/// **What a person presses for `action`**, drawn, from the game's own map (a
/// rebinding shows): its first controller button and its first key (`[Start]
/// or [Enter]`), else its first mouse button; null when the game left it
/// nothing.
fn pressedWith(controllers: *const Controllers, action: []const u8, buffer: []u8) ?[]const u8 {
    const map = controllers.bindings;
    var pressed: Pressed = .{};
    if (firstBound(map, action, .button)) |button| pressed.addButton(controllers, button);
    if (firstBound(map, action, .key)) |key| pressed.add(key, .keyboard);
    if (pressed.count == 0) pressed.add(firstBound(map, action, .mouse) orelse return null, .keyboard);
    var writer: std.Io.Writer = .fixed(buffer);
    pressed.write(&writer) catch return null;
    return writer.buffered();
}

fn setString(buffer: []u8, length: *u8, text: []const u8) void {
    if (std.mem.eql(u8, buffer[0..length.*], text)) return;
    components.ui_common.setString(buffer, length, text);
}

// ─── Replays and play tests (`harness.input.Kind.join`) ─────────────────────

/// A `join` row: `hold` puts the screen up, `release` takes it down, `press` is
/// device `value` (0 the keyboard) pressing `name` on it.
pub fn submit(self: *Session, request: harness.input.Request) harness.input.Error!void {
    // `people`: whether people held the controllers in the recorded run.
    if (std.mem.eql(u8, request.name, join.people_row) and request.phase != .press) {
        self.controllers.people = request.phase == .hold;
        return;
    }
    switch (request.phase) {
        .hold => {
            // `t.join_screen` says it as a sentence (`harness/test_runner.zig`).
            if (controller_ops.localPlayers(self) < 2) return error.UnknownInput;
            self.controllers.openJoin(if (request.value >= 1) @intFromFloat(@min(request.value, action_map.max_local_players)) else self.input_map.join_minimum);
        },
        .release => self.controllers.endJoin(),
        .press => {
            const device = std.math.lossyCast(usize, request.value);
            if (request.value < 0 or !self.controllers.pressJoin(device, request.name)) return error.UnknownInput;
        },
    }
}

// ─── What a script asks (`zigame.input.*`) ──────────────────────────────────

/// `zigame.input.join()`: put the screen up now. False in a match or with one
/// player. A script's ask, so it is the same in every host.
pub fn scriptJoin(ctx: *anyopaque) bool {
    return ask(from(ctx));
}

/// Put the screen up if it can be: two or more players here and no match.
pub fn ask(self: *Session) bool {
    if (controller_ops.matchPlayer(self) != null or self.controllers.players < 2) return false;
    open(self);
    return true;
}

/// `zigame.input.joining()`.
pub fn scriptJoining(ctx: *anyopaque) bool {
    const self = from(ctx);
    return controller_ops.matchPlayer(self) == null and self.controllers.joining;
}

/// Who holds seat `player`, for `zigame.input.seats()`.
pub fn scriptSeat(ctx: *anyopaque, player: u8) ?join.Holder {
    const self = from(ctx);
    if (controller_ops.matchPlayer(self) != null) return null;
    return self.controllers.holder(player);
}

test {
    _ = @import("join_ops_tests.zig");
}
