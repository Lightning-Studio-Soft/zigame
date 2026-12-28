//! `zigame check` for `Ragdoll` (docs/PHYSICS.md → "A character that falls"):
//! whether each one can fall at all, the body it is written to fall with, and
//! the clips it gets up by, asked of the model that has to have them.
//!
//! An **error** is one that never falls (no model on its entity, no skeleton in
//! it, a 2D project); a **warning** is one that can't fall as it stands in the
//! scene (mirrored, or of no size a body has), or falls and not as it reads: a
//! body file that isn't there, more limbs than a body has parts, a clip or a
//! loose bone the model does not have,
//! two characters one capsule carries, one that falls on the host of a match
//! and nowhere else. The body file's own rows are `body_check.zig`'s.
//!
//! Called from `validate.zig`'s scene pass with its collector. A model that
//! will not load is the mesh check's to report.
const std = @import("std");
const components = @import("../components/mod.zig");
const component_registry = @import("../ecs/component_registry.zig");
const world_mod = @import("../ecs/world.zig");
const replication = @import("../net/replication.zig");
const project_mod = @import("project.zig");
const physics_settings = @import("physics_settings.zig");
const asset_path = @import("../assets/asset_path.zig");
const gltf = @import("../assets/gltf.zig");
const import_settings = @import("../assets/import_settings.zig");
const layer_names = @import("../animation/layer_names.zig");
const rig_mod = @import("../animation/rig.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const body_cache = @import("../physics/body_cache.zig");
const body_plan = @import("../physics/body_plan.zig");
const getting_up = @import("../physics/getting_up.zig");
const layer_check = @import("layer_check.zig");
const shell_word = @import("../util/shell_word.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Hint = layer_check.Hint;

/// Check the `Ragdoll` of every entity in `world`. `collector` has
/// `add(severity, path, line, comptime fmt, args)` and `isAlone(path)`.
pub fn check(allocator: Allocator, collector: anytype, project: *const project_mod.Project, registry: *const component_registry.ComponentRegistry, world: *const World, rel: []const u8) error{OutOfMemory}!void {
    var loaded: layer_check.Loaded = .{};
    defer loaded.deinit();
    var carried: std.AutoHashMapUnmanaged(Entity, void) = .empty;
    defer carried.deinit(allocator);
    var bodies: body_cache.Cache = .{};
    defer bodies.deinit(allocator);
    const settings: ?physics_settings.Settings = project.manifest().physicsSettings() catch null;
    const flat = settings != null and settings.?.mode == .@"2d";
    var falls: ?Entity = null;
    for (world.entitiesWith(components.Ragdoll)) |entity| {
        const ragdoll = world.getComponent(entity, components.Ragdoll) orelse continue;
        var buffer: [96]u8 = undefined;
        const label = layer_check.labelOf(world, entity, &buffer);
        if (flat) {
            try collector.add(.err, rel, null, "{s}: Ragdoll does nothing in a 2D project: characters fall in 3D ones", .{label});
            continue;
        }
        const mesh: []const u8 = if (world.getComponent(entity, components.MeshRenderer)) |renderer| renderer.getMesh() else "";
        const path = asset_path.parseRef(mesh).path;
        if (asset_path.kindOf(path) != .gltf) {
            try collector.add(.err, rel, null, "{s}: Ragdoll has no skeleton to fall with: it goes on the entity whose MeshRenderer draws the character's .glb", .{label});
            continue;
        }
        const model = (try loaded.get(allocator, project, path)) orelse continue;
        if (model.skins.len == 0) {
            try collector.add(.err, rel, null, "{s}: Ragdoll never falls: {s} has no skeleton", .{ label, path });
            continue;
        }
        const body = ragdoll.getBody();
        const usable = body.len > 0 and !asset_path.escapesProject(body) and project.exists(body);
        const import_root = import_settings.read(allocator, project, path).modelImport().rootMatrix();
        const entry = bodies.get(allocator, project.root, path, if (usable) body else "", model, import_root) orelse {
            try collector.add(.err, rel, null, "{s}: Ragdoll never falls: {s} {s}", .{ label, path, rig_mod.whyNone(model) });
            continue;
        };
        if (entry.sheared) |bone| {
            try collector.add(.err, rel, null, "{s}: Ragdoll never falls: {s} gives its bone \"{s}\" a matrix that shears or is flat, which no body turns; write its move, turn and scale instead", .{ label, path, model.nodes[bone].name });
            continue;
        }
        if (falls == null) falls = entity;
        if (entry.unfit(world_matrices.worldOf(world, entity))) |why| {
            try collector.add(.warn, rel, null, "{s}: Ragdoll can't fall as it stands here: {s}", .{ label, why });
        }
        if (entry.stiff > 0) {
            try collector.add(.warn, rel, null, "{s}: Ragdoll falls with {d} limb{s} of {s} stiff: a body has at most {d} parts (zigame body <dir> make {f} saves it, to give others theirs)", .{ label, entry.stiff, if (entry.stiff == 1) "" else "s", path, body_plan.max_parts, shell_word.ofProject(path, "<model>") });
        }
        if (body.len > 0 and !usable) {
            try collector.add(.warn, rel, null, "{s}: Ragdoll falls with \"{s}\", which is not there; a body is fitted to {s} instead (zigame body <dir> make {f} saves one)", .{ label, body, path, shell_word.ofProject(path, "<model>") });
        }
        for (std.enums.values(components.RagdollSide)) |side| {
            const clip = ragdoll.getClip(side);
            if (clip.len == 0 or getting_up.clipNamed(model, clip) != null) continue;
            var hint = Hint.of(layer_names.nearestClip(model, clip));
            try collector.add(.warn, rel, null, "{s}: Ragdoll gets up from its {s} by the clip \"{s}\", which {s} does not have{s}; it rises without one", .{ label, @tagName(side), clip, path, hint.text() });
        }
        try checkLoose(collector, entry, ragdoll, model, .{ .path = path, .rel = rel, .label = label });
        try checkSent(allocator, collector, registry, world, entity, rel, label);
        const carrier = components.ragdoll_mod.carrierOf(world, entity);
        const known = try carried.getOrPut(allocator, carrier);
        if (known.found_existing) {
            var carrier_buffer: [96]u8 = undefined;
            try collector.add(.warn, rel, null, "{s}: Ragdoll is carried by {s}, which carries another one; it moves with the nearer of the two", .{ label, layer_check.labelOf(world, carrier, &carrier_buffer) });
        }
    }
    // A level stands on what the scene it is loaded under has, and the other way round.
    if (falls) |entity| if (!hasGround(world) and try collector.isAlone(rel)) {
        var buffer: [96]u8 = undefined;
        try collector.add(.warn, rel, null, "{s}: Ragdoll falls through the ground: nothing in this scene is solid; give the ground a RigidBody with motion static and a Collider", .{layer_check.labelOf(world, entity, &buffer)});
    };
}

/// Whether anything in `world` is ground to land on. A script can make some, so
/// without any it is a warning.
fn hasGround(world: *const World) bool {
    for (world.entitiesWith(components.RigidBody)) |entity| {
        const body = world.getComponent(entity, components.RigidBody) orelse continue;
        if (!body.is_trigger and world.getComponent(entity, components.Collider) != null) return true;
    }
    for (world.entitiesWith(components.Tilemap)) |entity| {
        if ((world.getComponent(entity, components.Tilemap) orelse continue).solid != .none) return true;
    }
    inline for (.{ components.Terrain, components.TerrainVolume, components.Planet }) |Ground| {
        if (world.entitiesWith(Ground).len > 0) return true;
    }
    return false;
}

/// Whether a match that sends this character sends its falls too
/// (docs/NETWORKING.md → "Characters that fall").
fn checkSent(allocator: Allocator, collector: anytype, registry: *const component_registry.ComponentRegistry, world: *const World, entity: Entity, rel: []const u8, label: []const u8) error{OutOfMemory}!void {
    if (world.getComponent(entity, components.Replicated)) |replicated| switch (replicated.howMuchOf("Ragdoll")) {
        .all => {},
        .some => try collector.add(.warn, rel, null, "{s}: Replicated sends single fields of Ragdoll: on another machine it stands while the host's lies. Send all of it: \"fields\": \"Animator, Ragdoll\"", .{label}),
        .nothing => {
            const has = if (replicated.fields_len == 0) "Transform" else replicated.getFields();
            const lacks = "{s}: Replicated doesn't send its Ragdoll: on another machine it stands while the host's lies. ";
            if (try hasRoom(allocator, registry, replicated, has)) {
                try collector.add(.warn, rel, null, lacks ++ "Add Ragdoll to its fields: \"{s}, Ragdoll\"", .{ label, has });
            } else {
                try collector.add(.warn, rel, null, lacks ++ "\"{s}\" leaves no room for it: take out what the other machines don't need, and add Ragdoll", .{ label, has });
            }
        },
    } else {
        var above = world.getParent(entity);
        var steps: u32 = 0;
        while (above) |carrier| : ({
            above = world.getParent(carrier);
            steps += 1;
        }) {
            if (steps > 64) return;
            if (world.getComponent(carrier, components.Replicated) == null) continue;
            return collector.add(.warn, rel, null, "{s}: Ragdoll isn't sent, and what it stands under is: on another machine it stands while the host's lies. Give it \"Replicated\": {{\"fields\": \"Animator, Ragdoll\", \"velocity\": false}}", .{label});
        }
    }
}

/// Whether all of a `Ragdoll` can be sent beside `fields`: a list has so many
/// letters, and an entity so many values (`replication.max_slots`).
fn hasRoom(allocator: Allocator, registry: *const component_registry.ComponentRegistry, replicated: *const components.Replicated, fields: []const u8) error{OutOfMemory}!bool {
    const list = try std.fmt.allocPrint(allocator, "{s}, Ragdoll", .{fields});
    defer allocator.free(list);
    var longer = replicated.*;
    longer.setFields(list);
    if (longer.getFields().len < list.len) return false;
    var layout = replication.buildLayout(allocator, registry, &longer, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManySlots => return false,
        // What isn't there is another matter.
        error.UnknownComponent, error.UnknownField => return true,
    };
    layout.deinit(allocator);
    return true;
}

const Where = struct { path: []const u8, rel: []const u8, label: []const u8 };

/// Every name of `Ragdoll.loose` that no part of its body answers to.
fn checkLoose(collector: anytype, entry: *const body_cache.Entry, ragdoll: *const components.Ragdoll, model: *const gltf.Model, where: Where) error{OutOfMemory}!void {
    var names = components.ragdoll_mod.LooseNames.init(ragdoll.getLoose());
    while (names.next()) |named| {
        if (entry.looseNamed(model, named) != null) continue;
        var hint = Hint.of(layer_names.nearestBone(model, named.bone));
        try collector.add(.warn, where.rel, null, "{s}: Ragdoll hangs \"{s}\" loose, which {s} does not have{s}; nothing hangs from it", .{ where.label, named.bone, where.path, hint.text() });
    }
}

test {
    _ = @import("ragdoll_check_tests.zig");
}
