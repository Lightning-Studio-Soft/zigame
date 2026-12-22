//! `zigame check` for the procedural worlds (docs/PROCGEN.md → "The generator
//! graph" → "What `check` says"): a `Planet` or `TerrainVolume` whose graph
//! file is missing, is not a graph (an unknown node, a cycle, a parameter out
//! of range — each with the node's name), whose edit log is not one, whose
//! relief is as tall as the planet, or which is to be set into a landscape and
//! can't be.
//!
//! Called from `validate.zig`'s scene pass with its collector, so every
//! finding is an ordinary `path: severity: message` diagnostic. A graph
//! problem is reported against the GRAPH FILE's path (that is what the agent
//! edits), naming the entity that uses it.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const project_mod = @import("project.zig");
const asset_path = @import("../assets/asset_path.zig");
const planet = @import("../procgen/planet.zig");
const wfc = @import("../procgen/wfc.zig");
const window_place = @import("../procgen/window_place.zig");
const hierarchy = @import("../scene/hierarchy.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;

/// Largest graph or edit-log file the check reads.
const max_file_bytes: usize = 4 * 1024 * 1024;

/// Check every `Planet` and `TerrainVolume` of `world`. `collector` has
/// `add(severity, path, line, comptime fmt, args)`.
pub fn check(
    allocator: std.mem.Allocator,
    collector: anytype,
    project: *const project_mod.Project,
    world: *const World,
    rel: []const u8,
) error{OutOfMemory}!void {
    var label_buffer: [96]u8 = undefined;
    for (world.entitiesWith(components.Planet)) |entity| {
        const component = world.getComponent(entity, components.Planet) orelse continue;
        const label = labelOf(world, entity, &label_buffer);
        if (component.max_height >= component.radius) {
            try collector.add(.err, rel, null, "{s}: Planet.max_height ({d}) reaches its radius ({d}); the relief would swallow the planet", .{ label, component.max_height, component.radius });
        }
        try checkGraph(allocator, collector, project, rel, label, component.getGraph());
        try checkEdits(allocator, collector, project, rel, label, component.getEdits());
        try checkStructures(allocator, collector, project, rel, label, component.getStructures());
    }
    for (world.entitiesWith(components.TerrainVolume)) |entity| {
        const component = world.getComponent(entity, components.TerrainVolume) orelse continue;
        const label = labelOf(world, entity, &label_buffer);
        if (world.hasComponent(entity, components.Planet)) {
            try collector.add(.warn, rel, null, "{s}: a TerrainVolume beside a Planet does nothing; the entity is a planet", .{label});
            continue;
        }
        // One set into a landscape has the landscape's hills.
        if (!component.cuts_terrain and component.max_height * 2 >= component.size[1]) {
            try collector.add(.warn, rel, null, "{s}: TerrainVolume.max_height ({d}) is half its height ({d}) or more; the hills leave the box", .{ label, component.max_height, component.size[1] });
        }
        if (component.cuts_terrain) try checkCut(collector, world, rel, label, entity);
        try checkGraph(allocator, collector, project, rel, label, component.getGraph());
        try checkEdits(allocator, collector, project, rel, label, component.getEdits());
        try checkStructures(allocator, collector, project, rel, label, component.getStructures());
    }
}

/// A volume with `cuts_terrain` is set into the terrain under its middle, the
/// lowest entity of those with a height map, when the two transforms allow it.
fn checkCut(collector: anytype, world: *const World, rel: []const u8, label: []const u8, entity: Entity) error{OutOfMemory}!void {
    const volume = hierarchy.worldTransform(world, entity);
    var under: ?Entity = null;
    for (world.entitiesWith(components.Terrain)) |candidate| {
        if (under) |before| if (before < candidate) continue;
        const terrain = world.getComponent(candidate, components.Terrain) orelse continue;
        if (terrain.getHeightmap().len == 0) continue;
        if (window_place.over(volume, hierarchy.worldTransform(world, candidate), terrain) != null) under = candidate;
    }
    const why = if (under) |terrain| window_place.refusal(volume, hierarchy.worldTransform(world, terrain)) orelse return else window_place.Why.nothing_under;
    try collector.add(.warn, rel, null, "{s}: TerrainVolume.cuts_terrain, but {s}; it stands as a volume of its own", .{ label, why.text() });
}

/// A named tile set must be inside the project, readable, a tile set, and
/// able to fill its grid: a set that contradicts on every attempt is an
/// error with the cell, and a tile no neighbour fits on some side a warning
/// (docs/PROCGEN.md → "Structures by rule").
fn checkStructures(allocator: std.mem.Allocator, collector: anytype, project: *const project_mod.Project, rel: []const u8, label: []const u8, path: []const u8) error{OutOfMemory}!void {
    if (path.len == 0) return;
    if (!insideProject(path)) {
        try collector.add(.err, rel, null, "{s}: structures \"{s}\" is not a project-relative path under assets/", .{ label, path });
        return;
    }
    const text = project.readFile(allocator, path, wfc.max_json_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try collector.add(.err, rel, null, "{s}: structures \"{s}\" cannot be read ({s}); none are placed until it can", .{ label, path, @errorName(err) });
            return;
        },
    };
    defer allocator.free(text);
    var diag: wfc.Diag = .{};
    const set = wfc.TileSet.parseDiagnosed(text, allocator, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidTileSet => {
            if (diag.tileName().len > 0) {
                try collector.add(.err, path, null, "tile \"{s}\": {s} (the structures of {s})", .{ diag.tileName(), diag.text(), label });
            } else {
                try collector.add(.err, path, null, "{s} (the structures of {s})", .{ diag.text(), label });
            }
            return;
        },
    };
    var layout: wfc.Layout = undefined;
    var where: wfc.Contradiction = .{};
    wfc.solve(&set, 0x5EED, wfc.default_attempts, &layout, &where) catch {
        try collector.add(.err, path, null, "the tiles cannot fill a {d} x {d} grid: every one of {d} attempts ran out of tiles at column {d}, row {d} (the structures of {s})", .{ set.width, set.height, where.attempts, where.column, where.row, label });
        return;
    };
    var warned: [wfc.max_tiles]bool = @splat(false);
    for (0..set.variant_count) |variant| {
        const side = set.deadSide(@intCast(variant)) orelse continue;
        const tile = set.variants[variant].tile;
        if (warned[tile]) continue;
        warned[tile] = true;
        try collector.add(.warn, path, null, "tile \"{s}\": no tile fits its {s} side, so it can only stand where that side faces the grid's edge (the structures of {s})", .{ set.tiles[tile].getName(), @tagName(side), label });
    }
}

/// The graph file must be inside the project, readable and a graph.
fn checkGraph(allocator: std.mem.Allocator, collector: anytype, project: *const project_mod.Project, rel: []const u8, label: []const u8, path: []const u8) error{OutOfMemory}!void {
    if (path.len == 0) return;
    if (!insideProject(path)) {
        try collector.add(.err, rel, null, "{s}: graph \"{s}\" is not a project-relative path under assets/", .{ label, path });
        return;
    }
    const text = project.readFile(allocator, path, max_file_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try collector.add(.err, rel, null, "{s}: graph \"{s}\" cannot be read ({s}); the default graph is used until it can", .{ label, path, @errorName(err) });
            return;
        },
    };
    defer allocator.free(text);
    var diag: planet.Diag = .{};
    var graph = planet.Graph.parseDiagnosed(allocator, text, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidGraph => {
            if (diag.nodeName().len > 0) {
                try collector.add(.err, path, null, "node \"{s}\": {s} (the graph of {s})", .{ diag.nodeName(), diag.text(), label });
            } else {
                try collector.add(.err, path, null, "{s} (the graph of {s})", .{ diag.text(), label });
            }
            return;
        },
    };
    graph.deinit();
}

/// A named edit log must be inside the project and, when it exists, a log.
fn checkEdits(allocator: std.mem.Allocator, collector: anytype, project: *const project_mod.Project, rel: []const u8, label: []const u8, path: []const u8) error{OutOfMemory}!void {
    if (path.len == 0) return;
    if (!insideProject(path)) {
        try collector.add(.err, rel, null, "{s}: edits \"{s}\" is not a project-relative path under assets/", .{ label, path });
        return;
    }
    const text = project.readFile(allocator, path, max_file_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // Named before the first edit wrote it: nothing to check yet.
        error.FileNotFound => return,
        else => {
            try collector.add(.warn, rel, null, "{s}: edit log \"{s}\" cannot be read ({s})", .{ label, path, @errorName(err) });
            return;
        },
    };
    defer allocator.free(text);
    var log = planet.EditLog.init(allocator);
    defer log.deinit();
    log.loadJson(text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidEditLog => try collector.add(.err, path, null, "not a valid edit log (the edits of {s}): {{\"version\": 1, \"edits\": [{{\"op\": \"dig\", \"shape\": \"sphere\", \"at\": [x, y, z], \"radius\": r}}]}}", .{label}),
    };
}

/// A normalised project-relative path under `assets/` that climbs nowhere.
fn insideProject(path: []const u8) bool {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const normalized = asset_path.normalize(&buffer, path) orelse return false;
    if (asset_path.escapesProject(normalized)) return false;
    return std.mem.startsWith(u8, normalized, "assets/");
}

/// `"Name" (id N)` — the same label every other scene check uses.
fn labelOf(world: *const World, entity: Entity, buffer: []u8) []const u8 {
    const name = world.getName(entity) orelse "";
    return std.fmt.bufPrint(buffer, "\"{s}\" (id {d})", .{ name, entity }) catch buffer[0..0];
}

test {
    _ = @import("procgen_check_tests.zig");
}
