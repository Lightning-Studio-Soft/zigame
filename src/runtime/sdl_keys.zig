//! The SDL half of the input mapping: which keys are held right now, named the
//! way SDL names them, **and which controllers are doing what**. Kept apart
//! from `input_map.zig` so the mapping itself stays pure and testable; this
//! file is the only place that knows about scancodes.
//!
//! The state is polled (`SDL_GetKeyboardState`), like the editor's fly camera,
//! because the editor's SDL events are already drained by dvui's backend before
//! anything else sees them. A host that owns the event loop (the standalone
//! window) also feeds `noteEvent` so a key tapped and released inside one frame
//! still reaches scripts.
const std = @import("std");
const sdl3 = @import("sdl3");
const input_map = @import("input_map.zig");
const gamepad_mod = @import("../platform/gamepad.zig");
const haptics = @import("haptics.zig");
const local_players = @import("local_players.zig");
const pad_light = @import("pad_light.zig");
const trigger_feel = @import("trigger_feel.zig");

/// **The process's controllers.** One set, opened lazily on the first frame
/// that asks for input and closed by the OS at exit.
///
/// It is file-scope state on purpose: SDL's device list is process-global, and
/// `collectHeld` is called by every host — the editor's preview pane and the
/// standalone window — with nowhere of its own to keep a handle. Putting it
/// here is what makes "a controller works in the editor too" true without a
/// single line in `src/editor/`.
var pads: gamepad_mod.Gamepads = .{};
var pads_started: bool = false;

/// Whether controllers are polled at all. A host that wants the keyboard and
/// nothing else (or a test) turns it off.
pub var poll_gamepads: bool = true;

/// How many controllers are connected right now (the status strip).
pub fn gamepadCount() usize {
    return pads.openCount();
}

/// Every scancode SDL defines, walked once per frame (a few hundred booleans).
const all_scancodes = std.enums.values(sdl3.Scancode);

/// Fill `out` with everything the person is holding: every key the keyboard
/// reports, every gamepad button, and the value of every stick and trigger.
pub fn collectHeld(out: *input_map.HostInput) void {
    collectKeyboard(out);
    if (!ensureGamepads()) return;
    // The controllers follow the keyboard: they reach the game only while one
    // of its windows has the keyboard focus (`Gamepads.poll`).
    pads.poll(out, sdl3.keyboard.getFocus() != null);
}

/// **A playing host's frame**: the keyboard into player 1's set, and every
/// controller to the player it drives (`runtime/local_players.zig`).
pub fn collectPlayers(players: local_players.Frame) void {
    collectKeyboard(players.first);
    players.others.clear();
    // A test never opens a real controller.
    if (@import("builtin").is_test or !ensureGamepads()) return;
    pads.pollPlayers(players, sdl3.keyboard.getFocus() != null);
}

/// Keep `controllers` true to what is plugged in, reading none of them: what a
/// host does on a frame whose input is not the game's.
pub fn syncControllers(controllers: *local_players.Controllers) void {
    if (@import("builtin").is_test or !ensureGamepads()) return;
    pads.syncControllers(controllers);
}

fn collectKeyboard(out: *input_map.HostInput) void {
    out.clear();
    const state = sdl3.keyboard.getState();
    for (all_scancodes) |code| {
        const index: usize = @intCast(@backingInt(code));
        if (index >= state.len or !state[index]) continue;
        if (nameFor(code)) |name| out.add(name);
    }
}

/// Start the controllers if nothing has yet (the same lazy start
/// `collectHeld` makes). False when this host polls no gamepads at all.
fn ensureGamepads() bool {
    if (!poll_gamepads) return false;
    if (!pads_started) {
        pads = gamepad_mod.Gamepads.init();
        pads_started = true;
    }
    return true;
}

/// **The process's controllers as a rumble device** (`Session.setHaptics`,
/// docs/PROJECT_FORMAT.md → "Rumble"). The editor and `zigame run` hand this to
/// their session; it starts SDL's gamepads lazily, like `collectHeld`, and
/// re-reads the device list whenever it is asked how many there are — so the
/// agent's `rumble` on a stopped editor that has not polled a pad in minutes
/// still finds the one plugged in a moment ago.
pub fn hapticsDevice() haptics.Device {
    return .{ .ctx = &pads, .vtable = &lazy_device };
}

const lazy_device = haptics.Device.VTable{ .count = lazyCount, .name = lazyName, .rumble = lazyRumble, .id = lazyId, .feel = lazyFeel, .light = lazyLight, .player = lazyPlayer, .motion = lazyMotion };

fn lazyFeel(_: *anyopaque, index: usize, pair: *const trigger_feel.Pair) void {
    if (pads_started) pads.feel(index, pair);
}

fn lazyLight(_: *anyopaque, index: usize, color: ?pad_light.Color) void {
    if (pads_started) pads.light(index, color);
}

fn lazyPlayer(_: *anyopaque, index: usize, player: u8) void {
    if (pads_started) pads.setPlayer(index, player);
}

fn lazyMotion(_: *anyopaque, index: usize, on: bool) void {
    if (pads_started) pads.setMotion(index, on);
}

fn lazyId(_: *anyopaque, index: usize) haptics.DeviceId {
    return pads.padId(index);
}

fn lazyCount(_: *anyopaque) usize {
    // A test never opens a real controller: it hands its session a
    // `haptics.RecordingDevice` instead.
    if (@import("builtin").is_test) return 0;
    if (!ensureGamepads()) return 0;
    pads.refresh();
    return pads.openCount();
}

fn lazyName(_: *anyopaque, index: usize, buffer: []u8) []const u8 {
    if (!pads_started) return buffer[0..0];
    return pads.padName(index, buffer);
}

fn lazyRumble(_: *anyopaque, index: usize, motors: haptics.Motors) bool {
    if (!pads_started) return false;
    return pads.rumble(index, motors);
}

/// **Give SDL a moment to find what is plugged in**, for a host with no frame
/// loop (`zigame rumble`): pump its events and re-read the device list until
/// a controller turns up or `max_ms` passes. Some drivers report a pad only
/// after the first few event pumps. Answers how many are open.
pub fn discoverGamepads(io: std.Io, max_ms: u32) usize {
    if (!ensureGamepads()) return 0;
    var waited: u32 = 0;
    while (true) {
        sdl3.events.pump();
        pads.refresh();
        if (pads.openCount() > 0 or waited >= max_ms) return pads.openCount();
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch return pads.openCount();
        waited += 20;
    }
}

/// Close every controller (a host's shutdown; the OS would do it anyway).
pub fn closeGamepads() void {
    if (!pads_started) return;
    pads.deinit();
    pads_started = false;
}

/// Add the key of a `key_down` event to `out`, so a tap that started and ended
/// between two polls is still reported for one frame.
pub fn noteDown(out: *input_map.HostInput, code: ?sdl3.Scancode) void {
    const scancode = code orelse return;
    if (nameFor(scancode)) |name| out.add(name);
}

/// SDL's name for a key: the keycode's name with no modifiers applied (so `1`
/// is `"1"` and not `"!"`), falling back to the physical scancode's name.
pub fn nameFor(code: sdl3.Scancode) ?[]const u8 {
    if (sdl3.keyboard.getKeyFromScancode(code, .none, false)) |key| {
        if (sdl3.keyboard.getKeyName(key)) |name| return name;
    }
    return sdl3.keyboard.getScancodeName(code);
}
