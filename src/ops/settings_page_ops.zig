//! **The settings page in a running game** (docs/CONTROLS.md → "The controls
//! page"): the session's end of `ui/settings_page.zig`. It says how things are
//! (the player's map, their options, what is printed on their controller), does
//! what a press asks for through `player_ops`, and holds the two things a page
//! can be in the middle of: waiting for the next key, and asking what becomes
//! of a key another control has.
//!
//! The engine's own two screens are here too, `controls` and `accessibility`:
//! one file (`ui/settings_screen.json`) with other pages on it. A game shows
//! one by its name, with nothing in its `Screens` list; one it does list by
//! that name is its own and wins.
//!
//! Everything a page does is input of the game's own frames, so a recording
//! plays it again: the raw keys are in it, and what the player had changed when
//! it began is in its header.
const std = @import("std");
const Allocator = std.mem.Allocator;
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const action_map = @import("../runtime/action_map.zig");
const button_names = @import("../runtime/button_names.zig");
const control_listen = @import("../runtime/control_listen.zig");
const control_rows = @import("../runtime/control_rows.zig");
const player_settings = @import("../runtime/player_settings.zig");
const scripting = @import("../scripting/scripting.zig");
const ui = @import("../ui/mod.zig");
const controller_ops = @import("controller_ops.zig");
const device_ops = @import("device_ops.zig");
const engine_screens = @import("engine_screens.zig");
const input_ops = @import("input_ops.zig");
const player_ops = @import("player_ops.zig");
const screen_ops = @import("screen_ops.zig");
const letters = @import("../util/letters.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;
const Binding = action_map.Binding;
const Device = player_settings.Device;
const Page = components.settings_page_mod.Page;
const page = ui.settings_page;

/// The engine's two screens, by the names a game shows them.
pub const controls_name = "controls";
pub const accessibility_name = "accessibility";

const Ready = struct { screen: engine_screens.Screen, pages: []const u8, title: []const u8, key: []const u8 };
const file = @embedFile("../ui/settings_screen.json");
const ready = [_]Ready{
    .{ .screen = .{ .name = controls_name, .path = "zigame:controls", .json = file }, .pages = "keyboard,controller,looking,touch", .title = "Controls", .key = "settings.controls" },
    .{ .screen = .{ .name = accessibility_name, .path = "zigame:accessibility", .json = file }, .pages = "timing,seeing,hearing", .title = "Accessibility", .key = "settings.accessibility" },
};

/// The widest the engine's own page is, pixels at 1080p, and the share of a
/// narrow window it takes at most.
const page_width: f32 = 1200;
const page_share: f32 = 0.88;
/// What stands above and below it in the engine's file: the title, the gap and
/// the edges. And the fewest rows anybody can find something in.
const page_surround: f32 = 89 + 24 + 2 * 32;
const fewest_rows: f32 = 3;
/// How many lines one notch of the wheel moves the list.
const wheel_lines: f32 = 2;

/// Which input of which control, and whose.
const Place = struct { player: u8, device: Device, row: u16, slot: u8, line: u16 };

/// What the front screen's page is in the middle of.
const Talk = union(enum) {
    none,
    listening: struct { place: Place, wait: control_listen.Listen },
    asking: struct { place: Place, input: Binding, clash: control_rows.Clash },
};

/// One per `Session`.
pub const State = struct {
    talk: Talk = .none,
    /// What just happened, shown until the focus moves from there.
    notice: [ui.bindings.max_line]u8 = @splat(0),
    notice_len: u8 = 0,
    notice_at: page.Entity = page.null_entity,
    /// The page's own Back button was pressed.
    closing: bool = false,
    /// Whether anybody can touch this screen: the host knows. It is what the
    /// touch page is there for.
    touch: bool = false,
};

// ─── The engine's screens ──────────────────────────────────────────────────

fn readyNamed(name: []const u8) ?*const Ready {
    for (&ready) |*row| if (std.mem.eql(u8, row.screen.name, name)) return row;
    return null;
}

/// Whether `name` means one of the engine's own in this scene.
pub fn isEngineScreen(self: *Session, name: []const u8) bool {
    return readyNamed(name) != null and engine_screens.isOurs(self, name);
}

/// **Put one up**, as `show_screen` does a game's.
pub fn show(self: *Session, name: []const u8) api.Error!void {
    const which = readyNamed(name) orelse return error.NotFound;
    const instance = try engine_screens.put(self, which.screen);
    // Whoever showed it: nobody else's settings are on it.
    instance.own = true;
    dress(self, instance, which);
    refresh(self, instance);
    engine_screens.raise(self, instance);
}

/// One in a world of its own, for measuring; the caller closes it.
pub fn openScratch(self: *Session, name: []const u8) api.Error!*ui.Instance {
    const which = readyNamed(name) orelse return error.NotFound;
    const instance = try engine_screens.scratch(self, which.screen);
    dress(self, instance, which);
    refresh(self, instance);
    return instance;
}

/// The one file as this screen: its pages and its title.
fn dress(self: *Session, instance: *ui.Instance, which: *const Ready) void {
    const world = &instance.world;
    for (world.entitiesWith(components.Text)) |entity| {
        if (world.getComponentMut(entity, components.Text)) |text| text.setText(player_ops.words(self).say(which.key, which.title));
    }
    const entity = page.find(world) orelse return;
    const widget = world.getComponentMut(entity, components.SettingsPage) orelse return;
    components.ui_common.setString(&widget.pages, &widget.pages_len, which.pages);
}

/// **No wider than the window and as many rows as it has room for**, in the
/// page's own pixels: the engine's own page on a phone held upright, and with
/// everything `larger`. False when that leaves too few rows to find anything
/// in, or makes a narrow page of a wide one, whose letters are smaller again.
/// A game's page is where the game put it.
pub fn fit(instance: *ui.Instance, theme: *const ui.Theme, wide: f32, tall: f32, larger: f32) bool {
    for (&ready) |*row| {
        if (!std.mem.eql(u8, row.screen.path, instance.path())) continue;
        const entity = page.find(&instance.world) orelse return true;
        const widget = instance.world.getComponentMut(entity, components.SettingsPage) orelse return true;
        widget.size[0] = @min(page_width, page_share * wide);
        const each = (if (widget.row_height > 0) widget.row_height else theme.button_height) + widget.gap;
        const room = @max((tall - page_surround + widget.gap) / @max(each, 1), 0);
        const others: f32 = @floatFromInt(widget.rowSpan() - widget.inView());
        const most: f32 = @floatFromInt(components.settings_page_mod.max_rows);
        const rows = std.math.clamp(@floor(room - others), 0, most);
        page.fitRows(&instance.world, widget, @intFromFloat(rows));
        page.fitWidths(&instance.world, widget, theme);
        const narrowed = page.isNarrow(widget.size[0]) and !page.isNarrow(@min(page_width, page_share * wide * larger));
        return rows >= fewest_rows and !narrowed;
    }
    return true;
}

// ─── A frame of it ─────────────────────────────────────────────────────────

/// Whether the front screen is a settings page.
fn frontPage(self: *Session) ?*ui.Instance {
    const front = self.screens.front() orelse return null;
    return if (page.find(&front.world) != null) front else null;
}

/// **Whether every key belongs to the page right now**, this one or a script's
/// own: it waits for one. The menu, the pause key and the focus get none of
/// them.
pub fn isListening(self: *Session) bool {
    if (player_ops.scriptListens(self)) return true;
    const state = &self.settings_page;
    if (state.talk == .none) return false;
    if (frontPage(self) == null) {
        state.talk = .none;
        return false;
    }
    return state.talk == .listening;
}

/// Make a shown screen's page into widgets, and put what is so now into them.
pub fn refresh(self: *Session, instance: *ui.Instance) void {
    const world = &instance.world;
    const entity = page.find(world) orelse return;
    if (page.needsBuild(world)) page.build(world) catch |err| {
        return log.warn("settings page not shown ({s})", .{@errorName(err)});
    };
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const facts = factsOf(self, arena.allocator(), instance, entity) catch return;
    page.fill(arena.allocator(), world, entity, &facts, &instance.focus) catch return;
    if (!instance.focus_seeded) instance.focus_seeded = instance.focus != page.null_entity;
    // What was said is about where the focus is now.
    const state = &self.settings_page;
    if (state.notice_at == page.null_entity and self.screens.front() == instance) state.notice_at = instance.focus;
}

/// The page's own `focus` rows run when the focus went from one of its buttons
/// to another, as its `click` rows do when one is pressed: a menu's sounds.
/// Said between a frame's begin and its drain, or nobody hears it.
fn tellFocus(instance: *ui.Instance, entity: page.Entity) void {
    const widget = instance.world.getComponentMut(entity, components.SettingsPage) orelse return;
    const before = widget.focused;
    widget.focused = instance.focus;
    if (before == instance.focus or !page.isOurs(widget, before) or !page.isOurs(widget, instance.focus)) return;
    instance.bus.emitAbout(.focus, entity, page.null_entity, 0);
}

fn factsOf(self: *Session, arena: Allocator, instance: *const ui.Instance, entity: page.Entity) error{OutOfMemory}!page.Facts {
    const widget = instance.world.getComponent(entity, components.SettingsPage).?;
    const players = controller_ops.localPlayers(self);
    // A page of a player's own is theirs; the keyboard's is whoever holds it.
    const who: u8 = if (widget.player != 0)
        widget.player
    else if (widget.who != 0 and widget.who <= players)
        widget.who
    else if (players > 1 and self.controllers.keyboard >= 1 and self.controllers.keyboard <= players) self.controllers.keyboard else 1;
    // A change since the last step is not in the maps yet.
    if (!self.input_rows.known) input_ops.lendRows(self);
    const front = self.screens.front() == instance;
    const state = &self.settings_page;
    if (front and state.notice_at != page.null_entity and instance.focus != state.notice_at) state.notice_len = 0;
    const rows = try control_rows.build(arena, &self.input_map);
    return .{
        .map = &self.input_map,
        .theirs = player_ops.wholeMapOf(self, who),
        .hand = player_ops.handOf(self, who),
        .near = if (player_ops.handOf(self, who) != null) player_ops.mapOf(self, who) else null,
        .rows = rows,
        .settings = player_ops.of(self, who),
        .machine = player_ops.machine(self),
        .words = player_ops.words(self),
        .theme = &self.theme,
        .players = players,
        .who = who,
        .pad = device_ops.padFamily(self, who),
        .on_pad = device_ops.onPad(self, who),
        .touch = state.touch,
        .subtitled = self.subtitles.isUsed(),
        .talk = if (front) try sayTalk(self, arena, rows) else .none,
        .notice = if (front) state.notice[0..state.notice_len] else "",
    };
}

fn sayTalk(self: *Session, arena: Allocator, rows: []const control_rows.Row) error{OutOfMemory}!page.Talk {
    switch (self.settings_page.talk) {
        .none => return .none,
        .listening => |*wait| return .{ .listening = .{ .line = wait.place.line, .slot = wait.place.slot, .seconds = wait.wait.secondsLeft() } },
        .asking => |*question| {
            const buffer = try arena.alloc(u8, 96);
            return .{ .asking = .{
                .line = question.place.line,
                .slot = question.place.slot,
                .input = question.input,
                .owner = player_ops.ownerName(self, rows, question.clash, buffer),
                .can_swap = question.clash.canSwap(),
            } };
        },
    }
}

/// A frame of the menu's input with a page listening: none of it but where the
/// pointer is.
pub fn swallow(self: *Session, input: ui.stack.Input) ui.stack.Input {
    return if (isListening(self)) .{ .pointer = input.pointer } else input;
}

/// **A frame of the front screen's input, before the focus walk.** What the
/// page takes is taken out of `frame`.
pub fn takeInput(self: *Session, instance: *ui.Instance, nodes: []const ui.layout.Node, frame: *ui.stack.Input) void {
    const world = &instance.world;
    const entity = page.find(world) orelse return;
    tellFocus(instance, entity);
    if (self.settings_page.talk == .listening) return hear(self);
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const facts = factsOf(self, arena.allocator(), instance, entity) catch return;
    const pressing = frame.accept or frame.click;
    const asked = page.input(arena.allocator(), world, entity, &facts, nodes, &instance.focus, frame, extraOf(self)) catch return;
    // A press it took for itself is a press of the page.
    if (pressing and !frame.accept and !frame.click) instance.bus.emitAbout(.click, entity, page.null_entity, 0);
    const action = asked orelse return;
    const before = self.players.revision;
    perform(self, instance, entity, &facts, action) catch |err| log.warn("settings page: {s}", .{@errorName(err)});
    sayUnkept(self, before);
}

/// A change since `revision` that is not in the file is there until the game
/// ends, and the player is told, unless the page has something else to say.
fn sayUnkept(self: *Session, revision: u32) void {
    if (self.players.revision == revision or self.players.unwritten == null or self.settings_page.notice_len != 0) return;
    notice(self, "{s}", .{player_ops.words(self).say("settings.not_saved", "Not saved: the file cannot be written")});
}

/// What a page reads beside a menu's own six actions: raw keys and buttons,
/// since they are nobody's to change.
fn extraOf(self: *Session) page.Extra {
    var extra: page.Extra = .{};
    const menu = screen_ops.MenuInput.of(self);
    const raw = controller_ops.matchPlayer(self) != null;
    for (if (raw) 1 else menu.first..@as(usize, if (raw) 1 else menu.last) + 1) |slot| {
        const snapshot = self.playerInput(@intCast(slot)) orelse continue;
        if (snapshot.pressed("rightshoulder") or snapshot.pressed("PageDown")) extra.turn = 1;
        // A left hand alone presses with that shoulder.
        const alone = if (player_ops.handOf(self, @intCast(slot))) |plan| plan.hand == .left else false;
        if (!alone and snapshot.pressed("leftshoulder") or snapshot.pressed("PageUp")) extra.turn = -1;
        if (snapshot.pressed("west") or snapshot.pressed("Delete")) extra.clear = true;
        const wheel = snapshot.axis("MouseWheel");
        if (wheel != 0) extra.scroll = @intFromFloat(std.math.clamp(@round(-wheel * wheel_lines), -20, 20));
    }
    return extra;
}

/// **The page's own Back, or a menu's**: the front screen goes when it is a
/// page, to whatever is behind it, a menu or the game.
pub fn goBack(self: *Session, pressed: bool) bool {
    const asked = self.settings_page.closing;
    self.settings_page.closing = false;
    if (!pressed and !asked) return false;
    const front = frontPage(self) orelse return false;
    // A page on the scene's own pause screen goes the way that one goes.
    var name: [ui.stack.max_name_len + 1]u8 = undefined;
    const length = front.name().len;
    @memcpy(name[0..length], front.name());
    self.settings_page.talk = .none;
    return screen_ops.hideScreenNamed(self, name[0..length]);
}

// ─── What a press asks for ─────────────────────────────────────────────────

fn perform(self: *Session, instance: *ui.Instance, entity: page.Entity, facts: *const page.Facts, action: page.Action) error{OutOfMemory}!void {
    const widget = instance.world.getComponentMut(entity, components.SettingsPage) orelse return;
    const who = facts.who;
    switch (action) {
        .turn => |by| page.turn(widget, facts, by, &instance.focus),
        .open => |other| page.open(widget, other, instance.focus),
        .player => |by| {
            const count: i32 = facts.players;
            widget.who = @intCast(@mod(@as(i32, who) - 1 + by, count) + 1);
        },
        .listen => |at| {
            const device = page.deviceOf(widget.page) orelse return;
            self.settings_page.talk = .{ .listening = .{
                .place = .{ .player = who, .device = device, .row = at.row, .slot = at.slot, .line = widget.line },
                .wait = .{ .device = device },
            } };
        },
        .clear => |at| {
            const device = page.deviceOf(widget.page) orelse return;
            try player_ops.assign(self, who, facts.rows, at.row, device, at.slot, null, .both);
        },
        .step => |step| player_ops.setOption(self, who, step.option, page.valueStepped(step.option, page.valueOf(facts, step.option), step.direction)),
        .set => |set| player_ops.setOption(self, who, set.option, page.valueAt(set.option, set.share)),
        .once => |row| try player_ops.setOnce(self, who, &facts.rows[row], !page.isOnce(facts, &facts.rows[row])),
        .reset => resetPage(self, who, widget.page),
        .back => self.settings_page.closing = true,
        .answer => |way| try settle(self, facts, way),
    }
}

/// The open page as the game has it.
fn resetPage(self: *Session, who: u8, which: Page) void {
    if (page.deviceOf(which)) |device| player_ops.reset(self, who, .{ .controls = device });
    if (page.groupOf(which)) |group| player_ops.reset(self, who, .{ .options = group });
}

/// One frame of waiting for a key.
fn hear(self: *Session) void {
    const state = &self.settings_page;
    const wait = &state.talk.listening;
    const snapshot = self.playerInput(player_ops.rawSlot(self, wait.place.player, wait.place.device)) orelse return;
    const binding = switch (wait.wait.step(snapshot)) {
        .waiting => return,
        .cancelled => {
            state.talk = .none;
            return;
        },
        .heard => |binding| player_ops.meantBy(self, wait.place.player, &binding),
    };
    const place = wait.place;
    state.talk = .none;
    const before = self.players.revision;
    give(self, place, binding) catch |err| log.warn("settings page: {s}", .{@errorName(err)});
    sayUnkept(self, before);
}

/// An input was pressed for a control: it gets it, or the page says why not,
/// or asks what becomes of whoever has it.
fn give(self: *Session, place: Place, binding: Binding) error{OutOfMemory}!void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const rows = try control_rows.build(arena.allocator(), &self.input_map);
    if (place.row >= rows.len) return;
    const words = player_ops.words(self);
    if (control_rows.refusal(&self.input_map, &rows[place.row], &binding)) |why| {
        const family: button_names.Family = if (place.device == .pad) device_ops.padFamily(self, place.player) else .keyboard;
        var line: [96]u8 = undefined;
        var pictures: std.Io.Writer = .fixed(&line);
        const pressed = if (player_ops.handOf(self, place.player)) |plan| plan.imageOf(&binding).binding else binding;
        ui.button_run.writeBinding(&pictures, &pressed, family, words) catch {};
        return notice(self, "{s} {s}", .{ pictures.buffered(), words.sayOf("settings.refused_", @tagName(why), "", player_ops.sayRefusal(why)) });
    }
    const theirs = player_ops.wholeMapOf(self, place.player);
    if (control_rows.clashOf(&self.input_map, theirs, rows, place.row, place.device, &binding)) |clash| {
        self.settings_page.talk = .{ .asking = .{ .place = place, .input = binding, .clash = clash } };
        return;
    }
    try player_ops.assign(self, place.player, rows, place.row, place.device, place.slot, binding, .both);
}

/// The player answered: swap, take, both, or nothing after all.
fn settle(self: *Session, facts: *const page.Facts, answer: ?control_rows.Way) error{OutOfMemory}!void {
    const question = switch (self.settings_page.talk) {
        .asking => |question| question,
        else => return,
    };
    self.settings_page.talk = .none;
    const way = answer orelse return;
    const place = question.place;
    if (place.row >= facts.rows.len) return;
    try player_ops.assign(self, place.player, facts.rows, place.row, place.device, place.slot, question.input, way);
    // Somebody who goes without should not find out in the middle of a fight.
    const loser = question.clash.row orelse return;
    input_ops.lendRows(self);
    if (control_rows.inputs(player_ops.wholeMapOf(self, place.player), &facts.rows[loser], place.device).count != 0) return;
    var label: [96]u8 = undefined;
    notice(self, "{s}: {s}", .{
        control_rows.labelOf(&self.input_map, &facts.rows[loser], facts.words, &label),
        facts.words.say("settings.nothing_left", "nothing does it now"),
    });
}

/// Said under the list until the focus moves on.
fn notice(self: *Session, comptime what: []const u8, detail: anytype) void {
    const state = &self.settings_page;
    var writer: std.Io.Writer = .fixed(&state.notice);
    writer.print(what, detail) catch {};
    state.notice_len = @intCast(letters.whole(writer.buffered(), state.notice.len).len);
    state.notice_at = page.null_entity;
}

test {
    _ = @import("settings_page_ops_tests.zig");
}
