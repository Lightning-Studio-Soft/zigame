//! CharacterBody — a player or NPC that walks, climbs steps and never tips over
//! (docs/PHYSICS.md → "CharacterBody").
//!
//! It replaces `RigidBody` + `Collider` on an entity that is *driven* rather than
//! simulated: the shape is always an upright capsule, gravity applies, contacts
//! stop it, but nothing can shove it and it cannot fall over. In 3D it is Jolt's
//! `CharacterVirtual`; in 2D a kinematic capsule with a ground probe. Ground
//! state comes from the solver, not from a raycast the game has to write.
//!
//! Put it on an entity that has a `Transform`. Adding a `RigidBody` as well is a
//! mistake — `CharacterBody` wins and the `RigidBody` is ignored — because one
//! entity cannot be both driven and simulated.
//!
//! Metres, kilograms, seconds, Y up. The capsule is **centred on the entity's
//! position**, exactly like a `Collider` capsule, so a 1.8 m character standing
//! on ground at y = 0 rests at y = 0.9. Crouched, the top comes down and the
//! feet stay: the position does not move, so the capsule then reaches from the
//! same feet to `crouch_height` above them (`capsuleHeight`, `capsuleOffset`).
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const collider_mod = @import("collider.zig");
const reactions = @import("reactions.zig");
const event_bus = @import("event_bus.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;
pub const Entity = sparse_set.Entity;

pub const CharacterBody = struct {
    /// Capsule radius in metres — how wide the character is.
    radius: f32 = 0.4,
    /// Capsule height in metres, tip to tip. Must be more than `2 * radius`.
    height: f32 = 1.8,
    /// Steepest slope, in degrees, the character can still stand and walk on.
    /// Anything steeper is a wall it slides down.
    max_slope_deg: f32 = 45.0,
    /// Tallest step it climbs without jumping, in metres. A kerb is 0.15, a
    /// staircase 0.2; a 1 m ledge should be a wall, so keep this small.
    step_height: f32 = 0.3,
    /// Multiplier on world gravity: 0 floats, 2 falls twice as hard.
    gravity_scale: f32 = 1.0,
    /// Mass in kilograms — only used for how hard it pushes dynamic bodies.
    /// Nothing pushes a character back.
    mass: f32 = 70.0,
    /// Side-view platformer mode: z motion is zeroed every step, so the
    /// character stays on the plane it started on.
    lock_2d: bool = false,
    /// Whether this character is stopped by other characters. On (the default
    /// since Phase 10) two of them push past each other instead of walking
    /// through; off is the old behaviour, and the right answer for a ghost or
    /// for a crowd that must never jam.
    collide_characters: bool = true,
    /// Which collision layer it is on, by name — the same names a `Collider`
    /// uses, declared in `project.json` under `collision`. Empty is `default`.
    layer: [collider_mod.max_layer_len + 1]u8 = @splat(0),
    layer_len: u8 = 0,
    /// How tall the capsule is while crouched, metres, tip to tip. Never less
    /// than `2 * radius` nor more than `height` (`crouchedHeight`).
    crouch_height: f32 = 1.0,
    /// Ask it to crouch: its top comes down to `crouch_height` at once and the
    /// feet stay planted. Cleared, it stands up — or, with something overhead,
    /// as soon as that has cleared.
    crouch: bool = false,

    /// Runtime only (never serialised): how far down the top of the capsule is
    /// now, metres (0 standing). Physics writes it after every step, and it is
    /// not `crouch` turned into metres: a character that wants to stand under a
    /// table is still down.
    crouch_drop: f32 = 0,
    /// Runtime only (never serialised): whether the solver had it on walkable
    /// ground after the last step. `zigame.physics.grounded` reads it, and so
    /// does the `landed` / `fell` pair of events.
    grounded: bool = false,
    /// Runtime only: the same, one frame ago, so the events fire on the change.
    was_grounded: bool = false,
    /// Runtime only: **what** it is standing on, or `null_entity`.
    ground_entity: Entity = sparse_set.null_entity,
    /// Runtime only: the surface normal under its feet.
    ground_normal: math.Vec = .{ 0, 1, 0, 0 },
    /// Runtime only: radians the ground turned the character about up in the
    /// last step — a turntable — which physics already added to the entity's
    /// rotation. A controller that keeps its own facing (a yaw it writes back
    /// every frame) adds it too, or it would undo the turn
    /// (docs/PHYSICS.md -> "Moving platforms").
    ground_turn: f32 = 0,

    /// The layer name ("" means `default`).
    pub fn getLayer(self: *const CharacterBody) []const u8 {
        return self.layer[0..self.layer_len];
    }

    /// Whether it is down now, asked for or kept down by what is overhead.
    pub fn isCrouched(self: *const CharacterBody) bool {
        return self.crouch_drop > 0;
    }

    /// The capsule's height crouched: `crouch_height`, kept between the
    /// shortest capsule of this radius and the standing height. (`@max`/`@min`
    /// and not `clamp`: a NaN from a script ends on a bound.)
    pub fn crouchedHeight(self: *const CharacterBody) f32 {
        return @min(@max(self.crouch_height, 2 * self.radius), self.height);
    }

    /// The height it is asked to have.
    pub fn askedHeight(self: *const CharacterBody) f32 {
        return if (self.crouch) self.crouchedHeight() else self.height;
    }

    /// The height of the capsule as it is now, tip to tip.
    pub fn capsuleHeight(self: *const CharacterBody) f32 {
        return self.height - self.crouch_drop;
    }

    /// Where the capsule's centre is, metres above the entity's position: 0
    /// standing, below it crouched. The feet are `height / 2` below the
    /// position either way.
    pub fn capsuleOffset(self: *const CharacterBody) f32 {
        return self.crouch_drop * -0.5;
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "radius", .display_name = "Radius", .field_type = .float, .min = 0.01, .max = 100.0, .speed = 0.01, .tooltip = "Capsule radius in metres." },
    .{ .name = "height", .display_name = "Height", .field_type = .float, .min = 0.02, .max = 100.0, .speed = 0.01, .tooltip = "Total capsule height in metres, tip to tip. Must exceed 2 x radius." },
    .{ .name = "max_slope_deg", .display_name = "Max Slope", .field_type = .float, .min = 0.0, .max = 89.0, .speed = 0.5, .tooltip = "Steepest slope in degrees the character can walk on." },
    .{ .name = "step_height", .display_name = "Step Height", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Tallest step climbed without jumping, in metres." },
    .{ .name = "gravity_scale", .display_name = "Gravity Scale", .field_type = .float, .min = -10.0, .max = 10.0, .speed = 0.01, .tooltip = "0 floats, 1 is normal gravity, 2 falls twice as hard." },
    .{ .name = "mass", .display_name = "Mass", .field_type = .float, .min = 0.001, .max = 100000.0, .speed = 1.0, .tooltip = "Kilograms; only decides how hard the character pushes dynamic bodies." },
    .{ .name = "lock_2d", .display_name = "Lock 2D", .field_type = .bool, .tooltip = "Side-view mode: zero every z motion so the character stays on one plane." },
    .{ .name = "collide_characters", .display_name = "Collide Characters", .field_type = .bool, .tooltip = "Stopped by other characters. Off walks through them — a ghost, or a crowd that must never jam." },
    .{ .name = "layer", .display_name = "Layer", .field_type = .string, .len_field = "layer_len", .tooltip = "Which collision layer it is on, by name. Empty is default. Declared in project.json under collision." },
    .{ .name = "crouch_height", .display_name = "Crouch Height", .field_type = .float, .min = 0.02, .max = 100.0, .speed = 0.01, .omit_default = true, .tooltip = "Capsule height in metres while crouched, tip to tip: the top comes down, the feet stay. Kept between 2 x radius and Height." },
    .{ .name = "crouch", .display_name = "Crouch", .field_type = .bool, .omit_default = true, .tooltip = "Ask it to crouch. Off, it stands up as soon as nothing is overhead." },
};

pub const meta = component_meta.describe(CharacterBody, .{
    .name = "CharacterBody",
    .category = "Physics",
    .description = "A walking character: upright capsule, climbs steps, reports ground state, rides moving platforms (move and jump are relative to what it stands on: never add a platform's speed yourself), crouches. Needs a Transform; replaces RigidBody.",
    .also = "player walk jump ground capsule",
}, &fields);

/// The two events a character emits about its own feet, by name, so
/// `zigame.on("landed", ...)` and an `on: custom` reaction row both find them.
pub const landed_event = "landed";
pub const fell_event = "fell";

/// **Touching down and leaving the ground, as events.** Physics has already
/// written `grounded` and what is under the feet onto the component by the time
/// the behaviour phase runs, so this is one comparison per character: the
/// change is the event, and `other` is what it landed on.
///
/// It is a behaviour rather than something physics emits because the physics
/// layer has no event bus and should not grow one: it reports state, and the
/// behaviour phase is where state becomes something a reaction row can hear.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    _ = dt;
    for (ctx.world.entitiesWith(CharacterBody)) |entity| {
        const body = ctx.world.getComponentMut(entity, CharacterBody) orelse continue;
        if (body.grounded == body.was_grounded) continue;
        body.was_grounded = body.grounded;
        // `other` is what it landed ON, so a row can react to the floor it hit
        // as well as to the landing.
        var event = event_bus.Event{
            .kind = .custom,
            .source = entity,
            .other = if (body.grounded) body.ground_entity else sparse_set.null_entity,
        };
        event.setName(if (body.grounded) landed_event else fell_event);
        ctx.bus.emit(event);
    }
}

test {
    @import("std").testing.refAllDecls(@This());
}
