//! **How many lamps and spots have a shadow at once** (docs/RENDERING.md → "More lights
//! with shadows"): what `Environment.shadow_lights` says, and what a scene gets that
//! says nothing.
//!
//! Eight lamps and eight spots have one in maps of their own. A ninth shines through the
//! walls, and which of them that is changes while the camera moves. Where light bounces
//! that is half a room, so there a scene that holds more gets the atlas by itself.
//!
//! Core tier: no GPU. `zigame check` asks it too (`project/environment_check.zig`).
const std = @import("std");
const components = @import("../components/mod.zig");
const constants = @import("constants.zig");
const Entity = @import("../ecs/world.zig").Entity;
const World = @import("../ecs/world.zig").World;

/// How many a scene gets by itself, lamps and spots together.
pub const by_itself = 16;
/// The most a scene can ask for.
pub const most = 64;

/// The lamps and spots of a scene that cast shadows. One that is switched off counts, or
/// all the others' shadows would change with its switch.
pub const Held = struct {
    lamps: usize = 0,
    spots: usize = 0,

    pub fn of(world: *const World) Held {
        var held: Held = .{};
        for (world.entitiesWith(components.LightComponent)) |entity| {
            const light = casting(world, entity) orelse continue;
            if (light.kind == .spot) held.spots += 1 else held.lamps += 1;
        }
        return held;
    }

    pub fn all(self: Held) usize {
        return self.lamps + self.spots;
    }

    /// Whether some have no shadow in maps of their own.
    pub fn crowded(self: Held) bool {
        return self.lamps > constants.MAX_SHADOW_CASTING_LIGHTS or self.spots > constants.MAX_SPOT_SHADOWS;
    }
};

/// The lamp or spot of `entity` when it casts shadows, lit or not.
pub fn casting(world: *const World, entity: Entity) ?*const components.LightComponent {
    const light = world.getComponent(entity, components.LightComponent) orelse return null;
    return if (light.cast_shadows and light.kind != .directional) light else null;
}

/// What a scene asks for.
pub const Asked = struct {
    /// So many have their maps in the atlas. 0: eight of each, in maps of their own.
    lamps: u32 = 0,
    /// No number is set and light bounces, so what the scene holds decides.
    by_scene: bool = false,

    /// `thrown` more lamps that cast shadows are those of effects.
    pub fn of(world: *const World, thrown: usize) Asked {
        const environment = components.environment_mod.active(world) orelse return .{};
        if (environment.shadow_lights > 0) return .{ .lamps = environment.shadow_lights };
        if (environment.bounced_light == .off) return .{};
        var held = Held.of(world);
        held.lamps += thrown;
        return .{ .lamps = if (held.crowded()) by_itself else 0, .by_scene = true };
    }
};

test {
    _ = @import("lamp_count_tests.zig");
}
