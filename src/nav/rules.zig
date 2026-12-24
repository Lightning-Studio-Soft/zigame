//! What a level says about its navigation as a whole: its `NavMesh`, or the
//! defaults of one (docs/NAVIGATION.md → "Sizes").
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const layers_mod = @import("../physics/layers.zig");
const settings_mod = @import("settings.zig");
const Lay = @import("lay.zig").Lay;

const Entity = world_mod.Entity;

pub const Rules = struct {
    /// The body a question without an agent is about.
    size: settings_mod.AgentSize = .{},
    /// The collision layers that are ground or in the way, a bit each.
    mask: u16 = 0xffff,
    /// Side of a cell, or 0 for a third of the radius.
    cell: f32 = 0,
    /// Whether ways off the edges of the ground are looked for.
    links: bool = true,
    /// Ground built before anybody walks there: metres round a place.
    ahead: f32 = 0,
    middle: [3]f32 = .{ 0, 0, 0 },

    /// The first `NavMesh` of a scene, by its number, counts.
    pub fn of(world: *const world_mod.World, matrix: *const layers_mod.Matrix, lay: *const Lay) Rules {
        const entities = world.entitiesWith(components.NavMesh);
        if (entities.len == 0) return .{};
        const entity = std.mem.min(Entity, entities);
        const own = world.getComponent(entity, components.NavMesh) orelse return .{};
        const size: settings_mod.AgentSize = .{ .radius = own.radius, .height = own.height, .step = own.step_height, .max_slope_deg = own.max_slope_deg };
        var rules: Rules = .{
            .size = size.clean(),
            .cell = if (own.cell > 0) own.cell else 0,
            .links = own.links,
            .ahead = if (own.ahead > 0) @min(own.ahead, 4000) else 0,
        };
        const place = hierarchy.worldTransform(world, entity).position;
        rules.middle = lay.on(.{ place[0], place[1], place[2] });
        var names = std.mem.splitScalar(u8, own.getIgnoreLayers(), ',');
        while (names.next()) |text| {
            const name = std.mem.trim(u8, text, " \t");
            if (name.len == 0) continue;
            const layer = matrix.indexOf(name) orelse continue;
            rules.mask &= ~(@as(u16, 1) << @intCast(layer));
        }
        return rules;
    }
};

test {
    _ = @import("rules_tests.zig");
}
