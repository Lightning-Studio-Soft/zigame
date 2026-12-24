//! Host → snapshot: what a host reports each frame, and how it lands in the
//! `scripting.InputSnapshot` the game reads.
//!
//! Pure on purpose (no SDL, no GPU): the editor preview and the standalone
//! window both build a `HostInput` set for the frame — the keys and gamepad
//! buttons held, and the value of every stick, trigger and pointer axis — and
//! hand it to the same `KeyFeed`, so "WASD moves, the stick moves" behaves
//! identically in the editor and in `zigame run`. The SDL side is
//! `runtime/sdl_keys.zig` (keyboard) and `platform/gamepad.zig` (controllers);
//! the snapshot itself rolls the frame (`pressed`/`released`) inside
//! `ScriptRuntime.update`.
//!
//! **Raw here, actions there.** Nothing in this file knows what `jump` means:
//! a host reports `"Space"` and `"south"` and `leftx = 0.7`, and the session's
//! `ActionMap` (`runtime/action_map.zig`) turns those into the game's own
//! vocabulary once per stepped frame. That split is what lets a project rebind
//! everything in `project.json` without a host changing at all.
//!
//! Key names are SDL's (`SDL_GetKeyName` spelling: `"W"`, `"Space"`, `"Left"`,
//! `"Escape"`, `"Return"`, `"Left Shift"`) and compared case-insensitively.
//! A name SDL spells with spaces is also reported without them, so a script may
//! ask for either `"Left Shift"` or `"LeftShift"` (docs/SCRIPTING.md spells it
//! the second way).
const std = @import("std");
const input = @import("../scripting/input.zig");
const action_map = @import("action_map.zig");

const log = @import("../util/log.zig").scoped(.input);

/// The input map lives next door; re-exported so a host needs one import.
pub const ActionMap = action_map.ActionMap;
pub const Action = action_map.Action;
pub const ActionKind = action_map.Kind;
pub const BindingSource = action_map.Source;
pub const builtin_map = action_map.builtin_map;

/// Longest key name kept (the snapshot's limit).
pub const max_name_len: usize = input.max_name_len;
/// Keys and buttons reported as held in one frame; more at once are dropped.
pub const max_held: usize = 20;
/// Raw axes (sticks, triggers, how the controller turns, the pointer)
/// reported in one frame.
pub const max_host_axes: usize = 14;

/// One raw axis a host reports this frame.
pub const HostAxis = struct {
    name: [max_name_len]u8 = @splat(0),
    len: u8 = 0,
    value: f32 = 0,

    pub fn slice(self: *const HostAxis) []const u8 {
        return self.name[0..self.len];
    }
};

/// What the host has this frame: the keys and gamepad buttons held, in the
/// order it found them, and the value of every analogue axis. Fixed size: the
/// host fills it every frame, so it never allocates.
pub const HostInput = struct {
    names: [max_held][max_name_len]u8 = @splat(@splat(0)),
    lens: [max_held]u8 = @splat(0),
    count: usize = 0,
    axes: [max_host_axes]HostAxis = @splat(.{}),
    axis_count: usize = 0,

    /// Forget everything (call before filling the frame's set).
    pub fn clear(self: *HostInput) void {
        self.count = 0;
        self.axis_count = 0;
    }

    /// Pointer coordinates are physical pixels, including the valid origin.
    pub fn pointer(self: *HostInput, x: f32, y: f32, buttons: [3]bool) void {
        self.setAxis(mouse_x_axis, x);
        self.setAxis(mouse_y_axis, y);
        self.setAxis(mouse_inside_axis, 1);
        for (buttons, mouse_button_names) |down, name| if (down) self.add(name);
    }

    /// Record `name` as held. Duplicates, empty names, names longer than
    /// `max_name_len` and anything past `max_held` are ignored.
    pub fn add(self: *HostInput, name: []const u8) void {
        if (name.len == 0 or name.len > max_name_len) return;
        if (self.contains(name)) return;
        if (self.count >= max_held) return;
        @memcpy(self.names[self.count][0..name.len], name);
        self.lens[self.count] = @intCast(name.len);
        self.count += 1;
    }

    /// Record an analogue axis. The largest magnitude wins when two devices
    /// report the same axis, so two controllers do not fight.
    pub fn setAxis(self: *HostInput, name: []const u8, value: f32) void {
        if (name.len == 0 or name.len > max_name_len) return;
        for (self.axes[0..self.axis_count]) |*entry| {
            if (!std.ascii.eqlIgnoreCase(entry.slice(), name)) continue;
            if (@abs(value) > @abs(entry.value)) entry.value = value;
            return;
        }
        if (self.axis_count >= max_host_axes) return;
        const slot = &self.axes[self.axis_count];
        slot.* = .{ .value = value };
        @memcpy(slot.name[0..name.len], name);
        slot.len = @intCast(name.len);
        self.axis_count += 1;
    }

    /// The name at `index` (`index < count`).
    pub fn get(self: *const HostInput, index: usize) []const u8 {
        return self.names[index][0..self.lens[index]];
    }

    /// Whether `name` is in the held set (case-insensitive, like the snapshot).
    pub fn contains(self: *const HostInput, name: []const u8) bool {
        for (0..self.count) |index| {
            if (std.ascii.eqlIgnoreCase(self.get(index), name)) return true;
        }
        return false;
    }

    /// This frame's value for `name`, or 0.
    pub fn axis(self: *const HostInput, name: []const u8) f32 {
        for (self.axes[0..self.axis_count]) |*entry| {
            if (std.ascii.eqlIgnoreCase(entry.slice(), name)) return entry.value;
        }
        return 0;
    }
};

/// **What a person did that polling does not show**: a key or a button that
/// went down (it may be up again by the time the state is read), and the
/// wheel's notches. A window keeps it until a step of the game has seen it: a
/// game that runs slower than the screen draws pictures without one.
pub const Quick = struct {
    down: HostInput = .{},
    wheel: f32 = 0,

    /// Into what the host has this frame.
    pub fn into(self: *const Quick, held: *HostInput) void {
        for (0..self.down.count) |index| held.add(self.down.get(index));
        if (self.wheel != 0) held.setAxis(mouse_wheel_axis, self.wheel);
    }

    /// This frame ran `steps` steps: any at all, and it was seen.
    pub fn stepped(self: *Quick, steps: u64) void {
        if (steps == 0) return;
        self.down.clear();
        self.wheel = 0;
    }
};

/// **How far the mouse moved, as the `mousedx` and `mousedy` axes** a first-person `LookX` binds to:
/// a brisk flick is about a full deflection, and more than one counts as one, so a stick and a mouse
/// feel like the same knob to everything downstream.
pub const Look = struct {
    /// Pixels no step has had.
    moved: [2]f32 = .{ 0, 0 },
    /// How many steps this picture shares them out to.
    share: f32 = 1,

    /// Pixels in one step that are a full deflection.
    pub const full_deflection: f32 = 20;

    /// What the mouse moved since the last picture, in pixels, into what the host has this frame.
    /// `even` (`Session.even_look`): added to what the pictures without a step left, and shared by
    /// the `steps` this one runs, so the same movement of the hand turns the view as far on every
    /// screen. Otherwise as it is, whole in every step, and lost in a picture without one.
    pub fn into(self: *Look, held: *HostInput, motion: [2]f32, steps: u32, even: bool) void {
        self.share = if (even) @floatFromInt(@max(1, steps)) else 1;
        for (&self.moved, motion, [_][]const u8{ "mousedx", "mousedy" }) |*moved, now, axis| {
            moved.* = if (even) moved.* + now else now;
            const value = std.math.clamp(moved.* / (full_deflection * self.share), -1, 1);
            if (value != 0) held.setAxis(axis, value);
        }
    }

    /// This frame ran `steps` steps, and each had its share. A computer too slow for the game runs
    /// fewer than were due (`frame_steps.zig`): what the others would have had is the next picture's.
    pub fn stepped(self: *Look, steps: u64) void {
        if (steps == 0) return;
        const most = full_deflection * self.share;
        const left = @max(0, 1 - @as(f32, @floatFromInt(steps)) / self.share);
        for (&self.moved) |*moved| moved.* = std.math.clamp(moved.*, -most, most) * left;
    }
};

/// What `HostInput` used to be called, when it only carried keys. Kept as an
/// alias so a host that only feeds keys reads the same as it always did.
pub const HeldKeys = HostInput;

/// Mouse buttons as key names, so a click replays through the same path as a
/// key (`Mouse1` left, `Mouse2` right, `Mouse3` middle).
pub const mouse_button_names = [_][]const u8{ "Mouse1", "Mouse2", "Mouse3" };

/// The axis names the pointer's POSITION is reported on, in preview/window
/// pixels. (Its per-frame movement is `mousedx`/`mousedy` — `action_map`.)
pub const mouse_x_axis = "MouseX";
pub const mouse_y_axis = "MouseY";
pub const mouse_inside_axis = "MouseInside";
pub const mouse_wheel_axis = input.wheel_axis;

/// Feeds a snapshot from the host's per-frame set: it remembers what it
/// reported last frame so a key that is no longer held is released exactly once
/// and an axis that stopped being reported falls back to zero.
pub const KeyFeed = struct {
    /// What `apply` reported last time (so those can be released / zeroed).
    previous: HostInput = .{},
    /// A snapshot limit was hit; log it once, not every frame.
    warned: bool = false,

    /// Report `held` as this frame's raw input.
    pub fn apply(self: *KeyFeed, snapshot: *input.InputSnapshot, held: *const HostInput) void {
        for (0..self.previous.count) |index| {
            const name = self.previous.get(index);
            if (!held.contains(name)) self.setKey(snapshot, name, false);
        }
        for (0..held.count) |index| self.setKey(snapshot, held.get(index), true);
        for (self.previous.axes[0..self.previous.axis_count]) |*entry| {
            if (held.axis(entry.slice()) == 0) self.report(snapshot.setAxis(entry.slice(), 0));
        }
        for (held.axes[0..held.axis_count]) |*entry| {
            self.report(snapshot.setAxis(entry.slice(), entry.value));
        }
        self.previous = held.*;
    }

    /// Release everything this feed reported: every key up, every axis 0. The
    /// host calls it on Stop and whenever the preview loses the keyboard, so a
    /// key held at that moment does not stay down forever.
    pub fn release(self: *KeyFeed, snapshot: *input.InputSnapshot) void {
        for (0..self.previous.count) |index| self.setKey(snapshot, self.previous.get(index), false);
        for (self.previous.axes[0..self.previous.axis_count]) |*entry| {
            self.report(snapshot.setAxis(entry.slice(), 0));
        }
        self.previous.clear();
    }

    /// Set `name`, plus the space-free spelling of a name SDL writes with spaces.
    fn setKey(self: *KeyFeed, snapshot: *input.InputSnapshot, name: []const u8, down: bool) void {
        self.report(snapshot.setKey(name, down));
        var buffer: [max_name_len]u8 = undefined;
        if (withoutSpaces(&buffer, name)) |alias| self.report(snapshot.setKey(alias, down));
    }

    fn report(self: *KeyFeed, result: input.InputSnapshot.Error!void) void {
        result catch |err| {
            if (self.warned) return;
            self.warned = true;
            log.warn("input: no room for another key or axis ({s}); further keys are ignored", .{@errorName(err)});
        };
    }
};

/// `name` with its spaces removed, or null when it has none (or does not fit).
fn withoutSpaces(buffer: []u8, name: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, ' ') == null) return null;
    if (name.len > buffer.len) return null;
    var len: usize = 0;
    for (name) |byte| {
        if (byte == ' ') continue;
        buffer[len] = byte;
        len += 1;
    }
    if (len == 0) return null;
    return buffer[0..len];
}

test {
    _ = @import("input_map_tests.zig");
    _ = @import("action_map.zig");
    // The player's side of it: nothing in the core tier calls them yet by name.
    _ = @import("player_options.zig");
    _ = @import("player_settings.zig");
    _ = @import("control_rows.zig");
    _ = @import("control_listen.zig");
    _ = @import("button_names.zig");
    _ = @import("last_device.zig");
    _ = @import("haptics.zig");
    _ = @import("local_players.zig");
}
