//! **An animation's event that plays an effect** (docs/EFFECTS.md -> "Playing
//! one"): `effect:dust`, or `effect:slash@hand.R` for one that moves with a
//! bone. Any other name is the game's own.
const std = @import("std");

pub const prefix = "effect:";

pub const Named = struct {
    effect: []const u8,
    /// Empty is the entity's own place.
    bone: []const u8 = "",
};

/// The effect and the bone `event` names, or null when it plays none.
pub fn read(event: []const u8) ?Named {
    if (!std.mem.startsWith(u8, event, prefix)) return null;
    const rest = event[prefix.len..];
    const at = std.mem.findScalar(u8, rest, '@') orelse return .{ .effect = rest };
    return .{ .effect = rest[0..at], .bone = rest[at + 1 ..] };
}

test "effects: an event names an effect, and a bone when it has one" {
    try std.testing.expect(read("step") == null);
    try std.testing.expect(read("effects:dust") == null);
    try std.testing.expectEqualStrings("dust", read("effect:dust").?.effect);
    try std.testing.expectEqualStrings("", read("effect:dust").?.bone);
    const long = read("effect:magic/slash@mixamorig:RightHand").?;
    try std.testing.expectEqualStrings("magic/slash", long.effect);
    try std.testing.expectEqualStrings("mixamorig:RightHand", long.bone);
}
