//! **Whose controller is whose** (docs/PROJECT_FORMAT.md → "Gamepads"): the
//! session's end of `runtime/local_players.zig` — the `controllers` op, what a
//! script asks, the events a game hears when one comes or goes, and what a
//! network match changes.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const harness = @import("../harness/harness.zig");
const join_ops = @import("join_ops.zig");
const lost_pad_ops = @import("lost_pad_ops.zig");
const local_players = @import("../runtime/local_players.zig");
const join = @import("../runtime/join.zig");
const action_map = @import("../runtime/action_map.zig");
const scripting = @import("../scripting/scripting.zig");
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

/// The events a game hears (`zigame.on`, a reaction row's `custom` event), their
/// value the controller's number.
pub const joined_event = "controller_joined";
pub const left_event = "controller_left";
/// The two a game hears when a person comes in or goes as it runs
/// (`input.drop_in`), their value the player's number.
pub const player_joined_event = "player_joined";
pub const player_left_event = "player_left";

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// **In a network match, the player this machine is** (1 before the host says);
/// null outside one. A match's players are its peers: every controller here is
/// this machine's one player's, and the game is told of none of them, or two
/// peers' scripts would run differently.
pub fn matchPlayer(self: *const Session) ?u8 {
    if (self.net_live) |live| return @max(live.net.local_slot, 1);
    return if (self.input_source == .network) 1 else null;
}

/// How many people play at this machine, as everything that asks should see it.
pub fn localPlayers(self: *const Session) u8 {
    return if (matchPlayer(self) != null) 1 else self.controllers.players;
}

/// Stop: the next Play starts with the project's own number of players, and
/// without the controllers only a play test or a replay plugged in.
pub fn runEnded(self: *Session) void {
    self.controllers.forgetPretend();
    self.controllers.setPlayers(self.input_map.local_players);
    self.controllers_heard = null;
    self.players_heard = null;
}

/// The project's number of players was read again, and whether they join as the
/// game runs: a new one counts.
pub fn projectPlayers(self: *Session, before: u8) void {
    if (self.input_map.local_players != before) self.controllers.setPlayers(self.input_map.local_players);
    self.controllers.dealIfChanged();
}

/// A controller's row out of a replay or a play test (`harness.input.Kind`):
/// `hold` and `release` are a row as it was recorded; `press` plugs one in and
/// lets the table seat it, and a `release` with no name unplugs one.
pub fn submit(self: *Session, request: harness.input.Request) harness.input.Error!void {
    // The keyboard's seat (`local_players.Recorded`): number 0, the player it
    // drives after a join screen.
    if (request.value == 0 and request.phase == .hold) {
        if (request.player > self.controllers.players) return error.UnknownInput;
        // A hand of a split keyboard is named by its prefix (`p1_`).
        if (request.name.len != 0 and !std.mem.eql(u8, request.name, join.keyboard_name)) {
            if (!self.controllers.putHand(request.name, request.player)) return error.UnknownInput;
            return;
        }
        self.controllers.keyboard = request.player;
        return;
    }
    const number: usize = if (request.value >= 1 and request.value <= local_players.max_controllers)
        @intFromFloat(request.value)
    else if (request.phase == .press)
        0
    else
        return error.UnknownInput;
    const done = switch (request.phase) {
        .press => self.controllers.plugIn(.{ .key = local_players.keyFor(request.name) }, request.name) != null,
        .hold => self.controllers.put(number, request.name, request.player, true),
        .release => if (request.name.len == 0)
            self.controllers.unplug(number)
        else
            self.controllers.put(number, request.name, request.player, false),
    };
    if (!done) return error.UnknownInput;
    if (request.in_use) self.controllers.rows[number - 1].in_use = true;
}

/// At the start of a step: tell the game of a controller that came or went
/// since the last one. What was plugged in as Play began is not news.
pub fn tick(self: *Session) void {
    var now: [local_players.max_controllers]bool = @splat(false);
    for (self.controllers.slice(), 0..) |*row, index| now[index] = row.connected;
    const heard = self.controllers_heard orelse now;
    self.controllers_heard = now;
    if (matchPlayer(self) != null) return;
    for (heard, now, 1..) |before, after, number| {
        if (before != after) tell(self, if (after) joined_event else left_event, number);
    }
    tellPlayers(self);
}

fn tell(self: *Session, name: []const u8, number: usize) void {
    var event = components.event_bus.Event{ .kind = .custom, .number = @floatFromInt(number) };
    event.setName(name);
    // The start of a step, so "next" is this one (`Bus.beginFrame`).
    self.bus.emitNextFrame(event);
}

/// Who came in and who went since the last step, in a game people join as it
/// runs. Whoever is in as it begins, or came by the join screen
/// (`players_joined`), is not news, and nobody has left while the game waits
/// for their controller (`lost_pad_ops`).
fn tellPlayers(self: *Session) void {
    if (!self.controllers.dropsIn() or self.controllers.joining) {
        self.players_heard = null;
        return;
    }
    var now: [local_players.max_players]bool = @splat(false);
    for (now[0..@min(self.controllers.players, now.len)], 1..) |*here, player| {
        here.* = self.controllers.holder(@intCast(player)) != null or lost_pad_ops.isWaitingFor(self, @intCast(player));
    }
    const heard = self.players_heard orelse now;
    self.players_heard = now;
    for (heard, now, 1..) |before, after, player| {
        if (before == after) continue;
        const name = if (after) player_joined_event else player_left_event;
        tell(self, name, player);
        self.event_log.recordFmt(.script_event, null, "", "{{\"event\":\"{s}\",\"player\":{d}}}", .{ name, player });
    }
}

/// Keep the list true to the host's devices while no game is running; a running
/// one is kept by its host's frame (`sdl_keys.collectPlayers`), where it is
/// recorded.
pub fn refresh(self: *Session) void {
    if (self.play_state == .playing) return;
    if (self.haptics) |device| self.controllers.sync(device);
}

// ─── The op ─────────────────────────────────────────────────────────────────

/// `controllers`: whose each one is, after moving one if it is asked to. Caller
/// frees with `freeControllers`.
pub fn opControllers(ctx: *anyopaque, allocator: Allocator, request: api.ControllersRequest) api.Error!api.ControllersResult {
    const self = from(ctx);
    refresh(self);
    if ((request.controller == null) != (request.player == null)) {
        log.err("controllers: name the controller and the player", .{});
        return error.InvalidJson;
    }
    if (request.controller) |number| {
        if (!self.controllers.move(number, request.player.?)) {
            log.err("controllers: there are {d} controllers and {d} local players; cannot give controller {d} to player {d}", .{ self.controllers.count, self.controllers.players, number, request.player.? });
            return error.NotFound;
        }
    }
    if (request.join) |ask| switch (ask) {
        .open => if (!join_ops.ask(self)) {
            log.err("controllers: the join screen needs two or more local players and no network match", .{});
            return error.InvalidField;
        },
        .close => self.controllers.endJoin(),
    };
    if (request.press) |device| {
        if (!self.controllers.pressJoin(device, request.button)) {
            log.err("controllers: {s}", .{if (self.controllers.joining)
                "no such device: 0 is the keyboard, 1 and up the controllers plugged in"
            else if (self.controllers.dropsIn())
                "nobody joined: that device plays already, there is no such one, every place is taken, or the button joins nobody (join_actions)"
            else
                "no join screen is up (join: open puts one up), and nobody joins this game as it runs (drop_in)"});
            return error.NotFound;
        }
    }
    const rows = try allocator.alloc(api.ControllerInfo, self.controllers.count);
    var filled: usize = 0;
    errdefer {
        for (rows[0..filled]) |row| allocator.free(row.name);
        allocator.free(rows);
    }
    const match = matchPlayer(self);
    for (self.controllers.slice(), rows, 1..) |*row, *out, number| {
        out.* = .{
            .number = @intCast(number),
            .name = try allocator.dupe(u8, row.name()),
            .player = match orelse row.player,
            .connected = row.connected,
        };
        filled += 1;
    }
    const map = self.controllers.bindings;
    const hands = try allocator.alloc(api.KeyboardHand, @min(map.hand_count, action_map.max_hands));
    var named: usize = 0;
    errdefer {
        for (hands[0..named]) |hand| freeHand(allocator, hand);
        allocator.free(hands);
    }
    for (hands, 0..) |*out, hand| {
        const prefix = try allocator.dupe(u8, map.handPrefix(hand));
        errdefer allocator.free(prefix);
        out.* = .{
            .prefix = prefix,
            .name = try allocator.dupe(u8, map.handName(hand)),
            .player = if (match != null or !self.controllers.split) 0 else self.controllers.hands[hand],
        };
        named += 1;
    }
    return .{
        .hands = hands,
        .local_players = localPlayers(self),
        .in_match = match != null,
        .controllers = rows,
        .keyboard = match orelse self.controllers.keyboard,
        .joining = match == null and self.controllers.joining,
        .join_screen = self.input_map.join_screen,
        .join_minimum = self.input_map.join_minimum,
    };
}

/// Free a `controllers` result.
pub fn freeControllers(allocator: Allocator, result: api.ControllersResult) void {
    for (result.controllers) |row| allocator.free(row.name);
    allocator.free(result.controllers);
    for (result.hands) |hand| freeHand(allocator, hand);
    allocator.free(result.hands);
}

fn freeHand(allocator: Allocator, hand: api.KeyboardHand) void {
    allocator.free(hand.prefix);
    allocator.free(hand.name);
}

// ─── What a script asks (`zigame.input.*`) ──────────────────────────────────

/// The scripts' hook `openWith` installs.
pub fn scriptHook(self: *Session) scripting.ScriptRuntime.ControllersHook {
    return .{
        .ctx = self,
        .players = scriptPlayers,
        .setPlayers = scriptSetPlayers,
        .at = scriptAt,
        .move = scriptMove,
        .seat = join_ops.scriptSeat,
        .joining = join_ops.scriptJoining,
        .join = join_ops.scriptJoin,
        .leave = scriptLeave,
    };
}

fn scriptPlayers(ctx: *anyopaque) u8 {
    return localPlayers(from(ctx));
}

fn scriptSetPlayers(ctx: *anyopaque, players: u8) void {
    const self = from(ctx);
    if (matchPlayer(self) != null) return;
    const before = self.controllers.players;
    self.controllers.setPlayers(players);
    // A game that went from one player to more seats them on the join screen.
    join_ops.playersChanged(self, before);
}

fn scriptAt(ctx: *anyopaque, index: usize) ?local_players.Controller {
    const self = from(ctx);
    if (matchPlayer(self) != null or index >= self.controllers.count) return null;
    return self.controllers.rows[index];
}

fn scriptMove(ctx: *anyopaque, number: usize, player: u8) bool {
    const self = from(ctx);
    return matchPlayer(self) == null and self.controllers.move(number, player);
}

fn scriptLeave(ctx: *anyopaque, player: u8) bool {
    const self = from(ctx);
    return matchPlayer(self) == null and self.controllers.vacate(player);
}

test {
    _ = @import("controller_ops_tests.zig");
}
