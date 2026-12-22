//! **What a game sends to its players' controllers** (docs/PROJECT_FORMAT.md
//! -> "Rumble", "Triggers", "The light"): a rumble with a pattern's later
//! beats, how the triggers push back, the light, whose controller it is, and
//! whether it is to feel itself turn; each player's own wishes in all of it.
//!
//! Output only: nothing here is world state, and whether a controller took any
//! of it is no game's to know. The trace has a row for what was asked, with a
//! controller there or not.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const controller_ops = @import("controller_ops.zig");
const input_ops = @import("input_ops.zig");
const player_ops = @import("player_ops.zig");
const haptics = @import("../runtime/haptics.zig");
const input = @import("../scripting/input.zig");
const scripting = @import("../scripting/scripting.zig");
const local_players = @import("../runtime/local_players.zig");
const pad_light = @import("../runtime/pad_light.zig");
const rumble_patterns = @import("../runtime/rumble_patterns.zig");
const trigger_feel = @import("../runtime/trigger_feel.zig");
const events = @import("../harness/events.zig");
const World = @import("../ecs/world.zig").World;
const log = @import("../util/log.zig").scoped(.ops);

const Entity = api.Entity;
const Session = ops_mod.Session;

/// A player of a match may be any of these; at one machine there are eight.
const max_players = input.max_players;

/// What a session remembers of it.
pub const State = struct {
    /// The rumble patterns that are not over.
    rumble: rumble_patterns.Player = .{},
    /// How each player's triggers feel, as the trace has it.
    feels: [max_players]trigger_feel.Pair = @splat(.{}),
    /// What scripts said of the triggers, over what the project says.
    said: trigger_feel.Said = .{},
    /// What each player's light was asked to show.
    lights: [max_players]pad_light.Light = @splat(.{}),
    /// What each controller was told last, by its number.
    told: [local_players.max_controllers]Told = @splat(.{}),
    /// The last rumbles a match asked for (`askedBefore`), and the next to go.
    asked: [16]Asked = @splat(.{}),
    asked_next: u8 = 0,
    /// Something was asked for or told since play began, so there is
    /// something to follow and, at Stop, to put back.
    spoke: bool = false,
};

/// One rumble, and the frame it was asked for in.
const Asked = struct {
    frame: u64 = std.math.maxInt(u64),
    request: haptics.Rumble = .{},
};

const Told = struct {
    /// Whom it was told: another handle is a controller that knows nothing.
    handle: u64 = 0,
    feels: trigger_feel.Pair = .{},
    light: ?pad_light.Color = null,
    player: u8 = 0,
    motion: bool = false,
};

/// A beat another one follows is asked for this much longer: a stepped
/// frame may be late, and a gap would be felt.
const overlap_seconds: f32 = 0.03;

/// Once a stepped frame, before anything asks for another one. A tick a match
/// runs again is no time that went by.
pub fn tick(self: *Session) void {
    if (!self.pads.rumble.isPlaying() or self.resimulating) return;
    const device = self.haptics orelse {
        self.pads.rumble = .{};
        return;
    };
    var began: [rumble_patterns.Player.max_playing]rumble_patterns.Began = undefined;
    for (self.pads.rumble.step(Session.fixed_dt, &began)) |*one| {
        _ = shake(self, device, requestOf(one.whose, &one.beat, one.more));
    }
}

/// **Whether this tick of a match has asked for this before**: one that runs
/// again asks again, and nobody is to feel one hit twice. What it asks for the
/// first time is remembered.
pub fn askedBefore(self: *Session, request: *const haptics.Rumble) bool {
    if (controller_ops.matchPlayer(self) == null) return false;
    const state = &self.pads;
    if (self.resimulating) for (&state.asked) |*asked| {
        if (asked.frame == self.frame and std.meta.eql(asked.request, request.*)) return true;
    };
    state.asked[state.asked_next] = .{ .frame = self.frame, .request = request.* };
    state.asked_next = @intCast((state.asked_next + 1) % state.asked.len);
    return false;
}

/// The beats a request names, and the request then says how strong and how long
/// they are together; none for one that names no pattern, and null for one
/// that names a pattern nobody has (`unknownPattern`).
pub fn beatsOf(self: *const Session, request: *haptics.Rumble) ?[]const rumble_patterns.Beat {
    if (request.pattern.len == 0) return &.{};
    const beats = self.input_map.pads.rumbles.find(request.pattern.slice()) orelse return null;
    const whole = rumble_patterns.sum(beats);
    request.low = haptics.thousandths(whole.low * request.strength);
    request.high = haptics.thousandths(whole.high * request.strength);
    request.seconds = haptics.thousandths(whole.seconds);
    return beats;
}

/// **Send a rumble**: all of it, or a pattern's first beat, whose others
/// follow by themselves (`tick`).
pub fn send(self: *Session, device: haptics.Device, request: haptics.Rumble, beats: []const rumble_patterns.Beat) haptics.Delivery {
    const whose: rumble_patterns.Whose = if (request.pad) |pad| .{ .pad = pad } else .{ .player = request.player orelse controller_ops.matchPlayer(self) orelse 1 };
    // A new one ends what these hands felt until now, a stop among them.
    self.pads.rumble.start(whose, beats, request.strength);
    if (beats.len == 0) return shake(self, device, request);
    return shake(self, device, requestOf(whose, &rumble_patterns.scaled(&beats[0], request.strength), beats.len > 1));
}

fn requestOf(whose: rumble_patterns.Whose, beat: *const rumble_patterns.Beat, more: bool) haptics.Rumble {
    var request = haptics.Rumble.ofBeat(beat);
    if (more) request.seconds += overlap_seconds;
    switch (whose) {
        .pad => |pad| request.pad = pad,
        .player => |player| request.player = player,
    }
    return request;
}

/// To the controllers it names, as strongly as each player wants it
/// (`pad.rumble`), and in a recording that is watched as whoever watches does.
fn shake(self: *Session, device: haptics.Device, request: haptics.Rumble) haptics.Delivery {
    var shares = local_players.Controllers.full;
    if (self.players.watched) {
        shares = @splat(player_ops.onlooker(self).get(.pad_rumble));
    } else for (shares[1..], 1..) |*share, player| share.* = player_ops.optionOf(self, @intCast(player), .pad_rumble);
    return self.controllers.shake(device, request, controller_ops.matchPlayer(self), &shares);
}

/// What to say of a pattern nobody has; null for one there is.
pub fn unknownPattern(ctx: *anyopaque, name: []const u8, buffer: []u8) ?[]const u8 {
    const self: *const Session = @ptrCast(@alignCast(ctx));
    const table = &self.input_map.pads.rumbles;
    if (table.find(name) != null) return null;
    var writer: std.Io.Writer = .fixed(buffer);
    writer.print("no rumble pattern called \"{s}\": there are ", .{name}) catch return writer.buffered();
    table.writeNames(&writer) catch {};
    return writer.buffered();
}

/// Room for `unknownPattern`'s sentence.
pub const max_said: usize = 512;

/// The pattern an op's request names, or what is wrong with it.
pub fn patternOf(self: *Session, name: []const u8, buffer: *[max_said]u8) union(enum) { name: rumble_patterns.Name, wrong: []const u8 } {
    if (name.len == 0) return .{ .name = .{} };
    if (unknownPattern(self, name, buffer)) |wrong| return .{ .wrong = wrong };
    return .{ .name = rumble_patterns.Name.of(name).? };
}

// ─── The triggers, the light, whose it is, how it turns ────────────────────

/// Whether nothing of it needs a look this frame. Nothing does in a game for
/// one that says nothing of its controllers, so it costs that game nothing.
fn isQuiet(self: *Session) bool {
    const state = &self.pads;
    return !self.input_rows.pads.feels and !self.input_rows.pads.moves and !state.spoke and
        self.input_map.pads.lights.count == 0 and self.controllers.players == 1 and
        player_ops.optionOf(self, 1, .pad_light) != 0;
}

/// **The end of a stepped frame**: every controller here is told what is not
/// as it was told. What a script or a row asked for in the frame is in it.
pub fn settle(self: *Session) void {
    if (isQuiet(self)) return;
    const state = &self.pads;
    const match = controller_ops.matchPlayer(self);
    const here: usize = controller_ops.localPlayers(self);
    for (1..here + 1) |slot| {
        const player = playerAt(match, @intCast(slot));
        const pair = pairOf(self, @intCast(slot), player);
        const before = &state.feels[player - 1];
        if (before.eql(&pair)) continue;
        before.* = pair;
        state.spoke = true;
        noteFeels(self, player, &pair);
    }
    if (self.haptics) |device| tell(self, device, match);
    // A light was up for this frame, the one it was asked in too.
    for (1..here + 1) |slot| state.lights[playerAt(match, @intCast(slot)) - 1].step(Session.fixed_dt);
}

/// Each controller, of what it does not know yet.
fn tell(self: *Session, device: haptics.Device, match: ?u8) void {
    const rows = self.controllers.slice();
    for (rows, self.pads.told[0..rows.len]) |*row, *told| {
        if (!row.connected or row.id.handle == 0) {
            // The same one back has forgotten all of it.
            told.* = .{};
            continue;
        }
        if (told.handle != row.id.handle) told.* = .{ .handle = row.id.handle };
        const slot = if (match != null) 1 else row.player;
        var wanted = wantedOf(self, slot, match);
        // It counted somebody while more people played.
        if (wanted.player == 0 and slot != 0 and told.player > 1) wanted.player = slot;
        const next = wanted.with(row.id.handle, told);
        if (std.meta.eql(told.*, next)) continue;
        const index = device.indexOf(row.id.handle) orelse continue;
        self.pads.spoke = true;
        if (!told.feels.eql(&next.feels)) device.feelAt(index, &next.feels);
        if (!std.meta.eql(told.light, next.light)) device.lightAt(index, next.light);
        if (told.player != next.player) device.playerAt(index, next.player);
        if (told.motion != next.motion) device.motionAt(index, next.motion);
        told.* = next;
    }
}

fn playerAt(match: ?u8, slot: u8) u8 {
    return std.math.clamp(match orelse slot, 1, max_players);
}

const Wanted = struct {
    feels: trigger_feel.Pair = .{},
    light: ?pad_light.Color = null,
    /// 0: nobody says whose it is.
    player: u8 = 0,
    motion: bool = false,

    /// What a controller knows once it was told.
    fn with(self: *const Wanted, handle: u64, told: *const Told) Told {
        return .{
            .handle = handle,
            .feels = if (told.feels.eql(&self.feels)) told.feels else self.feels,
            .light = self.light,
            .player = if (self.player == 0) told.player else self.player,
            .motion = self.motion,
        };
    }
};

/// What the controller of the person in `slot` here is to be told; 0 is nobody.
fn wantedOf(self: *Session, slot: u8, match: ?u8) Wanted {
    if (slot == 0) return .{};
    const player = playerAt(match, slot);
    return .{
        .feels = self.pads.feels[player - 1],
        .light = lightOf(self, slot, player),
        // One person's controllers are nobody else's: no light counts them.
        .player = if (match == null and self.controllers.players > 1) slot else 0,
        .motion = self.input_rows.pads.moving[slot - 1],
    };
}

/// How player `player`'s triggers feel now: as their actions say while the
/// game has the input, and like any others while a menu does.
fn pairOf(self: *Session, slot: u8, player: u8) trigger_feel.Pair {
    if (!self.input_map.haptics or self.screens.capturesInput()) return .{};
    if (!self.input_rows.pads.feels and self.pads.said.count == 0) return .{};
    if (player_ops.optionOf(self, slot, .pad_triggers) == 0) return .{};
    return trigger_feel.pairOf(player_ops.mapOf(self, slot), input_ops.contextsOn(self, player), &self.pads.said, player);
}

fn lightOf(self: *Session, slot: u8, player: u8) ?pad_light.Color {
    if (player_ops.optionOf(self, slot, .pad_light) == 0) return @splat(0);
    const light = &self.pads.lights[player - 1];
    const own = light.steady orelse self.input_map.pads.lights.of(player);
    const flash = light.flash orelse return own;
    // As much of a flash as the player wants of any.
    const share = player_ops.optionOf(self, slot, .flash);
    if (share <= 0) return own;
    return mixed(own orelse @splat(0), flash, share);
}

fn mixed(from: pad_light.Color, to: pad_light.Color, share: f32) pad_light.Color {
    var out: pad_light.Color = undefined;
    for (&out, from, to) |*part, start, end| {
        const low: f32 = @floatFromInt(start);
        const high: f32 = @floatFromInt(end);
        part.* = @intFromFloat(@round(std.math.lerp(low, high, std.math.clamp(share, 0, 1))));
    }
    return out;
}

pub fn scriptHook(self: *Session) scripting.ScriptRuntime.PadHook {
    return .{ .ctx = self, .feel = scriptFeel, .light = scriptLight };
}

fn scriptFeel(ctx: *anyopaque, player: u8, action: []const u8, feel: ?trigger_feel.Feel) ?[]const u8 {
    const self: *Session = @ptrCast(@alignCast(ctx));
    return sayFeel(self, hereIfNone(self, player), action, feel);
}

fn scriptLight(ctx: *anyopaque, entity: ?Entity, player: u8, ask: pad_light.Ask) void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const name = if (entity) |one| self.world.getName(one) orelse "" else "";
    askLight(self, hereIfNone(self, player), ask, entity, name, .script);
}

/// Player 0 is whoever plays at this machine: one, or a match's own.
fn hereIfNone(self: *const Session, player: u8) u8 {
    return if (player != 0) player else controller_ops.matchPlayer(self) orelse 1;
}

/// `zigame.input.feel`: how the trigger behind `action` feels for a player
/// from now on; null is as the project says. The reason when it cannot be.
pub fn sayFeel(self: *Session, player: u8, action: []const u8, feel: ?trigger_feel.Feel) ?[]const u8 {
    if (player < 1 or player > max_players) return haptics.Rumble.Problem.player_out_of_range.describe();
    const found = self.input_map.find(action) orelse return "the input map has no action called that";
    if (!self.pads.said.set(player, found.getName(), feel)) return std.fmt.comptimePrint("{d} actions at once have a feel from a script, and there is no room for more", .{trigger_feel.Said.max_rows});
    self.pads.spoke = true;
    return null;
}

/// **A light, from any door** (docs/PROJECT_FORMAT.md -> "The light"): the row
/// of the trace, and the colour, which the end of the frame sends.
pub fn askLight(self: *Session, player: u8, ask: pad_light.Ask, entity: ?Entity, name: []const u8, source: haptics.Source) void {
    if (player < 1 or player > max_players) return;
    var buffer: [7]u8 = undefined;
    const color = if (ask.color) |wanted| pad_light.write(wanted, &buffer) else "";
    self.event_log.recordFmt(.pad, entity, name, "{{\"player\":{d},\"light\":\"{s}\",\"seconds\":{d},\"from\":\"{s}\"}}", .{ player, color, haptics.thousandths(ask.seconds), @tagName(source) });
    self.pads.lights[player - 1].ask(ask);
    self.pads.spoke = true;
}

/// A `pad_light` row. One `check` would refuse is said and left out.
pub fn reactionLight(ctx: *anyopaque, world: *const World, entity: Entity, value: []const u8) void {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const ask = pad_light.parseAsk(value) orelse {
        log.warn("reaction: pad_light \"{s}\": {s}", .{ value, pad_light.what_it_is });
        return;
    };
    const name = world.getName(entity) orelse "";
    // A screen's widget is nobody in the game's own world.
    const here = world == &self.world;
    const player = (if (here) input_ops.playerOf(self, entity) else null) orelse controller_ops.matchPlayer(self) orelse 1;
    askLight(self, player, ask, if (here) entity else null, name, .reaction);
}

fn noteFeels(self: *Session, player: u8, pair: *const trigger_feel.Pair) void {
    var buffer: [events.max_detail_len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    writeFeels(&writer, player, pair) catch return;
    self.event_log.record(.pad, null, "", writer.buffered());
}

fn writeFeels(writer: *std.Io.Writer, player: u8, pair: *const trigger_feel.Pair) !void {
    var jws: std.json.Stringify = .{ .writer = writer };
    try jws.beginObject();
    try jws.objectField("player");
    try jws.write(player);
    inline for (.{ "left", "right" }) |side| {
        try jws.objectField(side);
        const feel = &@field(pair, side);
        try trigger_feel.write(&jws, if (feel.isNone()) &.{} else feel);
    }
    try jws.endObject();
}

/// **Every controller as it was before the game**: at Stop, at a scene load,
/// and before the host takes its controllers away.
pub fn letGo(self: *Session) void {
    const state = &self.pads;
    const spoke = state.spoke;
    state.* = .{};
    if (!spoke) return;
    const device = self.haptics orelse return;
    for (0..device.count()) |index| {
        device.feelAt(index, &.{});
        device.lightAt(index, null);
        device.motionAt(index, false);
    }
}

test {
    _ = @import("pad_ops_tests.zig");
}
