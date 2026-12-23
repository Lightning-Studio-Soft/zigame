//! `zigame check` for a scene's `Weather`, its `Clouds` and its `NightLight`s
//! (docs/RENDERING.md → "Weather", "Clouds", "Lamps at dusk"): one of each a
//! scene, in a 3D project, clouds that have a height and a sky to stand in, and
//! a lamp with something to dim. The ranges of single numbers
//! are the registry's.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;

/// `collector` has
/// `add(severity, path, line, comptime fmt, args) error{OutOfMemory}!void`.
pub fn check(collector: anytype, world: *const World, rel: []const u8, two_d: bool) error{OutOfMemory}!void {
    var label_buffer: [96]u8 = undefined;
    var other_buffer: [96]u8 = undefined;
    if (components.weather_mod.owner(world)) |owner| {
        const label = labelOf(world, owner, &label_buffer);
        for (world.entitiesWith(components.Weather)) |entity| {
            if (entity == owner) continue;
            try collector.add(.warn, rel, null, "{s}: a second Weather does nothing; the scene has the one on {s} — remove one", .{ labelOf(world, entity, &other_buffer), label });
        }
        if (two_d) {
            try collector.add(.warn, rel, null, "{s}: Weather is for 3D projects; in a 2D one nothing of it is seen, only its fields change", .{label});
        } else if (components.environment_mod.active(world) == null) {
            try collector.add(.warn, rel, null, "{s}: Weather is not drawn without an Environment, whose sky its clouds and rain come from; add one", .{label});
        }
    }
    if (components.clouds_mod.owner(world)) |owner| {
        const label = labelOf(world, owner, &label_buffer);
        for (world.entitiesWith(components.Clouds)) |entity| {
            if (entity == owner) continue;
            try collector.add(.warn, rel, null, "{s}: a second Clouds does nothing; the scene has the ones on {s} — remove one", .{ labelOf(world, entity, &other_buffer), label });
        }
        const clouds = world.getComponent(owner, components.Clouds).?;
        if (!(clouds.top > clouds.bottom)) {
            try collector.add(.warn, rel, null, "{s}: Clouds.top ({d}) must be over bottom ({d}); they are drawn as a thin sheet at bottom", .{ label, clouds.top, clouds.bottom });
        }
        if (two_d) try collector.add(.warn, rel, null, "{s}: Clouds are for 3D projects; a 2D one draws none", .{label});
        if (components.environment_mod.active(world)) |environment| {
            if (environment.sky == .hdri) try collector.add(.warn, rel, null, "{s}: Clouds are not drawn over an hdri sky, which has its own in the picture; use another sky", .{label});
        } else if (!two_d) {
            try collector.add(.warn, rel, null, "{s}: Clouds are not drawn without an Environment, whose sky they stand in; add one", .{label});
        }
    }
    for (world.entitiesWith(components.NightLight)) |entity| {
        if (world.getComponent(entity, components.LightComponent) != null) continue;
        if (world.getComponent(entity, components.MeshRenderer) != null) continue;
        try collector.add(.warn, rel, null, "{s}: NightLight dims nothing: put it on the entity with the Light or the glowing mesh", .{labelOf(world, entity, &label_buffer)});
    }
}

fn labelOf(world: *const World, entity: Entity, buffer: []u8) []const u8 {
    if (world.getName(entity)) |name| {
        return std.fmt.bufPrint(buffer, "\"{s}\" (id {d})", .{ name, entity }) catch "entity";
    }
    return std.fmt.bufPrint(buffer, "entity {d}", .{entity}) catch "entity";
}

test {
    _ = @import("weather_check_tests.zig");
}
