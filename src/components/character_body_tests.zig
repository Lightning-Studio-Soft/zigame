//! Tests for the `CharacterBody` component's data and metadata. How it *moves*
//! is `src/physics/physics_tests.zig`; this file only proves the descriptors
//! match the struct and the defaults are the documented ones.
const std = @import("std");
const components = @import("mod.zig");
const character_body = @import("character_body.zig");

test "CharacterBody defaults are the documented platformer capsule" {
    const body = components.CharacterBody{};
    try std.testing.expectEqual(@as(f32, 0.4), body.radius);
    try std.testing.expectEqual(@as(f32, 1.8), body.height);
    try std.testing.expectEqual(@as(f32, 45.0), body.max_slope_deg);
    try std.testing.expectEqual(@as(f32, 0.3), body.step_height);
    try std.testing.expectEqual(@as(f32, 1.0), body.gravity_scale);
    try std.testing.expectEqual(@as(f32, 70.0), body.mass);
    try std.testing.expect(!body.lock_2d);
    try std.testing.expectEqual(@as(f32, 1.0), body.crouch_height);
    try std.testing.expect(!body.crouch);
    try std.testing.expect(!body.isCrouched());
}

test "the capsule of a crouched CharacterBody is shorter from the top, its feet where they were" {
    var body = components.CharacterBody{};
    try std.testing.expectEqual(@as(f32, 1.8), body.askedHeight());
    try std.testing.expectEqual(@as(f32, 1.8), body.capsuleHeight());
    try std.testing.expectEqual(@as(f32, 0), body.capsuleOffset());
    body.crouch = true;
    try std.testing.expectEqual(@as(f32, 1.0), body.askedHeight());
    // Asked is not down yet: physics says so after a step.
    try std.testing.expectEqual(@as(f32, 1.8), body.capsuleHeight());
    body.crouch_drop = body.height - body.askedHeight();
    try std.testing.expect(body.isCrouched());
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), body.capsuleHeight(), 1e-6);
    const feet = body.capsuleOffset() - body.capsuleHeight() * 0.5;
    try std.testing.expectApproxEqAbs(@as(f32, -0.9), feet, 1e-6);
    // Never shorter than the two caps, never taller than it stands, and a
    // number that is not one ends on a bound.
    body.crouch_height = 0.1;
    try std.testing.expectEqual(@as(f32, 0.8), body.crouchedHeight());
    body.crouch_height = 5;
    try std.testing.expectEqual(@as(f32, 1.8), body.crouchedHeight());
    body.crouch_height = std.math.nan(f32);
    try std.testing.expect(body.crouchedHeight() >= 0.8 and body.crouchedHeight() <= 1.8);
}

test "CharacterBody metadata describes every field" {
    try std.testing.expectEqualStrings("CharacterBody", components.character_body_meta.name);
    try std.testing.expectEqualStrings("Physics", components.character_body_meta.category);
    // One descriptor per AUTHORED field. Since Phase 10 the component also
    // carries runtime-only state (what it is standing on), and the rule for
    // that is the opposite one: it must NOT have a descriptor, or it would land
    // in the scene file and in the state digest.
    try std.testing.expectEqual(@as(usize, 11), character_body.fields.len);
    try std.testing.expectEqual(character_body.fields.len, components.character_body_meta.fields.len);
    for ([_][]const u8{ "grounded", "was_grounded", "ground_entity", "ground_normal", "crouch_drop" }) |runtime| {
        try std.testing.expect(components.character_body_meta.field(runtime) == null);
    }
    for (components.character_body_meta.fields) |field| {
        try std.testing.expect(field.tooltip.len > 0);
        try std.testing.expect(field.size > 0);
    }
}

test "CharacterBody is registered as a built-in" {
    var found = false;
    for (components.builtin_metas) |meta| {
        if (std.mem.eql(u8, meta.name, "CharacterBody")) found = true;
    }
    try std.testing.expect(found);
}
