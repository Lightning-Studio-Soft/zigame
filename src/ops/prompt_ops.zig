//! **The button for an action, in any text** (docs/CONTROLS.md → "Button
//! prompts"): the session's end of `ui/button_prompt.zig`. A screen's text and
//! a HUD label ask here what `{action:jump}` shows: in the player's own map, on
//! the device they touched last, in the game's words.
//!
//! ⚠ The answer is for painters. It is another one on every machine, so it goes
//! into what a widget shows and never into anything a script or a component can
//! read (`screen_ops.scriptUiGetText` answers what the author wrote).
const std = @import("std");
const components = @import("../components/mod.zig");
const device_ops = @import("device_ops.zig");
const input_ops = @import("input_ops.zig");
const ops_mod = @import("ops.zig");
const player_ops = @import("player_ops.zig");

const button_prompt = @import("../ui/button_prompt.zig");

const Session = ops_mod.Session;

/// **What the binding `name` shows**, written into `buffer`. Null when it is no
/// button's, or names an action there is not.
pub fn value(self: *Session, name: []const u8, buffer: []u8) ?[]const u8 {
    if (!button_prompt.isPrompt(name)) return null;
    // A change since the last step is not in the maps yet.
    if (!self.input_rows.known) input_ops.lendRows(self);
    const asked = name[button_prompt.prefix.len..];
    const player = (button_prompt.parse(&self.input_map, asked) orelse return null).player;
    const map = player_ops.mapOf(self, player);
    const prompt = button_prompt.parse(map, asked) orelse return null;
    var writer: std.Io.Writer = .fixed(buffer);
    button_prompt.write(&writer, map, prompt, .{
        .family = device_ops.familyOf(self, player),
        .pad = device_ops.padFamily(self, player),
        .glass = if (self.players.glass) |*layout| layout else null,
        .turned = if (player_ops.otherHalfOf(self, player)) |other| .{ .map = other, .stick = player_ops.handOf(self, player).?.stick() } else null,
    }, player_ops.words(self)) catch return button_prompt.nothing;
    return writer.buffered();
}

/// `value` as a `Label` takes it (`components.reactions.Context.prompts`).
pub fn labelHook(self: *Session) components.label_mod.Prompts {
    return .{ .ctx = self, .call = lookup };
}

fn lookup(ctx: *anyopaque, name: []const u8, buffer: []u8) ?[]const u8 {
    return value(@ptrCast(@alignCast(ctx)), name, buffer);
}

test {
    _ = @import("prompt_ops_tests.zig");
}
