//! **The player's own controls and options, in a session** (docs/CONTROLS.md →
//! "The player's own settings"): the file beside the saves, the input map each
//! player here plays with, and the one op behind the settings page, `zigame
//! player`, the `player_settings` tool and `zigame.player`.
//!
//! **Whose settings count.** The person's file is read and written only where a
//! person plays (`isPersons`): the editor's own Play, `zigame run`, a packaged
//! game, the browser. The agent's play, a play test, a replay and a headless
//! run have settings of their own that start empty and are forgotten, so a
//! changed key or a larger text never makes a test pass on one machine and
//! fail on the next. The op says which it changed (`PlayerSettings.kept`).
//!
//! **How a changed key reaches the game.** `refreshMaps` makes one
//! `ActionMap` for each player here who changed something, the project's
//! actions in the project's order with other inputs behind them, and
//! `input_ops` turns that player's buttons into actions through it. Whatever
//! comes after (scripts, the network's frames, a replay) reads actions, and so
//! is the same for everybody.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const button_names = @import("../runtime/button_names.zig");
const controller_ops = @import("controller_ops.zig");
const device_ops = @import("device_ops.zig");
const harness = @import("../harness/harness.zig");
const input_ops = @import("input_ops.zig");
const scripting = @import("../scripting/scripting.zig");
const action_context = @import("../runtime/action_context.zig");
const action_map = @import("../runtime/action_map.zig");
const action_memory = @import("../runtime/action_memory.zig");
const action_shape = @import("../runtime/action_shape.zig");
const color_vision = @import("../runtime/color_vision.zig");
const control_listen = @import("../runtime/control_listen.zig");
const control_rows = @import("../runtime/control_rows.zig");
const one_hand = @import("../runtime/one_hand.zig");
const player_options = @import("../runtime/player_options.zig");
const player_settings = @import("../runtime/player_settings.zig");
const read_aloud_ops = @import("read_aloud_ops.zig");
const save_ops = @import("save_ops.zig");
const staged_file = @import("../util/staged_file.zig");
const touch_layout = @import("../project/touch_layout.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Allocator = std.mem.Allocator;
const ActionMap = action_map.ActionMap;
const Binding = action_map.Binding;
const Book = player_settings.Book;
const Device = player_settings.Device;
const Option = player_options.Option;
const Player = player_settings.Player;
const Session = ops_mod.Session;

const max_players = player_settings.max_players;

/// What a session keeps about its players' settings.
pub const State = struct {
    /// The person's own, as the file has them.
    book: Book = .{},
    /// The settings of a run that is nobody's own: a test's, the agent's.
    trial: Book = .{},
    /// The file was read (or there was none).
    loaded: bool = false,
    /// Why the last change is not in the file; null when it is. It holds until
    /// the game ends.
    unwritten: ?anyerror = null,
    /// A play test or a replay runs: `trial` counts, whoever started it.
    scratch: bool = false,
    /// Somebody watches that replay in a window: what is only to be seen, heard
    /// and felt goes by `book` (`onlooker`).
    watched: bool = false,
    /// Each player's own map where `active` says they have one. A map stays
    /// where it is once it was needed, so what borrows it (an injector, the
    /// controllers) never holds a pointer to nothing.
    maps: [max_players]?*ActionMap = @splat(null),
    active: [max_players]bool = @splat(false),
    /// The same for a player with one hand, a map for each layer
    /// (`runtime/one_hand.zig`), and what is where in them; null for two hands.
    layers: [max_players][2]?*ActionMap = @splat(@splat(null)),
    hands: [max_players]?one_hand.Plan = @splat(null),
    /// Whose stick is pressed, and which layer it turned to.
    sticks: [max_players]one_hand.Stick = @splat(.{}),
    /// Whether the last refresh was for a person's settings.
    for_person: bool = false,
    /// Moved by every change: a page and a host that follow the settings
    /// compare it.
    revision: u32 = 0,
    /// How fast the game goes for whoever plays it here (`game.speed`), which
    /// `Session.advance` folds real time by. A match goes at everybody's pace.
    speed: f32 = 1,
    /// What is printed on the keys of the keyboard here, as the browser tells
    /// it (`web/game_host.zig`); a native build has nothing to tell.
    prints: button_names.Prints = .{},
    /// The buttons a page draws on the glass, once it has: what a prompt calls
    /// one is what is written on it (`web/game_host.zig` `touchJson`).
    glass: ?touch_layout.Layout = null,
    /// A script's wait for a player's next press (`zigame.player.listen`).
    listening: [max_players]?Listening = @splat(null),
    /// Why the last change was refused.
    said: [256]u8 = @splat(0),
    said_len: u16 = 0,

    pub fn deinit(self: *State, allocator: Allocator) void {
        self.book.deinit(allocator);
        self.trial.deinit(allocator);
        for (&self.maps) |slot| if (slot) |map| {
            map.deinit();
            allocator.destroy(map);
        };
        for (&self.layers) |*pair| for (pair) |slot| if (slot) |map| {
            map.deinit();
            allocator.destroy(map);
        };
        self.* = undefined;
    }
};

/// What a script waits for, one wait a player.
const Listening = struct {
    wait: control_listen.Listen,
    /// The frame it was asked in last: one nobody asks in ends it.
    asked: u64,
    answer: control_listen.Answer = .waiting,
};

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

// ─── The file ──────────────────────────────────────────────────────────────

/// Whether a person's own settings count in this session right now.
pub fn isPersons(self: *const Session) bool {
    if (self.players.scratch) return false;
    // Stopped, the op edits the file; a run is the person's or it is not.
    if (self.play_state == .stopped) return true;
    return self.local_people and !self.agent_run;
}

/// **The settings that count**: the person's, read the first time they are
/// asked for, or this run's own.
pub fn current(self: *Session) *Book {
    const state = &self.players;
    if (!isPersons(self)) return &state.trial;
    if (!state.loaded) load(self);
    return &state.book;
}

/// Player `player`'s (from 1) row of them.
pub fn of(self: *Session, player: u8) *Player {
    return &current(self).players[std.math.clamp(player, 1, max_players) - 1];
}

/// The options the machine goes by (the picture, the sound, the clock):
/// player 1's, while a person's or a run's own settings count at all.
pub fn machine(self: *Session) *const player_options.Values {
    return &of(self, 1).options;
}

/// **Whose eyes, ears and hands it is for**: the options colours, shaking,
/// flashing, subtitles, the voice and a rumble go by. They are the machine's,
/// unless a recording is watched in a window: that is for whoever looks, not
/// for who played.
pub fn onlooker(self: *Session) *const player_options.Values {
    const state = &self.players;
    if (!state.watched) return machine(self);
    if (!state.loaded) load(self);
    return &state.book.players[0].options;
}

fn path(self: *Session, allocator: Allocator) api.Error![]u8 {
    return save_ops.saveFilePath(self, allocator, player_settings.file_name);
}

/// Read the file. None is a first launch; one that does not read is one
/// warning and the game as it is (it is replaced at the next change).
fn load(self: *Session) void {
    const state = &self.players;
    state.loaded = true;
    const file = path(self, self.allocator) catch return;
    defer self.allocator.free(file);
    const text = std.Io.Dir.cwd().readFileAlloc(self.io, file, self.allocator, .limited(player_settings.max_bytes)) catch |err| {
        if (err != error.FileNotFound) log.warn("{s}: not read ({s}); the player's own controls and options are the game's", .{ player_settings.file_name, @errorName(err) });
        return;
    };
    defer self.allocator.free(text);
    state.book = player_settings.parse(self.allocator, text) catch |err| {
        log.warn("{s}: not read ({s}); the player's own controls and options are the game's", .{ player_settings.file_name, @errorName(err) });
        return;
    };
}

/// What the file says now, null when there is none and when it is too large to
/// be one of ours. Caller frees.
fn fileNow(self: *Session, file: []const u8) !?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(self.io, file, self.allocator, .limited(player_settings.max_bytes)) catch |err| switch (err) {
        error.FileNotFound, error.StreamTooLong => null,
        else => err,
    };
}

/// **The file again, before something in it is changed**: another game that
/// runs here may have written it since. What could not be written last time is
/// only in `book`, which then stays as it is, and so it does where there is
/// nothing to read.
fn refresh(self: *Session) void {
    const state = &self.players;
    if (!isPersons(self)) return;
    if (!state.loaded) return load(self);
    if (state.unwritten != null) return;
    const file = path(self, self.allocator) catch return;
    defer self.allocator.free(file);
    const text = (fileNow(self, file) catch return) orelse return;
    defer self.allocator.free(text);
    const book = player_settings.parse(self.allocator, text) catch return;
    state.book.deinit(self.allocator);
    state.book = book;
}

/// Write a person's settings back; a run's own are never written.
fn save(self: *Session) void {
    if (!isPersons(self)) return;
    const state = &self.players;
    state.unwritten = null;
    store(self) catch |err| {
        state.unwritten = err;
        log.warn("{s} not written ({s}): what was changed holds until this ends", .{ player_settings.file_name, @errorName(err) });
    };
}

/// The book over what the file has by now (`player_settings.writeOver`).
fn store(self: *Session) !void {
    const allocator = self.allocator;
    const file = try path(self, allocator);
    defer allocator.free(file);
    const old = try fileNow(self, file);
    defer if (old) |text| allocator.free(text);
    const text = try player_settings.writeOver(allocator, &self.players.book, old orelse "");
    defer allocator.free(text);
    putInPlace(self.io, file, text) catch |err| switch (err) {
        // No other file can be made in there, or somebody holds this one open.
        error.AccessDenied, error.PermissionDenied, error.FileBusy => try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = file, .data = text }),
        else => return err,
    };
}

/// Written beside the file and then put in its place, so whoever reads it has
/// the whole of one or of the other.
fn putInPlace(io: std.Io, file: []const u8, text: []const u8) !void {
    var staged = try staged_file.create(.cwd(), io, file, .{ .replace = true, .make_path = true });
    defer staged.deinit(io);
    var writer = staged.file.writer(io, &.{});
    writer.interface.writeAll(text) catch |err| return writer.err orelse err;
    try staged.replace(io);
}

/// **After every change**: kept, and in the maps by the next step.
pub fn changed(self: *Session) void {
    self.players.revision +%= 1;
    self.input_rows.known = false;
    showAs(self);
    save(self);
}

/// **How the person at this machine wants the game shown**, on the world its
/// hosts draw (`ecs/viewer.zig`), and how fast, while it plays: once a step,
/// since a scene that loads is another world, and at once when they change it,
/// since the page they change it on stops the steps. A stopped scene is its
/// maker's. In a recording the words are as large as they were, whoever
/// watches: what a click met depends on it.
pub fn showAs(self: *Session) void {
    if (self.play_state == .stopped) return;
    const options = machine(self);
    const eyes = onlooker(self);
    self.world.viewer = .{ .shake = eyes.get(.shake), .flash = eyes.get(.flash), .pace = self.stepScale(), .text = options.get(.text_size) };
    self.players.speed = options.get(.game_speed);
}

/// **How much larger they want words and pictures**, 1 for as they were made.
pub fn textSize(self: *Session) f32 {
    return if (self.play_state == .stopped) 1 else machine(self).get(.text_size);
}

/// **What they want the picture's colours changed by**, or null for nothing.
pub fn colorChange(self: *Session) ?color_vision.Matrix {
    if (self.play_state == .stopped) return null;
    const options = onlooker(self);
    const mode = std.enums.fromInt(color_vision.Mode, @as(u8, @intFromFloat(options.get(.colors)))) orelse return null;
    const matrix = color_vision.correction(mode, options.get(.colors_strength));
    return if (color_vision.isUnchanged(&matrix)) null else matrix;
}

/// **Play from nothing, and keep nothing** (`gameflow_ops.beginScratch`).
pub fn beginScratch(self: *Session) bool {
    const kept = self.players.scratch;
    self.players.scratch = true;
    forgetTrial(self);
    return kept;
}

pub fn endScratch(self: *Session, kept: bool) void {
    forgetTrial(self);
    self.players.scratch = kept;
}

/// A run that is nobody's own starts with nothing changed: each play-test
/// case, each Play of the agent's.
pub fn forgetTrial(self: *Session) void {
    self.players.trial.deinit(self.allocator);
    self.players.trial = .{};
    self.players.revision +%= 1;
    self.input_rows.known = false;
}

/// Play begins: who started it decides whose settings count, and what the
/// last run of nobody's had is forgotten.
pub fn beginPlay(self: *Session) void {
    if (!self.players.scratch) forgetTrial(self);
    self.input_rows.known = false;
}

/// **Into a recording's header, once**: what the players had changed when it
/// began. A script may have read an option, and a settings page opened during
/// the run starts from their keys.
pub fn noteSettings(self: *Session, recording: *harness.Replay) void {
    recording.settings_noted = true;
    const line = player_settings.writeLine(self.allocator, current(self)) catch return;
    defer self.allocator.free(line);
    if (line.len != 0) recording.setPlayerSettings(line) catch return;
}

/// **A recording is played as it was made**: with as many players, by what
/// their actions were and not by what is bound to what today, with the settings
/// they had, and with the controllers its rows name instead of those plugged in
/// here. Everybody who plays one calls it once the run is under way and its
/// screens are up: the `replay` op, a window that watches one, a capture and
/// the editor's Watch. The two that somebody looks at while it runs say so in
/// `players.watched`.
pub fn playAsRecorded(self: *Session, header: *const harness.replay.Header) void {
    if (header.local_players != 0) self.controllers.setPlayers(header.local_players);
    self.controllers.recorded = true;
    self.replayed_actions = header.actions;
    adoptRecorded(self, header.player_settings);
}

/// What the players had changed then (`noteSettings`), as settings of the
/// recording's own.
fn adoptRecorded(self: *Session, line: []const u8) void {
    forgetTrial(self);
    if (line.len == 0) return;
    self.players.trial = player_settings.parse(self.allocator, line) catch |err| {
        return log.warn("the recording's player settings are left out ({s})", .{@errorName(err)});
    };
}

// ─── The maps ──────────────────────────────────────────────────────────────

/// **The map player `player` (from 1) plays with**: the project's, or it with
/// their own inputs behind it, or the half of it their one hand has now. Made
/// by `refreshMaps`; good until the next, and until that hand turns.
pub fn mapOf(self: *const Session, player: u8) *const ActionMap {
    const state = &self.players;
    const index = mapIndex(self, player) orelse return &self.input_map;
    if (state.hands[index] != null) {
        const layer = if (player -| 1 < max_players) state.sticks[player -| 1].layer else .first;
        if (state.layers[index][@backingInt(layer)]) |map| return map;
    }
    return state.maps[index] orelse &self.input_map;
}

/// **The same with both hands**: what a player's page changes, and a clash is
/// looked for in.
pub fn wholeMapOf(self: *const Session, player: u8) *const ActionMap {
    const index = mapIndex(self, player) orelse return &self.input_map;
    return self.players.maps[index] orelse &self.input_map;
}

/// Where a one-handed player has everything, or null for two hands.
pub fn handOf(self: *const Session, player: u8) ?*const one_hand.Plan {
    const index = mapIndex(self, player) orelse return null;
    return if (self.players.hands[index]) |*plan| plan else null;
}

/// **What a press of `player`'s means**: with one hand, the button of the whole
/// controller it stands for, which is what a change of theirs is written as.
pub fn meantBy(self: *const Session, player: u8, binding: *const Binding) Binding {
    return if (handOf(self, player)) |plan| plan.originOf(binding) else binding.*;
}

/// The other half of what a one-handed player's controller does, while it has
/// two: what a tap of its stick brings.
pub fn otherHalfOf(self: *const Session, player: u8) ?*const ActionMap {
    const index = mapIndex(self, player) orelse return null;
    const plan = if (self.players.hands[index]) |*held| held else return null;
    if (!plan.turns or player -| 1 >= max_players) return null;
    return self.players.layers[index][@backingInt(self.players.sticks[player -| 1].layer.other())];
}

/// Whose settings are behind `player`'s map; null where the project's own is.
fn mapIndex(self: *const Session, player: u8) ?usize {
    // A keyboard split between hands is one keyboard with one set of keys on
    // it, so player 1's page changes it for everybody.
    const index: usize = if (self.input_map.hand_count > 0) 0 else player -| 1;
    return if (index < max_players and self.players.active[index]) index else null;
}

/// **Make every player's map again** after a change of theirs or of the
/// project's. `input_ops.lendRows` calls it, before any input of a step lands.
pub fn refreshMaps(self: *Session) void {
    const state = &self.players;
    const book = current(self);
    state.for_person = isPersons(self);
    for (&book.players, &state.maps, &state.active, &state.layers, &state.hands) |*player, *slot, *active, *layers, *hand| {
        active.* = false;
        hand.* = null;
        if (!player.changesMap()) continue;
        const map = player_settings.effective(self.allocator, &self.input_map, player) catch |err| {
            log.err("a player's own controls are left out: {s}", .{@errorName(err)});
            continue;
        };
        if (!keep(self, slot, map)) continue;
        active.* = true;
        const side = one_hand.handOf(&player.options);
        if (side == .off) continue;
        const plan: one_hand.Plan = .of(slot.*.?, side);
        const made = for (layers, [_]one_hand.Layer{ .first, .second }) |*place, layer| {
            var half = slot.*.?.clone(self.allocator) catch break false;
            one_hand.toKeys(&half, side, player);
            one_hand.toPad(&half, &plan, layer);
            if (!keep(self, place, half)) break false;
        } else true;
        if (made) hand.* = plan else log.err("a player's one hand is left out: out of memory", .{});
    }
    for (&state.sticks, 1..) |*stick, player| {
        const plan = handOf(self, @intCast(player));
        if (plan == null or !plan.?.turns) stick.* = .{};
    }
    lendMaps(self);
}

/// Put `map` where `slot`'s was, for whoever borrowed it, or free it.
fn keep(self: *Session, slot: *?*ActionMap, map: ActionMap) bool {
    if (slot.*) |old| {
        old.deinit();
    } else slot.* = self.allocator.create(ActionMap) catch {
        var lost = map;
        lost.deinit();
        return false;
    };
    slot.*.?.* = map;
    return true;
}

/// Pressing an action by its name presses what this player has behind it, and
/// a hand of the keyboard is known by the keys it has now.
fn lendMaps(self: *Session) void {
    self.injected.map = mapOf(self, 1);
    for (&self.player_injected, 2..) |*injector, player| injector.map = mapOf(self, @intCast(player));
    self.controllers.bindings = mapOf(self, 1);
}

/// **A step of the stick of a player with one hand**: a tap of it turns the
/// controller to the game's other half. Null where nothing turned, else the
/// map they had. Once a stepped frame, before their buttons are read.
pub fn turnHand(self: *Session, player: u8, snapshot: *scripting.InputSnapshot) ?*const ActionMap {
    const plan = handOf(self, player) orelse return null;
    if (!plan.turns or player == 0 or player > max_players) return null;
    const stick = &self.players.sticks[player - 1];
    const before = mapOf(self, player);
    const turned = stick.step(snapshot.isDown(plan.stick()), !self.screens.capturesInput(), before.timing);
    for (&action_shape.held_sticks) |*row| {
        if (std.mem.eql(u8, row.stick, plan.stick())) snapshot.setKey(row.name, stick.isHeld(before.timing)) catch {};
    }
    if (!turned) return null;
    lendMaps(self);
    return before;
}

/// Every controller held in one hand starts with its first half again.
pub fn forgetHands(self: *Session) void {
    self.players.sticks = @splat(.{});
    lendMaps(self);
}

// ─── Changing them ─────────────────────────────────────────────────────────

/// Set one option of player `player`. Every door comes here.
pub fn setOption(self: *Session, player: u8, option: Option, value: f32) void {
    const held = player_options.held(option, value);
    // A script may say the same every frame.
    if (optionOf(self, player, option) == held) return;
    refresh(self);
    of(self, ownerOf(option, player)).options.set(option, held);
    changed(self);
}

/// Player `player`'s value of an option.
pub fn optionOf(self: *Session, player: u8, option: Option) f32 {
    return of(self, ownerOf(option, player)).options.get(option);
}

/// Whose an option is: the picture and the sound are one for everybody here.
fn ownerOf(option: Option, player: u8) u8 {
    return if (option.info().scope == .machine) 1 else player;
}

/// **Give a row of the controls page an input** (null: none) in one of its
/// slots, and settle a clash the way the player chose.
pub fn assign(self: *Session, player: u8, rows: []const control_rows.Row, row: usize, device: Device, slot: usize, binding: ?Binding, way: control_rows.Way) error{OutOfMemory}!void {
    refresh(self);
    try control_rows.assign(self.allocator, &self.input_map, of(self, player), rows, row, device, slot, binding, way);
    rebound(self, player);
}

/// A player's inputs are others now: what they hold as it happens, the key
/// they picked among it, is let go before it does anything.
fn rebound(self: *Session, player: u8) void {
    if (player >= 1 and player <= self.action_memory.len) self.action_memory[player - 1].rebind();
    changed(self);
}

/// **Pressed once, or held**: one row of the controls page, whatever
/// `hold.once` says of the rest.
pub fn setOnce(self: *Session, player: u8, row: *const control_rows.Row, once: bool) error{OutOfMemory}!void {
    refresh(self);
    for (row.slice()) |end| {
        const action = &self.input_map.slice()[end.action];
        if (action.kind != .digital) continue;
        try of(self, player).setOnce(self.allocator, action.getName(), once);
    }
    changed(self);
}

/// **Back to the game as it is**: one row, every control on one device or both,
/// one page's options, or everything.
pub const Reset = union(enum) {
    row: struct { row: *const control_rows.Row, device: ?Device },
    controls: ?Device,
    options: ?player_options.Group,
    everything,
};

pub fn reset(self: *Session, player: u8, what: Reset) void {
    refresh(self);
    const theirs = of(self, player);
    switch (what) {
        .row => |one| control_rows.reset(&self.input_map, theirs, one.row, one.device),
        .controls => |device| theirs.forgetAll(device),
        .options => |group| resetOptions(self, player, group),
        .everything => {
            theirs.forgetAll(null);
            resetOptions(self, player, null);
        },
    }
    if (what == .options) changed(self) else rebound(self, player);
}

fn resetOptions(self: *Session, player: u8, group: ?player_options.Group) void {
    for (&player_options.table) |*info| {
        if (group != null and group.? != info.group) continue;
        // The machine's are player 1's to put back.
        if (info.scope == .machine and player != 1) continue;
        of(self, player).options.set(info.option, info.default);
    }
}

// ─── Words ─────────────────────────────────────────────────────────────────

/// The game's own lines for a page's words (`strings.json`), and what is
/// printed on this person's keys.
pub fn words(self: *const Session) player_options.Words {
    return .{ .ctx = self, .lookup = lookupString, .printed = printedOnKey };
}

fn printedOnKey(ctx: ?*const anyopaque, name: []const u8) ?[]const u8 {
    const self: *const Session = @ptrCast(@alignCast(ctx.?));
    return self.players.prints.of(name);
}

fn lookupString(ctx: ?*const anyopaque, key: []const u8) ?[]const u8 {
    const self: *const Session = @ptrCast(@alignCast(ctx.?));
    return self.strings.lookup(key);
}

// ─── The op ────────────────────────────────────────────────────────────────

/// `player_settings`: change something when the request says so, then answer
/// how player `player`'s controls and options are. A change that cannot be is
/// not made, and the answer says why (`refused`): whose key it is, what an
/// option can be.
pub fn opPlayerSettings(ctx: *anyopaque, allocator: Allocator, request: api.PlayerSettingsRequest) api.Error!api.PlayerSettings {
    const self = from(ctx);
    const rows = try control_rows.build(self.allocator, &self.input_map);
    defer self.allocator.free(rows);
    var refused: []const u8 = "";
    change(self, &request, rows) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => refused = self.players.said[0..self.players.said_len],
    };
    const player: u8 = @intCast(std.math.clamp(request.player, 1, max_players));
    return describe(self, allocator, player, rows, refused);
}

/// A change that was not made; `State.said` is why.
const Refused = error{ Refused, OutOfMemory };

fn refuse(self: *Session, comptime what: []const u8, detail: anytype) error{Refused} {
    const state = &self.players;
    const said = std.fmt.bufPrint(&state.said, what, detail) catch &state.said;
    state.said_len = @intCast(said.len);
    return error.Refused;
}

/// Everything a request can be refused for is looked at before anything moves.
fn change(self: *Session, request: *const api.PlayerSettingsRequest, rows: []const control_rows.Row) Refused!void {
    if (request.player < 1 or request.player > max_players) return refuse(self, "player is 1 to {d}", .{max_players});
    if (request.slot < 1 or request.slot > control_rows.slots) return refuse(self, "slot is 1 or {d}", .{control_rows.slots});
    if (request.value != null and request.option.len == 0) return refuse(self, "value goes with option", .{});
    if ((request.input != null or request.once != null) and request.control.len == 0) return refuse(self, "say which control", .{});
    const row: ?usize = if (request.control.len != 0) try rowNamed(self, rows, request.control) else null;
    const option: ?Option = if (request.option.len != 0) player_options.named(request.option) orelse
        return refuse(self, "there is no option called \"{s}\"; `options` lists them", .{request.option}) else null;
    var value: ?f32 = null;
    if (request.value) |text| {
        var said: [128]u8 = undefined;
        value = player_options.parseValue(option.?, text) orelse
            return refuse(self, "{s} is {s}, not \"{s}\"", .{ option.?.info().name, player_options.describe(option.?, &said), text });
    }
    const given: ?Given = if (request.input) |text| try givenInput(self, request, rows, row.?, text) else null;

    if (request.reset) |what| resetNamed(self, request, rows, row, what);
    if (value) |number| setOption(self, request.player, option.?, number);
    if (request.once) |once| try setOnce(self, request.player, &rows[row.?], once);
    if (given) |found| try assign(self, request.player, rows, row.?, found.device, request.slot - 1, found.binding, found.way);
}

fn resetNamed(self: *Session, request: *const api.PlayerSettingsRequest, rows: []const control_rows.Row, row: ?usize, what: api.PlayerSettingsReset) void {
    if (row != null and what == .controls) {
        return reset(self, request.player, .{ .row = .{ .row = &rows[row.?], .device = request.device } });
    }
    reset(self, request.player, switch (what) {
        .controls => .{ .controls = request.device },
        .options => .{ .options = null },
        .all => .everything,
    });
}

/// The row a door means: by what the page calls it, or by an action in it.
fn rowNamed(self: *Session, rows: []const control_rows.Row, name: []const u8) error{Refused}!usize {
    for (rows, 0..) |*row, index| {
        var buffer: [96]u8 = undefined;
        if (std.ascii.eqlIgnoreCase(control_rows.labelOf(&self.input_map, row, words(self), &buffer), name)) return index;
    }
    // An axis has two rows: `Horizontal` is its positive end, `-Horizontal` the
    // other.
    const negative = name.len > 1 and name[0] == '-';
    const bare = if (negative) name[1..] else name;
    for (rows, 0..) |*row, index| {
        for (row.slice()) |end| {
            const action = &self.input_map.slice()[end.action];
            if (end.negative == negative and std.ascii.eqlIgnoreCase(action.getName(), bare)) return index;
        }
    }
    if (self.input_map.find(bare) != null) return refuse(self, "\"{s}\" is not the player's to change: a menu's own, one with no button, or \"player\": false in the input map", .{name});
    return refuse(self, "there is no control called \"{s}\"; `controls` lists them", .{name});
}

/// What a row gets, on which device, and what becomes of whoever had it.
const Given = struct { device: Device, binding: ?Binding, way: control_rows.Way };

fn givenInput(self: *Session, request: *const api.PlayerSettingsRequest, rows: []const control_rows.Row, row: usize, text: []const u8) Refused!Given {
    if (text.len == 0) {
        const device = request.device orelse return refuse(self, "say which device to clear: keyboard or pad", .{});
        return .{ .device = device, .binding = null, .way = .both };
    }
    const heard = try inputNamed(self, text, request.device);
    if (control_rows.refusal(&self.input_map, &rows[row], &heard.binding)) |why| return refuse(self, "{s}: {s}", .{ text, sayRefusal(why) });
    if (request.way) |way| return .{ .device = heard.device, .binding = heard.binding, .way = way };
    const map = try mapNow(self, request.player);
    defer freeMap(self, map);
    if (control_rows.clashOf(&self.input_map, map, rows, row, heard.device, &heard.binding)) |clash| {
        var buffer: [96]u8 = undefined;
        return refuse(self, "{s} is \"{s}\"'s already: say way swap (it gets this one's), take (it goes without) or both", .{ text, ownerName(self, rows, clash, &buffer) });
    }
    return .{ .device = heard.device, .binding = heard.binding, .way = .both };
}

pub fn sayRefusal(why: control_rows.Refusal) []const u8 {
    return switch (why) {
        .system => "the system keeps that key for itself",
        .menu => "it opens the menu, and must go on doing so",
        .stick => "half a stick cannot push one end of an axis; use a button, a key or a trigger",
    };
}

/// Who has an input: a row's label, or the action no row stands for.
pub fn ownerName(self: *const Session, rows: []const control_rows.Row, clash: control_rows.Clash, buffer: []u8) []const u8 {
    if (clash.row) |index| return control_rows.labelOf(&self.input_map, &rows[index], words(self), buffer);
    return self.input_map.slice()[clash.action].getName();
}

const Heard = struct { device: Device, binding: Binding };

/// `text` as an input: a controller's when it is one of its names, else a key.
fn inputNamed(self: *Session, text: []const u8, device: ?Device) error{Refused}!Heard {
    if (device == null or device.? == .pad) {
        if (player_settings.readInput(.pad, text)) |binding| return .{ .device = .pad, .binding = binding };
        if (device != null) return refuse(self, "\"{s}\" is no button of a controller (south, leftshoulder, righttrigger, -lefty)", .{text});
    }
    const binding = player_settings.readInput(.keyboard, text) orelse return refuse(self, "\"{s}\" is no key", .{text});
    return .{ .device = .keyboard, .binding = binding };
}

// ─── What a script asks (`zigame.player.*`) ─────────────────────────────────

/// The scripts' hook `openWith` installs.
pub fn scriptHook(self: *Session) scripting.ScriptRuntime.PlayerHook {
    return .{ .ctx = self, .option = scriptOption, .setOption = scriptSetOption, .controls = scriptControls, .reset = scriptReset, .device = scriptDevice, .listen = scriptListen, .readAloud = scriptReadAloud };
}

fn scriptReadAloud(ctx: *anyopaque, line: []const u8, now: bool) void {
    read_aloud_ops.tell(from(ctx), line, if (now) .now else .after);
}

/// **Whose settings a script means by player `player`**: that player's row at
/// this machine. In a match the only one here is the player this machine is,
/// and where every machine computes the same world (lockstep, rollback) a
/// script is told of nobody's: null, the game as it is.
fn toldRow(self: *const Session, player: u8) ?u8 {
    const here = controller_ops.matchPlayer(self) orelse return player;
    const live = self.net_live orelse return null;
    if (live.options.model != .state_sync or player != here) return null;
    return 1;
}

fn scriptOption(ctx: *anyopaque, player: u8, option: Option) f32 {
    const self = from(ctx);
    return optionOf(self, toldRow(self, player) orelse return option.info().default, option);
}

fn scriptSetOption(ctx: *anyopaque, player: u8, option: Option, value: f32) void {
    const self = from(ctx);
    setOption(self, toldRow(self, player) orelse return, option, value);
}

fn scriptDevice(ctx: *anyopaque, player: u8) []const u8 {
    const self = from(ctx);
    return @tagName(device_ops.familyOf(self, toldRow(self, player) orelse return @tagName(button_names.Family.keyboard)));
}

/// The press that asked is not the answer, so the first frame only begins.
/// Asked twice in a frame it says the same. Where nobody's controls can be
/// changed it gives up at once: no page waits for a key that never comes.
fn scriptListen(ctx: *anyopaque, player: u8, on: Device) control_listen.Answer {
    const self = from(ctx);
    const row = toldRow(self, player) orelse return .cancelled;
    const snapshot = self.playerInput(rawSlot(self, row, on)) orelse return .cancelled;
    const slot = &self.players.listening[row - 1];
    if (slot.*) |*found| if (found.wait.device == on) {
        if (found.asked == self.frame) return found.answer;
        if (found.asked + 1 == self.frame and found.answer == .waiting) {
            found.asked = self.frame;
            found.answer = switch (found.wait.step(snapshot)) {
                .heard => |binding| .{ .heard = meantBy(self, row, &binding) },
                else => |other| other,
            };
            return found.answer;
        }
    };
    slot.* = .{ .wait = .{ .device = on }, .asked = self.frame };
    return .waiting;
}

/// Whether a script waits for a key: a menu gets none of them meanwhile.
pub fn scriptListens(self: *const Session) bool {
    for (&self.players.listening) |*slot| {
        const found = if (slot.*) |*wait| wait else continue;
        if (found.answer == .waiting and found.asked + 1 == self.frame) return true;
    }
    return false;
}

/// **Whose raw keys are player `player`'s** on `device`: in a match everything
/// of this machine is on the first slot, the keyboard is whoever's seat it is, a
/// controller its player's.
pub fn rawSlot(self: *const Session, player: u8, device: Device) u8 {
    if (controller_ops.matchPlayer(self) != null) return 1;
    if (device == .keyboard) return if (self.controllers.keyboard >= 1) self.controllers.keyboard else 1;
    return player;
}

fn scriptReset(ctx: *anyopaque, player: u8, controls: bool, options: bool) void {
    const self = from(ctx);
    const row = toldRow(self, player) orelse return;
    if (controls) reset(self, row, .{ .controls = null });
    if (options) reset(self, row, .{ .options = null });
}

fn scriptControls(ctx: *anyopaque, arena: Allocator, asked: *const control_rows.Asked, said: *[]const u8) ?[]const api.ControlRow {
    const self = from(ctx);
    const row = toldRow(self, asked.player) orelse {
        said.* = "in this match the players' own controls are their own machines'";
        return if (asked.changes()) null else &.{};
    };
    const settings = opPlayerSettings(ctx, arena, .{
        .player = row,
        .control = asked.control,
        .input = asked.input,
        .device = asked.device,
        .slot = asked.slot,
        .way = asked.way,
        .once = asked.once,
        .reset = if (asked.reset) .controls else null,
    }) catch |err| {
        said.* = @errorName(err);
        return null;
    };
    // Both live in the caller's arena, and go with it.
    said.* = settings.refused;
    return if (settings.refused.len == 0) settings.controls else null;
}

/// Player `player`'s map as their settings are this moment (`freeMap`): the
/// refreshed one may still be a change behind.
pub fn mapNow(self: *Session, player: u8) error{OutOfMemory}!*ActionMap {
    const map = try self.allocator.create(ActionMap);
    errdefer self.allocator.destroy(map);
    map.* = try player_settings.effective(self.allocator, &self.input_map, of(self, player));
    return map;
}

pub fn freeMap(self: *Session, map: *ActionMap) void {
    map.deinit();
    self.allocator.destroy(map);
}

/// How a player's settings are, in memory of the answer's own (`deinit`).
fn describe(self: *Session, allocator: Allocator, player: u8, rows: []const control_rows.Row, refused: []const u8) api.Error!api.PlayerSettings {
    const map = try mapNow(self, player);
    defer freeMap(self, map);
    const theirs = of(self, player);
    const arena_state = try api.newArena(allocator);
    errdefer api.freeArena(arena_state);
    const arena = arena_state.allocator();

    const side = one_hand.handOf(&theirs.options);
    const plan: one_hand.Plan = .of(map, side);
    var near = try map.clone(self.allocator);
    defer near.deinit();
    one_hand.toKeys(&near, side, theirs);
    const controls = try arena.alloc(api.ControlRow, rows.len);
    for (rows, controls, 0..) |*row, *out, index| {
        var buffer: [96]u8 = undefined;
        out.* = .{ .name = try arena.dupe(u8, control_rows.labelOf(&self.input_map, row, words(self), &buffer)) };
        const actions = try arena.alloc([]const u8, row.count);
        for (row.slice(), actions) |end, *name| {
            const action = &self.input_map.slice()[end.action];
            name.* = try std.fmt.allocPrint(arena, "{s}{s}", .{ if (end.negative) "-" else "", action.getName() });
            out.once = out.once or map.slice()[end.action].toggled;
        }
        out.actions = actions;
        inline for (.{ Device.keyboard, Device.pad }) |device| {
            const list = control_rows.inputs(map, row, device);
            const names = try arena.alloc([]const u8, list.count);
            for (list.slice(), names) |*binding, *name| {
                var text: [action_map.max_binding_len + 1]u8 = undefined;
                name.* = try arena.dupe(u8, player_settings.inputText(binding, &text));
                const clash = control_rows.clashOf(&self.input_map, map, rows, index, device, binding) orelse continue;
                if (out.clash.len == 0) out.clash = try std.fmt.allocPrint(arena, "{s} is \"{s}\"'s too", .{ name.*, ownerName(self, rows, clash, &buffer) });
            }
            if (device == .keyboard) out.keyboard = names else out.pad = names;
        }
        if (side != .off) out.one_hand = try inOneHand(arena, &plan, &near, map, row);
        out.changed = control_rows.isChanged(&self.input_map, theirs, row, null);
    }
    const options = try arena.alloc(api.PlayerOption, player_options.count);
    for (&player_options.table, options) |*info, *out| {
        const value = optionOf(self, player, info.option);
        var said: [128]u8 = undefined;
        out.* = .{
            .name = info.name,
            .value = try optionText(arena, info.option, value),
            .label = try arena.dupe(u8, player_options.labelOf(info.option, words(self))),
            .takes = try arena.dupe(u8, player_options.describe(info.option, &said)),
            .changed = value != info.default,
        };
    }
    const unwritten = if (isPersons(self)) self.players.unwritten else null;
    const not_kept: []const u8 = if (unwritten) |err| try std.fmt.allocPrint(arena, "{s} was not written ({s})", .{ player_settings.file_name, @errorName(err) }) else "";
    const kept: []const u8 = if (!isPersons(self) or unwritten != null) "" else blk: {
        const file = path(self, self.allocator) catch break :blk "";
        defer self.allocator.free(file);
        break :blk try arena.dupe(u8, file);
    };
    return .{ .arena = arena_state, .player = player, .refused = try arena.dupe(u8, refused), .kept = kept, .not_kept = not_kept, .controls = controls, .options = options, .now = try tellNow(self, arena, player) };
}

/// The most actions `tellNow` names.
const most_told: usize = 24;

/// **What player `player`'s actions are doing at this frame**, a line each,
/// after the contexts that are on; nothing while no game runs. The values are
/// the last step's, a hold's and a combo's own state with them.
fn tellNow(self: *Session, arena: Allocator, player: u8) error{OutOfMemory}![]const []const u8 {
    if (self.play_state == .stopped) return &.{};
    const snapshot = input_ops.playerInput(self, player) orelse return &.{};
    if (!self.input_rows.known) input_ops.lendRows(self);
    const map = mapOf(self, player);
    var lines: std.ArrayList([]const u8) = .empty;
    if (self.screens.capturesInput()) try lines.append(arena, "a screen has the input: the game's own actions rest");
    const contexts = &self.input_map.contexts;
    if (contexts.count != 0) {
        const on = input_ops.contextsOn(self, player);
        var names: std.Io.Writer.Allocating = .init(arena);
        for (contexts.slice(), 0..) |*context, index| {
            if (on & action_context.bit(index) == 0) continue;
            names.writer.print("{s}{s}", .{ if (names.written().len == 0) "contexts on: " else ", ", context.name.slice() }) catch return error.OutOfMemory;
        }
        try lines.append(arena, if (names.written().len == 0) "no context is on" else names.written());
    }
    // A map with nothing to remember has no memory, and a recording's actions
    // were worked out when it was made.
    const kept = &self.action_memory[player - 1];
    const nothing: action_memory.Memory = .{};
    const memory = if (!self.replayed_actions and (self.input_rows.remembers or kept.holds)) kept else &nothing;
    var told: usize = 0;
    for (map.slice(), 0..) |*action, index| {
        var said: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&said);
        memory.tell(map, index, snapshot, &writer) catch {};
        if (writer.end == 0) continue;
        if (told == most_told) {
            try lines.append(arena, "and more");
            break;
        }
        told += 1;
        try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ action.getName(), writer.buffered() }));
    }
    return lines.toOwnedSlice(arena);
}

/// What a row's one hand presses: the key `near` it, and every button where
/// `plan` has it.
fn inOneHand(arena: Allocator, plan: *const one_hand.Plan, near: *const ActionMap, map: *const ActionMap, row: *const control_rows.Row) error{OutOfMemory}![]const []const u8 {
    var said: std.ArrayList([]const u8) = .empty;
    var text: [player_settings.max_input_text]u8 = undefined;
    const keys = control_rows.inputs(near, row, .keyboard);
    if (keys.count > 0) try said.append(arena, try arena.dupe(u8, player_settings.inputText(&keys.items[0], &text)));
    const buttons = control_rows.inputs(map, row, .pad);
    for (buttons.slice()) |*binding| {
        const image = plan.imageOf(binding);
        const name = player_settings.inputText(&image.binding, &text);
        try said.append(arena, if (image.turned) try std.fmt.allocPrint(arena, "{s} then {s}", .{ plan.stick(), name }) else try arena.dupe(u8, name));
    }
    return said.items;
}

/// A value as `parseValue` takes it back: `on`, `deutan`, `1.5`.
fn optionText(arena: Allocator, option: Option, value: f32) error{OutOfMemory}![]const u8 {
    return switch (option.info().kind) {
        .toggle => if (value != 0) "on" else "off",
        .choice => |choices| choices[@min(@as(usize, @intFromFloat(@max(value, 0))), choices.len - 1)].word,
        .number => std.fmt.allocPrint(arena, "{d}", .{value}),
    };
}

test {
    _ = @import("one_hand_ops_tests.zig");
    _ = @import("changed_controls_tests.zig");
    _ = @import("player_ops_tests.zig");
}
