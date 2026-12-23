//! **Controllers** — SDL3 gamepads, into the same `HostInput` a keyboard fills
//! (docs/PROJECT_FORMAT.md → "Input map").
//!
//! One `Gamepads` value per host. `poll` does three things, in this order:
//!
//! 1. **Enumeration and hot-plug.** `SDL_GetGamepads` is asked once every
//!    `rescan_frames` frames, so a controller plugged in mid-game starts
//!    working within a fraction of a second and one unplugged stops reporting.
//!    Polling rather than events because the host's event loop belongs to the
//!    host — the editor's is dvui's — and a controller must work in both
//!    without either growing a case for it.
//! 2. **Buttons** → the held set, by SDL's position names (`south`, `dpright`,
//!    `start`), which is exactly what a binding in `project.json` spells.
//! 3. **Axes** → `leftx`, `lefty`, `rightx`, `righty`, `lefttrigger`,
//!    `righttrigger`, each `-1 … 1` (a trigger is `0 … 1`).
//!
//! Nothing here knows what an action is: the session's `ActionMap` turns these
//! raw names into the game's own vocabulary once per stepped frame, so a test
//! that injects `leftx` and a real thumb on a stick take the identical path.
//!
//! **Whose a controller is** is decided in the core tier too
//! (`runtime/local_players.zig`): every pad is player 1 until the game has more
//! people at this machine, and then each drives its own.
//!
//! **Rumble goes the other way** (docs/PROJECT_FORMAT.md → "Rumble"). `device`
//! hands the session these same controllers as a `haptics.Device`: how many,
//! what each is called, and `SDL_RumbleGamepad` on one of them. Which pads a
//! request reaches, and the motor numbers, are decided in the core tier
//! (`runtime/haptics.zig`); this file only forwards — through `send`, the one
//! function that touches a motor, which a test swaps to prove what arrives
//! without a pad on the desk.
//!
//! **How a trigger pushes back** (`runtime/trigger_feel.zig`) is told once and
//! kept here: `pollPlayers` sends it to a DualSense when it changes, and moves
//! the small motors of the triggers that only shake, frame by frame. While the
//! game's window is not in front the triggers are let go.
const std = @import("std");
const sdl3 = @import("sdl3");
const window_sdl3 = @import("window_sdl3.zig");
const input_map = @import("../runtime/input_map.zig");
const action_map = @import("../runtime/action_map.zig");
const gyro = @import("../runtime/gyro.zig");
const haptics = @import("../runtime/haptics.zig");
const local_players = @import("../runtime/local_players.zig");
const pad_light = @import("../runtime/pad_light.zig");
const trigger_feel = @import("../runtime/trigger_feel.zig");

const log = std.log.scoped(.gamepad);

/// Controllers open at once. More than this and the extras are ignored (with
/// one line in the log).
pub const max_pads: usize = local_players.max_controllers;

/// How often the device list is re-read, in frames. Every quarter of a second
/// at 60 Hz — soon enough that plugging a pad in feels instant, rare enough
/// that it costs nothing.
pub const rescan_frames: u32 = 15;

/// Below this a stick reads as nothing at all, whatever the map's dead zone
/// says. It is not the game's dead zone (that is per action, in the map): it is
/// the hardware's noise floor, and it keeps a worn stick from filling the
/// event trace with movement nobody asked for.
pub const noise_floor: f32 = 0.02;

/// The name every button reports under, in SDL's button order. Position, not
/// vendor: `south` is A on an Xbox pad and Cross on a PlayStation one.
pub const button_names = [_][]const u8{
    "south",      "east",         "west",          "north",
    "back",       "guide",        "start",         "leftstick",
    "rightstick", "leftshoulder", "rightshoulder", "dpup",
    "dpdown",     "dpleft",       "dpright",       "misc1",
    "paddle1",    "paddle2",      "paddle3",       "paddle4",
    "touchpad",
};

/// The buttons polled, in the same order as `button_names`.
const polled_buttons = [_]sdl3.gamepad.Button{
    .south,         .east,          .west,           .north,
    .back,          .guide,         .start,          .left_stick,
    .right_stick,   .left_shoulder, .right_shoulder, .dpad_up,
    .dpad_down,     .dpad_left,     .dpad_right,     .misc1,
    .right_paddle1, .left_paddle1,  .right_paddle2,  .left_paddle2,
    .touchpad,
};

/// The axes polled, and the name each reports under.
const polled_axes = [_]struct { axis: sdl3.gamepad.Axis, name: []const u8 }{
    .{ .axis = .left_x, .name = "leftx" },
    .{ .axis = .left_y, .name = "lefty" },
    .{ .axis = .right_x, .name = "rightx" },
    .{ .axis = .right_y, .name = "righty" },
    .{ .axis = .left_trigger, .name = "lefttrigger" },
    .{ .axis = .right_trigger, .name = "righttrigger" },
};

comptime {
    std.debug.assert(button_names.len == polled_buttons.len);
    // The map validates a binding against the same vocabulary this reports, so
    // the two lists must not drift.
    std.debug.assert(action_map.gamepad_buttons.len == button_names.len);
    std.debug.assert(action_map.gamepad_axes.len == polled_axes.len);
}

/// One SDL hint and the value it is set to.
pub const Hint = struct { name: sdl3.hints.Type, value: [:0]const u8 };

/// **The SDL hints the controllers start under**, set before the gamepad
/// subsystem starts (`Gamepads.init`).
///
/// - `joystick_allow_background_events = 1`: SDL keeps every controller's
///   state current while no window of ours has the focus. Its default drops
///   background input except a return to centre — and XInput reports a Y
///   stick at rest as -1 (SDL reads XInput's Y inverted) against a centre SDL
///   takes to be 0, so a stick let go in the background was not a return to
///   centre and stayed held when the game came back: the character kept
///   walking down. Whether the game may READ a controller in the background
///   is `poll`'s rule, not SDL's.
pub const sdl_hints = [_]Hint{
    .{ .name = .joystick_allow_background_events, .value = "1" },
};

const Open = struct {
    id: sdl3.joystick.Id,
    pad: sdl3.gamepad.Gamepad,
    /// What is the same when it is plugged in again (`deviceKey`).
    key: u64,
    /// Its triggers can hold back (a DualSense); others' can only shake.
    resists: bool = false,
    /// How the game wants them to feel, and what they were told last.
    feel: trigger_feel.Pair = .{},
    felt: trigger_feel.Pair = .{},
    imitation: [2]trigger_feel.Imitation = @splat(.{}),
    /// How hard the motors in the triggers shake for a feel, and for how many
    /// more polls they need no other word.
    shaking: [2]u16 = @splat(0),
    fresh: u8 = 0,
    /// A rumble shook them last.
    rumbled: bool = false,
    /// Its light was given a colour.
    lit: bool = false,
    /// It is asked how it turns, and since when it has said so.
    moving: bool = false,
    turned: gyro.Gyro = .{},
    read_at: u64 = 0,

    /// How far trigger `side` is pulled, 0 to 1.
    fn pull(self: *const Open, side: usize) f32 {
        return @max(normalize(self.pad.getAxis(if (side == 0) .left_trigger else .right_trigger)), 0);
    }

    /// One poll of what its triggers feel like.
    fn stepFeel(self: *Open, in_front: bool) void {
        const wanted: trigger_feel.Pair = if (in_front) self.feel else .{};
        if (self.resists) {
            if (self.felt.eql(&wanted)) return;
            self.felt = wanted;
            const bytes = trigger_feel.packet(&wanted);
            self.pad.sendEffect(&bytes) catch {};
            return;
        }
        if (wanted.isNone() and self.shaking[0] == 0 and self.shaking[1] == 0) return;
        var level: [2]u16 = undefined;
        for (&level, &self.imitation, [_]*const trigger_feel.Feel{ &wanted.left, &wanted.right }, 0..) |*out, *one, feel, side| {
            out.* = haptics.level(one.step(feel, self.pull(side)));
        }
        self.fresh -|= 1;
        const same = level[0] == self.shaking[0] and level[1] == self.shaking[1];
        if (same and (self.fresh != 0 or level[0] == 0 and level[1] == 0)) return;
        self.shaking = level;
        self.fresh = shake_polls;
        self.pad.rumbleTriggers(level[0], level[1], shake_ms) catch {};
    }

    /// Its light the colour it was given, or the dim blue it had.
    fn setLight(self: *Open, color: ?pad_light.Color) void {
        if (color == null and !self.lit) return;
        self.lit = color != null;
        const shown = color orelse own_light;
        self.pad.setLed(shown[0], shown[1], shown[2]) catch {};
    }

    /// Whether it says how it turns. One that cannot never does.
    fn setMotion(self: *Open, on: bool) void {
        if (self.moving == on or on and !self.pad.hasSensor(.gyroscope)) return;
        self.pad.setSensorEnabled(.gyroscope, on) catch return;
        self.moving = on;
        self.turned = .{};
        self.read_at = 0;
    }

    fn readMotion(self: *Open, out: *input_map.HostInput) void {
        if (!self.moving) return;
        const now = sdl3.timer.getNanosecondsSinceInit();
        const since: f32 = if (self.read_at == 0) 0 else @floatFromInt(now -| self.read_at);
        self.read_at = now;
        var rates: [3]f32 = undefined;
        self.pad.getSensorData(.gyroscope, &rates) catch return;
        const turn = self.turned.step(rates, since / std.time.ns_per_s);
        if (turn[0] != 0) out.setAxis(gyro.x_axis, turn[0]);
        if (turn[1] != 0) out.setAxis(gyro.y_axis, turn[1]);
    }

    /// Triggers let go, its own light: what it is left with.
    fn putBack(self: *Open) void {
        self.feel = .{};
        self.stepFeel(false);
        self.setLight(null);
        self.setMotion(false);
    }
};

/// How long the motors of the triggers shake on one word, and after how many
/// polls they get another.
const shake_ms: u32 = 120;
const shake_polls: u8 = 4;

/// The light of a controller nobody gave a colour.
const own_light: pad_light.Color = .{ 0, 0, 64 };

/// **What a controller keeps when it is unplugged and plugged back in**: SDL's
/// GUID (its maker and model) and its serial number where it has one. Two of
/// one model without serials share a key, and the first to come back takes the
/// first place.
fn deviceKey(id: sdl3.joystick.Id, pad: sdl3.gamepad.Gamepad) u64 {
    var hash = std.hash.Wyhash.init(0);
    if (sdl3.gamepad.getGuidForJoystickId(id)) |guid| hash.update(&guid.value.data);
    if (pad.getSerial()) |serial| hash.update(serial);
    return hash.final() | 1;
}

/// Rumble one open controller: SDL's own calls (`SDL_RumbleGamepad`, and
/// `SDL_RumbleGamepadTriggers` for the motors in the triggers when they are to
/// shake or did). A zero `Motors` stops it. False when the pad has no motors
/// (SDL says so).
fn sdlRumble(self: *Gamepads, index: usize, motors: haptics.Motors) bool {
    const entry = &self.open[index];
    var taken = true;
    entry.pad.rumble(motors.low, motors.high, motors.duration_ms) catch {
        taken = false;
    };
    const triggers = motors.left != 0 or motors.right != 0;
    if (!triggers and !entry.rumbled) return taken;
    entry.rumbled = triggers;
    entry.pad.rumbleTriggers(motors.left, motors.right, motors.duration_ms) catch return taken;
    return true;
}

/// Every controller this host has open, and what they are doing.
pub const Gamepads = struct {
    open: [max_pads]Open = undefined,
    count: usize = 0,
    /// **The one call that reaches a motor**, by open index. SDL's by
    /// default; a test replaces it (and `count`) to see exactly what a host
    /// forwards without opening a device.
    send: *const fn (self: *Gamepads, index: usize, motors: haptics.Motors) bool = sdlRumble,
    /// Frames since the device list was last read.
    since_scan: u32 = rescan_frames,
    /// Whether SDL's gamepad subsystem started (false = no controllers, ever).
    started: bool = false,
    /// How many were open the last time it changed, so the log says it once.
    reported: usize = std.math.maxInt(usize),

    /// Start SDL's gamepad subsystem. A host that cannot (no joystick driver,
    /// a headless box) still runs: `poll` then reports nothing.
    pub fn init() Gamepads {
        var self = Gamepads{};
        for (sdl_hints) |hint| sdl3.hints.set(hint.name, hint.value) catch |err| {
            log.warn("SDL hint {s} not set ({s})", .{ @tagName(hint.name), @errorName(err) });
        };
        window_sdl3.startSdl(.{ .gamepad = true }) catch |err| {
            log.warn("gamepads not available ({s}); the keyboard still works", .{@errorName(err)});
            return self;
        };
        self.started = true;
        return self;
    }

    /// Close every controller and stop the subsystem.
    pub fn deinit(self: *Gamepads) void {
        for (self.open[0..self.count]) |*entry| {
            entry.putBack();
            entry.pad.deinit();
        }
        self.count = 0;
        if (self.started) sdl3.quit(.{ .gamepad = true });
        self.started = false;
    }

    /// Keep the device list up (once every `rescan_frames` calls).
    fn scan(self: *Gamepads) void {
        self.since_scan += 1;
        if (self.since_scan < rescan_frames) return;
        self.since_scan = 0;
        self.rescan();
    }

    /// Keep `controllers` true to what is plugged in.
    pub fn syncControllers(self: *Gamepads, controllers: *local_players.Controllers) void {
        if (!self.started) return;
        self.scan();
        controllers.sync(self.device());
    }

    /// **One frame of every controller, each to the player it drives**: the
    /// host's whole controller step. Call it right after the keyboard, before
    /// handing `first` and `others` to the feeds. Nothing is read while
    /// `window_focused` is false (`poll`), but they stay plugged in.
    pub fn pollPlayers(self: *Gamepads, players: local_players.Frame, window_focused: bool) void {
        self.syncControllers(players.controllers);
        if (!self.started) return;
        for (self.open[0..self.count]) |*entry| {
            entry.stepFeel(window_focused);
            if (!window_focused) continue;
            var pad = input_map.HostInput{};
            readPad(entry, &pad);
            entry.readMotion(&pad);
            players.deliver(entry.id.value, &pad);
        }
    }

    /// **One frame of every controller, into `out`**, whoever's they are (the
    /// `/input` sheet). Buttons join the held set, axes are written as
    /// themselves.
    ///
    /// **Nothing while `window_focused` is false** (the host's window does not
    /// have the keyboard focus): a controller drives the game only while its
    /// window is in front, as the keyboard does, so every button and stick
    /// reads released in the background and reads where it really is again
    /// the frame the focus comes back. The device list is still kept up.
    pub fn poll(self: *Gamepads, out: *input_map.HostInput, window_focused: bool) void {
        if (!self.started) return;
        self.scan();
        if (!window_focused) return;
        for (self.open[0..self.count]) |*entry| readPad(entry, out);
    }

    fn readPad(entry: *const Open, out: *input_map.HostInput) void {
        for (polled_buttons, button_names) |button, name| {
            if (entry.pad.getButton(button)) out.add(name);
        }
        for (polled_axes) |axis| {
            const raw = normalize(entry.pad.getAxis(axis.axis));
            if (@abs(raw) < noise_floor) continue;
            out.setAxis(axis.name, raw);
        }
    }

    /// How many controllers are open (the status strip, and the tests).
    pub fn openCount(self: *const Gamepads) usize {
        return self.count;
    }

    /// Rumble open controller `index` (the order `poll` reads them in, which
    /// is the order the `/input` sheet lists them). False past the last one.
    pub fn rumble(self: *Gamepads, index: usize, motors: haptics.Motors) bool {
        if (index >= self.count) return false;
        return self.send(self, index, motors);
    }

    /// How the triggers of open controller `index` feel from now on.
    pub fn feel(self: *Gamepads, index: usize, pair: *const trigger_feel.Pair) void {
        if (index >= self.count or !self.started) return;
        self.open[index].feel = pair.*;
        // Let go at once: a game that stops may not poll again.
        if (pair.isNone()) self.open[index].stepFeel(false);
    }

    /// The colour of its light; null is its own.
    pub fn light(self: *Gamepads, index: usize, color: ?pad_light.Color) void {
        if (index < self.count and self.started) self.open[index].setLight(color);
    }

    /// Whose it is, 1 to 8: the lights that count players on most of them.
    pub fn setPlayer(self: *Gamepads, index: usize, player: u8) void {
        if (index < self.count and self.started) self.open[index].pad.setPlayerIndex(player -| 1) catch {};
    }

    /// Whether it reports how it turns (`runtime/gyro.zig`).
    pub fn setMotion(self: *Gamepads, index: usize, on: bool) void {
        if (index < self.count and self.started) self.open[index].setMotion(on);
    }

    /// Controller `index`'s name as SDL reports it ("Xbox Series X
    /// Controller"), written into `buffer`; "" past the last one.
    pub fn padName(self: *const Gamepads, index: usize, buffer: []u8) []const u8 {
        if (index >= self.count or !self.started) return buffer[0..0];
        const text = self.open[index].pad.getName() catch return buffer[0..0];
        const length = @min(text.len, buffer.len);
        @memcpy(buffer[0..length], text[0..length]);
        return buffer[0..length];
    }

    /// Which controller is open at `index`, across frames and plug-ins.
    pub fn padId(self: *const Gamepads, index: usize) haptics.DeviceId {
        if (index >= self.count or !self.started) return .{};
        return .{ .handle = self.open[index].id.value, .key = self.open[index].key };
    }

    /// **These controllers as the session's rumble device**
    /// (`Session.setHaptics`). Borrowed: clear it from the session before
    /// this value goes away.
    pub fn device(self: *Gamepads) haptics.Device {
        return .{ .ctx = self, .vtable = &device_vtable };
    }

    const device_vtable = haptics.Device.VTable{
        .count = deviceCount,
        .name = deviceName,
        .rumble = deviceRumble,
        .id = deviceIdOf,
        .feel = deviceFeel,
        .light = deviceLight,
        .player = devicePlayer,
        .motion = deviceMotion,
    };

    fn deviceFeel(ctx: *anyopaque, index: usize, pair: *const trigger_feel.Pair) void {
        fromDevice(ctx).feel(index, pair);
    }

    fn deviceLight(ctx: *anyopaque, index: usize, color: ?pad_light.Color) void {
        fromDevice(ctx).light(index, color);
    }

    fn devicePlayer(ctx: *anyopaque, index: usize, player: u8) void {
        fromDevice(ctx).setPlayer(index, player);
    }

    fn deviceMotion(ctx: *anyopaque, index: usize, on: bool) void {
        fromDevice(ctx).setMotion(index, on);
    }

    fn fromDevice(ctx: *anyopaque) *Gamepads {
        return @ptrCast(@alignCast(ctx));
    }

    fn deviceCount(ctx: *anyopaque) usize {
        return fromDevice(ctx).openCount();
    }

    fn deviceIdOf(ctx: *anyopaque, index: usize) haptics.DeviceId {
        return fromDevice(ctx).padId(index);
    }

    fn deviceName(ctx: *anyopaque, index: usize, buffer: []u8) []const u8 {
        return fromDevice(ctx).padName(index, buffer);
    }

    fn deviceRumble(ctx: *anyopaque, index: usize, motors: haptics.Motors) bool {
        return fromDevice(ctx).rumble(index, motors);
    }

    /// Re-read the device list NOW rather than at the next quarter second:
    /// what a rumble asked for between two polls, and `zigame rumble` (which
    /// has no frame loop at all), need to see a pad plugged in a moment ago.
    pub fn refresh(self: *Gamepads) void {
        if (!self.started) return;
        self.since_scan = 0;
        self.rescan();
    }

    /// Re-read SDL's device list: open what is new, close what has gone.
    fn rescan(self: *Gamepads) void {
        const ids = sdl3.gamepad.getGamepads() catch return;
        defer sdl3.free(ids);

        // Close the ones that are no longer plugged in.
        var index: usize = 0;
        while (index < self.count) {
            if (containsId(ids, self.open[index].id)) {
                index += 1;
                continue;
            }
            self.open[index].pad.deinit();
            // In order: the ones left stay in the order they were plugged in.
            std.mem.copyForwards(Open, self.open[index .. self.count - 1], self.open[index + 1 .. self.count]);
            self.count -= 1;
        }
        // …and open the ones that are new.
        for (ids) |id| {
            if (self.isOpen(id)) continue;
            if (self.count >= max_pads) {
                log.warn("more than {d} controllers are plugged in; the extras are ignored", .{max_pads});
                break;
            }
            const pad = sdl3.gamepad.Gamepad.init(id) catch |err| {
                log.warn("controller not opened ({s})", .{@errorName(err)});
                continue;
            };
            self.open[self.count] = .{ .id = id, .pad = pad, .key = deviceKey(id, pad), .resists = pad.getType() == .ps5 };
            self.count += 1;
        }
        if (self.count != self.reported) {
            self.reported = self.count;
            log.info("{d} controller(s) connected", .{self.count});
        }
    }

    fn isOpen(self: *const Gamepads, id: sdl3.joystick.Id) bool {
        for (self.open[0..self.count]) |entry| {
            if (entry.id.value == id.value) return true;
        }
        return false;
    }
};

fn containsId(ids: []const sdl3.joystick.Id, id: sdl3.joystick.Id) bool {
    for (ids) |candidate| {
        if (candidate.value == id.value) return true;
    }
    return false;
}

/// SDL reports an axis as `-32768 … 32767`; the engine speaks `-1 … 1`.
/// The negative end is divided by 32768 and the positive by 32767, so a stick
/// held fully either way reads exactly ±1 rather than 0.99997.
pub fn normalize(raw: i16) f32 {
    const value: f32 = @floatFromInt(raw);
    return if (raw < 0) value / 32768.0 else value / 32767.0;
}

test "an axis normalises to exactly -1 and 1 at the ends" {
    try std.testing.expectEqual(@as(f32, 0), normalize(0));
    try std.testing.expectEqual(@as(f32, 1), normalize(32767));
    try std.testing.expectEqual(@as(f32, -1), normalize(-32768));
    try std.testing.expect(@abs(normalize(16384) - 0.5) < 0.001);
}

/// A one-player game: every controller is player 1.
const everyone_one = local_players.Controllers{};

/// What a test's `send` saw.
const SentLog = struct {
    var calls: [8]struct { index: usize, motors: haptics.Motors } = undefined;
    var count: usize = 0;

    fn record(_: *Gamepads, index: usize, motors: haptics.Motors) bool {
        if (count < calls.len) calls[count] = .{ .index = index, .motors = motors };
        count += 1;
        return index != 1; // the second pad has no motors
    }
};

test "the host forwards a rumble to the pad it names, as SDL's numbers, and only to pads it has" {
    // Two "open" pads and the send seam in place of SDL: nothing is opened,
    // and `open` is never read because `send` is the only thing that would.
    SentLog.count = 0;
    var pads = Gamepads{ .count = 2, .send = SentLog.record };
    const device = pads.device();
    try std.testing.expectEqual(@as(usize, 2), device.count());

    const delivery = everyone_one.rumble(device, .{ .low = 1, .high = 0.5, .seconds = 0.25 }, null);
    try std.testing.expectEqual(@as(u8, 2), delivery.connected);
    // The second pad answered "no motors", so one of two took it.
    try std.testing.expectEqual(@as(u8, 1), delivery.delivered);
    try std.testing.expectEqual(@as(usize, 2), SentLog.count);
    try std.testing.expectEqual(@as(usize, 0), SentLog.calls[0].index);
    try std.testing.expectEqual(haptics.Motors{ .low = 65535, .high = 32768, .duration_ms = 250 }, SentLog.calls[0].motors);
    try std.testing.expectEqual(@as(usize, 1), SentLog.calls[1].index);

    // A pad past the last one is never forwarded to at all.
    SentLog.count = 0;
    try std.testing.expect(!pads.rumble(2, .{}));
    try std.testing.expectEqual(@as(u8, 0), everyone_one.rumble(device, .{ .pad = 3 }, null).delivered);
    try std.testing.expectEqual(@as(usize, 0), SentLog.count);

    // A host whose SDL never started names nothing and has nothing to rescan.
    var buffer: [16]u8 = undefined;
    try std.testing.expectEqualStrings("", pads.padName(0, &buffer));
    pads.refresh();
    try std.testing.expectEqual(@as(usize, 2), pads.openCount());
}

test {
    _ = @import("gamepad_tests.zig");
}

test "the button names are the ones a project.json binding may spell" {
    for (button_names) |name| try std.testing.expect(action_map.isKnownButton(name));
    for (polled_axes) |axis| try std.testing.expect(action_map.isKnownAxis(axis.name));
}
