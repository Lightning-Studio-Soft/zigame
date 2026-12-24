//! **A controller that is gone** (docs/PROJECT_FORMAT.md → "A controller that
//! is gone"): with `"lost_controller": "pause"` the game waits when the
//! controller of somebody who plays goes away, on a screen that says whose it
//! is. It comes back, another one takes its place, or somebody presses Go on.
//!
//! One that lay on the table is missed by nobody: it has to be the one its
//! player used last (`local_players.Controller.in_use`), and the last thing
//! they touched. Both come from what the hosts read and a recording holds, so
//! a replay waits on the same frames. A network match never waits: its other
//! machines would not.
//!
//! **How it looks** is `ui/lost_controller_screen.json`, drawn in the game's
//! own theme and with the words of its `strings.json` (`lost_controller.…`). A
//! game that lists a screen called `lost_controller` has that one instead, and
//! the widgets it calls `Lost` and `Hint` are filled in.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const controller_ops = @import("controller_ops.zig");
const device_ops = @import("device_ops.zig");
const components = @import("../components/mod.zig");
const engine_screens = @import("engine_screens.zig");
const player_ops = @import("player_ops.zig");
const screen_ops = @import("screen_ops.zig");
const local_players = @import("../runtime/local_players.zig");
const ui = @import("../ui/mod.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

/// What the screen answers to.
pub const screen_name = "lost_controller";
const engine_screen: engine_screens.Screen = .{ .name = screen_name, .path = "zigame:lost_controller", .json = @embedFile("../ui/lost_controller_screen.json") };

/// Frames in which a press is no answer to the screen yet: it was meant for the
/// game, and the hand that made it has not seen what came up.
const deaf_frames: u32 = 30;

const max_players = local_players.max_players;
/// A bit for each player, the first for player 1.
const Players = std.StaticBitSet(max_players);

/// One per `Session`; Stop forgets it.
pub const State = struct {
    /// Which controllers were plugged in at the last step, in their order.
    there: [local_players.max_controllers]bool = @splat(false),
    /// Whose controller the screen is about.
    about: Players = .empty,
    /// The controller each of them misses, by its number.
    missed: [max_players]u8 = @splat(0),
    /// Of those, who has another one that drives them too: only the one they
    /// had in their hands is back when it is back.
    spare: Players = .empty,
    /// Frames the screen has been up; 0 while it is not.
    up: u32 = 0,
};

/// Once a step, before the controllers' news, so that nobody hears of a player
/// who left while the game waits for them.
pub fn tick(self: *Session) void {
    const state = &self.lost_pad;
    var gone: [local_players.max_controllers]bool = @splat(false);
    for (&gone, &state.there, 0..) |*left, *there, index| {
        const here = index < self.controllers.count and self.controllers.rows[index].connected;
        left.* = there.* and !here;
        there.* = here;
    }
    if (self.input_map.pads.lost != .pause or controller_ops.matchPlayer(self) != null or self.controllers.joining) return drop(self);
    for (gone, 1..) |left, number| {
        if (left) miss(self, number);
    }
    if (state.about.count() == 0) return;
    const instance = self.screens.find(screen_name) orelse up: {
        // Somebody pressed Go on, or a script took it down.
        if (state.up != 0) return drop(self);
        break :up show(self) catch |err| {
            log.warn("the screen for a lost controller did not come up ({s}); the game goes on", .{@errorName(err)});
            return drop(self);
        };
    };
    state.up +|= 1;
    fill(self, instance, state.about);
}

/// Controller `number` went: whether the player it drove misses it.
fn miss(self: *Session, number: usize) void {
    const row = &self.controllers.rows[number - 1];
    if (row.player == 0 or row.player > self.controllers.players) return;
    const has_another = self.controllers.drives(row.player);
    const in_hand = switch (device_ops.lastOf(self, row.player)) {
        // A play test's presses, and an older recording, name no controller.
        .pad => row.in_use or !has_another,
        // It took a place on the join screen, and nothing since.
        .none => row.in_use,
        .keyboard, .touch => false,
    };
    if (!in_hand) return;
    const state = &self.lost_pad;
    state.about.set(row.player - 1);
    state.missed[row.player - 1] = @intCast(number);
    state.spare.setValue(row.player - 1, has_another);
}

/// Whether player `index + 1` is still without what they had.
fn isGone(self: *const Session, index: usize) bool {
    const state = &self.lost_pad;
    const missed = state.missed[index];
    if (missed != 0 and self.controllers.rows[missed - 1].connected) return false;
    return state.spare.isSet(index) or !self.controllers.drives(@intCast(index + 1));
}

/// Nobody misses one: no screen of it.
fn drop(self: *Session) void {
    const state = &self.lost_pad;
    if (state.up != 0) _ = screen_ops.hideScreenNamed(self, screen_name);
    state.about = .empty;
    state.up = 0;
}

/// Stop: the next run misses nothing.
pub fn runEnded(self: *Session) void {
    self.lost_pad = .{};
}

/// Whether player `player`'s place is kept for them: the game waits for their
/// controller.
pub fn isWaitingFor(self: *const Session, player: u8) bool {
    return player >= 1 and player <= max_players and self.lost_pad.about.isSet(player - 1);
}

/// What the menus hear of a press while the screen has only just come up.
pub fn swallow(self: *const Session, input: ui.stack.Input) ui.stack.Input {
    const state = &self.lost_pad;
    if (state.up == 0 or state.up > deaf_frames) return input;
    const front = self.screens.front() orelse return input;
    if (!std.mem.eql(u8, front.name(), screen_name)) return input;
    var out = input;
    out.accept = false;
    out.back = false;
    out.click = false;
    return out;
}

/// Whether `name` means the engine's own screen in this scene.
pub fn isEngineScreen(self: *Session, name: []const u8) bool {
    return std.mem.eql(u8, name, screen_name) and engine_screens.isOurs(self, name);
}

/// The screen up, the game's own if it has one.
fn show(self: *Session) api.Error!*ui.Instance {
    if (isEngineScreen(self, screen_name)) return showEngine(self);
    try screen_ops.showScreenNamed(self, screen_name, false);
    return self.screens.find(screen_name) orelse error.NotFound;
}

/// The engine's own, up. Asked for by name with nobody missing one (a look at
/// it), it is about player 1.
pub fn showEngine(self: *Session) api.Error!*ui.Instance {
    const instance = try engine_screens.put(self, engine_screen);
    fill(self, instance, aboutOrFirst(self));
    engine_screens.raise(self, instance);
    return instance;
}

/// **The engine's screen in a world of its own, for measuring** (`zigame screen
/// <p> layout lost_controller`); the caller closes it.
pub fn openScratch(self: *Session) api.Error!*ui.Instance {
    const instance = try engine_screens.scratch(self, engine_screen);
    fill(self, instance, aboutOrFirst(self));
    return instance;
}

fn aboutOrFirst(self: *const Session) Players {
    if (self.lost_pad.about.count() != 0) return self.lost_pad.about;
    var first: Players = .empty;
    first.set(0);
    return first;
}

/// How wide a letter of the widest of our fonts is and how far apart two lines
/// are, in their size: what a line is measured with where nobody has a font.
const letter_width: f32 = 0.62;
const line_height: f32 = 1.35;
/// How much of the panel a line may be wide, and what stands under them.
const line_share: f32 = 0.9;
const button_height: f32 = 64;

/// **As many rows for each line as it needs in a window this wide**, in the
/// screen's own pixels, and the panel as tall as they are: a heading for a wide
/// window is two lines on an upright one, in any language. A game's own screen
/// is as its maker made it.
pub fn fit(instance: *ui.Instance, wide: f32) void {
    if (!std.mem.eql(u8, instance.path(), engine_screen.path)) return;
    const world = &instance.world;
    const panel = world.getComponentMut(engine_screens.find(world, "Backdrop") orelse return, components.Panel) orelse return;
    const room = @max(wide - 2 * panel.padding, 1) * line_share;
    var tall = 2 * panel.padding + button_height;
    for ([_][]const u8{ "Heading", "Lost", "Hint" }) |name| {
        const text = world.getComponentMut(engine_screens.find(world, name) orelse continue, components.Text) orelse continue;
        const letters = std.unicode.utf8CountCodepoints(text.getText()) catch text.getText().len;
        const rows = std.math.clamp(@ceil(@as(f32, @floatFromInt(letters)) * letter_width * text.text_size / room), 1, 6);
        text.size[1] = @ceil(rows * line_height * text.text_size);
        tall += text.size[1] + panel.gap;
    }
    panel.size[1] = tall;
}

/// Whose it is, and what to do about it. `about` is everybody the screen came
/// up for.
fn fill(self: *Session, instance: *ui.Instance, about: Players) void {
    const world = &instance.world;
    const words = player_ops.words(self);
    const players = self.controllers.players;
    var missing: Players = .empty;
    for (0..max_players) |index| missing.setValue(index, about.isSet(index) and (self.lost_pad.about.count() == 0 or isGone(self, index)));
    const gone = missing.count() != 0;
    if (engine_screens.isOurs(self, screen_name)) {
        inline for (.{ .{ "Heading", "title", "Controller disconnected" }, .{ "GoOn", "go_on", "Go on" } }) |line| {
            if (engine_screens.find(world, line[0])) |entity| engine_screens.setWords(world, entity, words.say(screen_name ++ "." ++ line[1], line[2]));
        }
    }
    const whose = if (gone) missing else about;
    const said = if (gone) switch (whose.count()) {
        1 => if (players == 1) words.say(screen_name ++ ".yours", "Your controller is gone.") else words.say(screen_name ++ ".one", "Player {player}'s controller is gone."),
        else => words.say(screen_name ++ ".several", "The controllers of players {player} are gone."),
    } else switch (whose.count()) {
        1 => if (players == 1) words.say(screen_name ++ ".yours_back", "Your controller is back.") else words.say(screen_name ++ ".one_back", "Player {player}'s controller is back."),
        else => words.say(screen_name ++ ".several_back", "The controllers of players {player} are back."),
    };
    var numbers: [3 * max_players]u8 = undefined;
    var line: [256]u8 = undefined;
    if (engine_screens.find(world, "Lost")) |entity| engine_screens.setWords(world, entity, put(&line, said, playerNumbers(whose, &numbers)));
    if (engine_screens.find(world, "Hint")) |entity| {
        // Once it is back there is nothing left to do but to go on.
        engine_screens.setWords(world, entity, if (gone) words.say(screen_name ++ ".hint", "Plug it in, switch it on, or take another one.") else "");
    }
}

/// `2`, or `2, 3`.
fn playerNumbers(players: Players, buffer: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    var each = players.iterator(.{});
    while (each.next()) |index| writer.print("{s}{d}", .{ if (writer.end == 0) "" else ", ", index + 1 }) catch break;
    return writer.buffered();
}

/// `said` with the players where it says `{player}`; as it is when that does
/// not fit.
fn put(buffer: []u8, said: []const u8, players: []const u8) []const u8 {
    const slot = "{player}";
    const at = std.mem.indexOf(u8, said, slot) orelse return said;
    return std.fmt.bufPrint(buffer, "{s}{s}{s}", .{ said[0..at], players, said[at + slot.len ..] }) catch said;
}

test {
    _ = @import("lost_pad_ops_tests.zig");
}
