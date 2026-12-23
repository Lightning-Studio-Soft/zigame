//! **What each player has in their hands** (docs/CONTROLS.md → "Button
//! prompts"): the session's end of `runtime/last_device.zig`. A step looks at
//! every local player's raw input once; a prompt, a settings page and a script
//! ask here whose buttons to show.
const std = @import("std");
const ops_mod = @import("ops.zig");
const button_names = @import("../runtime/button_names.zig");
const last_device = @import("../runtime/last_device.zig");
const local_players = @import("../runtime/local_players.zig");
const controller_ops = @import("controller_ops.zig");

const Session = ops_mod.Session;
const Family = button_names.Family;

/// One per `Session`: a row for each player at this machine.
pub const State = struct {
    last: [local_players.max_players]last_device.LastDevice = @splat(.{}),
    /// Moved when a player picked up another device: what a prompt says is
    /// good until then.
    revision: u32 = 0,
};

/// One stepped frame, once the players' raw input is in.
pub fn tick(self: *Session) void {
    // In a match everything of this machine is on the first slot.
    for (1..@as(usize, controller_ops.localPlayers(self)) + 1) |slot| {
        const snapshot = self.playerInput(@intCast(slot)) orelse continue;
        if (self.devices.last[slot - 1].step(snapshot)) self.devices.revision +%= 1;
    }
}

/// Whether player `player` (from 1) touched a controller last.
pub fn onPad(self: *const Session, player: u8) bool {
    return lastOf(self, player) == .pad;
}

/// What player `player` touched last; `.none` before they touched anything.
pub fn lastOf(self: *const Session, player: u8) last_device.Kind {
    return self.devices.last[std.math.clamp(player, 1, local_players.max_players) - 1].kind;
}

/// What is printed on player `player`'s controller; most controllers' letters
/// when they have none.
pub fn padFamily(self: *const Session, player: u8) Family {
    const match = controller_ops.matchPlayer(self) != null;
    for (self.controllers.slice()) |*row| {
        if (row.connected and (match or row.player == player)) return button_names.familyOfName(row.name());
    }
    return .xbox;
}

/// What a prompt shows player `player`: the device they touched last.
pub fn familyOf(self: *const Session, player: u8) Family {
    return switch (lastOf(self, player)) {
        .pad => padFamily(self, player),
        .touch => .touch,
        .keyboard => .keyboard,
        // On a phone nobody has touched yet the buttons are on the glass.
        .none => if (player == 1 and self.settings_page.touch) .touch else .keyboard,
    };
}
