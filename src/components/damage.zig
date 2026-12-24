//! **Damage** — how much this thing hurts, and who it is allowed to hurt.
//!
//! Data only: it is the number a `Hitbox` (a volume that hurts what stands in
//! it) or a `Projectile` (a thing that hurts what it flies into) applies to a
//! `Health`. Splitting them means one spike, one enemy and one bullet all
//! describe their damage the same way, and a designer changes "how much" in one
//! place from the drawer.
//!
//! `cooldown` is per **attacker and victim pair**: the same spike cannot hit the
//! same player again until it has elapsed. It is not the same rule as
//! `Health.invulnerable`, which is on the victim and applies to every attacker
//! at once; both are checked, so the shorter one wins.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;

/// Longest tag a damage source filters on.
pub const max_tag_len: usize = 31;

pub const Damage = struct {
    /// How much `Health` one hit takes off.
    amount: f32 = 10,
    /// Seconds before this attacker may hit the SAME victim again.
    cooldown: f32 = 0.5,
    /// Only entities carrying this `Tag` are hurt; empty hurts everything with
    /// a `Health`.
    tag_filter: [max_tag_len + 1]u8 = @splat(0),
    tag_filter_len: u8 = 0,
    /// Push the victim this many metres per second away from the hit. 0 is a
    /// clean hit with no knock-back.
    knockback: f32 = 0,
    /// Remove the attacker after a hit lands (a mine, a thrown rock).
    destroy_on_hit: bool = false,

    /// The tag this filters on ("" = anything with a Health).
    pub fn getTagFilter(self: *const Damage) []const u8 {
        return self.tag_filter[0..self.tag_filter_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "amount", .display_name = "Amount", .field_type = .float, .min = 0.0, .max = 1000000.0, .speed = 1.0, .tooltip = "How much Health one hit takes off." },
    .{ .name = "cooldown", .display_name = "Cooldown", .field_type = .float, .min = 0.0, .max = 600.0, .speed = 0.05, .tooltip = "Seconds before this attacker may hit the same victim again." },
    .{ .name = "tag_filter", .display_name = "Only tag", .field_type = .string, .len_field = "tag_filter_len", .tooltip = "Only entities carrying this Tag are hurt; empty hurts everything with a Health." },
    .{ .name = "knockback", .display_name = "Knockback", .field_type = .float, .min = 0.0, .max = 1000.0, .speed = 0.1, .tooltip = "Metres per second the victim is pushed away from the hit. 0 is a clean hit." },
    .{ .name = "destroy_on_hit", .display_name = "Destroy On Hit", .field_type = .bool, .tooltip = "Remove the attacker once a hit lands (a mine, a thrown rock)." },
};

pub const meta = component_meta.describe(Damage, .{
    .name = "Damage",
    .category = "Behaviour",
    .description = "How much this hurts and who it may hurt. Applied by a Hitbox or a Projectile to a Health.",
    .also = "hurt attack hit",
}, &fields);

test {
    std.testing.refAllDecls(@This());
}
