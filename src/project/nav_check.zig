//! `zigame check` for navigation (docs/NAVIGATION.md): an agent that something
//! else moves as well, a price for ground there is none of, a door link with no
//! door, an area that covers nothing.
//!
//! All of it is a warning: somebody stands still or takes another way, and
//! nothing breaks. What only the ground itself can tell, such as a patrol point
//! nobody gets to, is `nav_report`'s to say.
//!
//! Called from `validate.zig`'s scene pass with its collector.
const std = @import("std");
const components = @import("../components/mod.zig");
const nav_agent = @import("../components/nav_agent.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const layer_check = @import("layer_check.zig");
const grounds = @import("../nav/grounds.zig");
const Gait = @import("../nav/gait.zig").Gait;
const Rules = @import("../nav/rules.zig").Rules;

const World = world_mod.World;
const Entity = world_mod.Entity;
const Error = error{OutOfMemory};

/// Check everything of navigation in `world`. `collector` has `layers`,
/// `levels` and `add(severity, path, line, comptime fmt, args)`.
pub fn check(collector: anytype, world: *const World, rel: []const u8) Error!void {
    try checkAgents(collector, world, rel);
    for (world.entitiesWith(components.NavArea)) |entity| {
        const area = world.getComponent(entity, components.NavArea).?;
        var buffer: [96]u8 = undefined;
        const label = layer_check.labelOf(world, entity, &buffer);
        if (area.covers == .own_ground) {
            if (!hasGround(world, entity)) try collector.add(.warn, rel, null, "{s}: NavArea covers own_ground and there is none: it goes beside the Collider, the Terrain or the Tilemap it is about, or covers a box", .{label});
        } else if (!(area.size[0] > 0 and area.size[1] > 0 and area.size[2] > 0)) {
            try collector.add(.warn, rel, null, "{s}: NavArea has no size, so it covers nothing (size is half the box, in metres)", .{label});
        }
    }
    for (world.entitiesWith(components.NavLink)) |entity| {
        const link = world.getComponent(entity, components.NavLink).?;
        var buffer: [96]u8 = undefined;
        const label = layer_check.labelOf(world, entity, &buffer);
        const off = link.end - link.start;
        if (@abs(off[0]) + @abs(off[1]) + @abs(off[2]) < 0.05) {
            try collector.add(.warn, rel, null, "{s}: NavLink ends where it starts, so it leads nowhere", .{label});
        }
        if (link.kind != .door) continue;
        const holder = if (link.door == sparse_set.null_entity) entity else link.door;
        if (world.getComponent(holder, components.Door) == null) {
            try collector.add(.warn, rel, null, "{s}: NavLink of kind door has no Door to open: name the entity with one in door", .{label});
        }
    }
    const meshes = world.entitiesWith(components.NavMesh);
    if (meshes.len == 0) return;
    const first = std.mem.min(Entity, meshes);
    for (meshes) |entity| {
        var buffer: [96]u8 = undefined;
        const label = layer_check.labelOf(world, entity, &buffer);
        if (entity != first) try collector.add(.warn, rel, null, "{s}: a scene has one NavMesh, and an earlier one counts", .{label});
        var names = std.mem.splitScalar(u8, world.getComponent(entity, components.NavMesh).?.getIgnoreLayers(), ',');
        while (names.next()) |text| {
            const name = std.mem.trim(u8, text, " \t");
            if (name.len == 0 or collector.layers.indexOf(name) != null) continue;
            try collector.add(.warn, rel, null, "{s}: NavMesh ignores the layer \"{s}\", which this project does not declare (\"collision\": {{\"layers\": [...]}} in project.json)", .{ label, name });
        }
    }
}

fn checkAgents(collector: anytype, world: *const World, rel: []const u8) Error!void {
    const rules: Rules = .of(world, &collector.layers, &.{});
    var gaits: [grounds.max_grounds]Gait = undefined;
    var count: usize = 0;
    var told = false;
    for (world.entitiesWith(components.NavAgent)) |entity| {
        const agent = world.getComponent(entity, components.NavAgent).?;
        var buffer: [96]u8 = undefined;
        const label = layer_check.labelOf(world, entity, &buffer);
        try checkCosts(collector, world, rel, label, agent.getCosts());
        if (!agent.enabled) continue;
        if (otherMover(world, entity)) |other| try collector.add(.warn, rel, null, "{s}: {s}", .{ label, other });

        const gait: Gait = .of(world, &collector.layers, &rules, entity);
        for (gaits[0..count]) |*known| {
            if (known.mask == gait.mask and known.size.rounded().eql(gait.size.rounded())) break;
        } else if (count < gaits.len) {
            gaits[count] = gait;
            count += 1;
        } else if (!told) {
            told = true;
            try collector.add(.warn, rel, null, "{s} is a ninth size of NavAgent, and a level has the ground for {d}: it walks on that of a bigger one. Give agents of about one size the same radius and height", .{ label, grounds.max_grounds });
        }
    }
}

/// What else moves an agent, and what to do about it.
fn otherMover(world: *const World, entity: Entity) ?[]const u8 {
    const walks = world.hasComponent(entity, components.CharacterBody);
    if (world.getComponent(entity, components.PlayerController)) |player| {
        if (walks and player.enabled) return "a NavAgent and a PlayerController both move it: switch one of them off";
    }
    if (world.getComponent(entity, components.Mover)) |mover| switch (mover.mode) {
        .oscillate, .rotate => if (mover.enabled) return "a NavAgent and a Mover that oscillates or rotates both move it: a Mover beside an agent only gives it waypoints",
        .waypoints, .look_at => {},
    };
    if (walks) return null;
    const body = world.getComponent(entity, components.RigidBody) orelse return null;
    return switch (body.motion) {
        .dynamic => "a NavAgent moves the Transform of a dynamic RigidBody, and physics moves it back: give it a CharacterBody in its place",
        .static => "a NavAgent moves a static RigidBody, which physics holds still: give it a CharacterBody in its place",
        .kinematic => null,
    };
}

fn hasGround(world: *const World, entity: Entity) bool {
    if (world.getComponent(entity, components.Tilemap)) |map| if (map.solid != .none) return true;
    return world.hasComponent(entity, components.Collider) or world.hasComponent(entity, components.Terrain) or
        world.hasComponent(entity, components.Planet) or world.hasComponent(entity, components.TerrainVolume);
}

/// Every price an agent names: written as `kind=number`, for a kind of ground
/// that is there.
fn checkCosts(collector: anytype, world: *const World, rel: []const u8, label: []const u8, text: []const u8) Error!void {
    var entries = std.mem.splitScalar(u8, text, ',');
    while (entries.next()) |entry| {
        const written = std.mem.trim(u8, entry, " \t");
        if (written.len == 0) continue;
        const cost = nav_agent.Costs.read(written) orelse {
            try collector.add(.warn, rel, null, "{s}: NavAgent.costs has \"{s}\", which is no price: write kind=number, as in \"mud=5, water=0\"", .{ label, written });
            continue;
        };
        // A level's areas may be in another scene.
        if (collector.levels.len > 0) continue;
        for (world.entitiesWith(components.NavArea)) |entity| {
            if (std.mem.eql(u8, world.getComponent(entity, components.NavArea).?.getName(), cost.kind)) break;
        } else try collector.add(.warn, rel, null, "{s}: NavAgent.costs has a price for \"{s}\", and no NavArea in this scene has that name", .{ label, cost.kind });
    }
}

test {
    _ = @import("nav_check_tests.zig");
}
