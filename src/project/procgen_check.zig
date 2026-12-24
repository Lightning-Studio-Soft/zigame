//! `zigame check` for the procedural worlds (docs/PROCGEN.md → "The generator
//! graph" → "What `check` says"): a `Planet` or `TerrainVolume` whose graph
//! file is missing, is not a graph (an unknown node, a cycle, a parameter out
//! of range — each with the node's name), whose edit log is not one, whose
//! relief is as tall as the planet, or which is to be set into a landscape and
//! can't be, or not all of it.
//!
//! Called from `validate.zig`'s scene pass with its collector, so every
//! finding is an ordinary `path: severity: message` diagnostic. A graph
//! problem is reported against the GRAPH FILE's path (that is what the agent
//! edits), naming the entity that uses it.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const project_mod = @import("project.zig");
const newer_file = @import("newer_file.zig");
const asset_path = @import("../assets/asset_path.zig");
const planet = @import("../procgen/planet.zig");
const wfc = @import("../procgen/wfc.zig");
const window_place = @import("../procgen/window_place.zig");
const height_files = @import("../terrain/height_files.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const blocking_io = @import("../util/blocking_io.zig");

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
        try checkGraph(allocator, collector, project, rel, label, component.getGraph());
        try checkEdits(allocator, collector, project, rel, label, component.getEdits());
        try checkStructures(allocator, collector, project, rel, label, component.getStructures());
    }
    try checkCuts(allocator, collector, project, world, rel);
}

/// Set every volume with `cuts_terrain` into its landscape as the Session does
/// (`ops/terrain_window_ops.zig`), the lowest entity first, and say which stay
/// out of it and why.
fn checkCuts(allocator: std.mem.Allocator, collector: anytype, project: *const project_mod.Project, world: *const World, rel: []const u8) error{OutOfMemory}!void {
    var asking: std.ArrayList(Entity) = .empty;
    defer asking.deinit(allocator);
    for (world.entitiesWith(components.TerrainVolume)) |entity| {
        const component = world.getComponent(entity, components.TerrainVolume) orelse continue;
        if (component.cuts_terrain and !world.hasComponent(entity, components.Planet)) try asking.append(allocator, entity);
    }
    std.mem.sort(Entity, asking.items, {}, std.sort.asc(Entity));
    var cuts = Cuts{ .allocator = allocator, .project = project };
    defer cuts.deinit();
    for (asking.items) |entity| try cuts.setIn(collector, world, rel, entity);
}

/// The squares given away so far, and the size of each map somebody asked for.
const Cuts = struct {
    allocator: std.mem.Allocator,
    project: *const project_mod.Project,
    squares: window_place.Squares = .{},
    maps: std.AutoHashMapUnmanaged(Entity, ?u32) = .empty,

    fn deinit(self: *Cuts) void {
        self.squares.deinit(self.allocator);
        self.maps.deinit(self.allocator);
        self.* = undefined;
    }

    fn setIn(self: *Cuts, collector: anytype, world: *const World, rel: []const u8, entity: Entity) error{OutOfMemory}!void {
        const component = world.getComponent(entity, components.TerrainVolume) orelse return;
        const size = [3]f32{ component.size[0], component.size[1], component.size[2] };
        const volume = hierarchy.worldTransform(world, entity);
        var label_buffer: [96]u8 = undefined;
        const label = labelOf(world, entity, &label_buffer);
        // The lowest entity of the terrains with a height map its middle is over.
        var under: ?Entity = null;
        var offset: [3]f32 = undefined;
        for (world.entitiesWith(components.Terrain)) |candidate| {
            if (under) |before| if (before < candidate) continue;
            const terrain = world.getComponent(candidate, components.Terrain) orelse continue;
            if (terrain.getHeightmap().len == 0) continue;
            offset = window_place.over(volume, hierarchy.worldTransform(world, candidate), terrain) orelse continue;
            under = candidate;
        }
        const land = under orelse return refuse(collector, rel, label, .nothing_under);
        const terrain = world.getComponent(land, components.Terrain) orelse return;
        const ground = hierarchy.worldTransform(world, land);
        if (window_place.refusal(volume, ground)) |why| return refuse(collector, rel, label, why);
        // A map that can't be read is said of its terrain (`render_check.zig`).
        if (try self.quadsOf(land, terrain)) |quads| {
            const lie = window_place.Lie.of(offset, ground, terrain, quads, size) orelse return refuse(collector, rel, label, .small_map);
            if (self.squares.holder(land, lie.opening)) |holder| {
                var holder_buffer: [96]u8 = undefined;
                const wide = @as(f32, @floatFromInt(lie.opening.quads)) * lie.step;
                return collector.add(.warn, rel, null, "{s}: TerrainVolume.cuts_terrain, but {s} has a part of its square of the terrain, {d} m a side: move them apart, or make them one; it stands as a volume of its own", .{ label, labelOf(world, holder, &holder_buffer), wide });
            }
            if (try self.squares.take(self.allocator, land, lie.opening, entity)) |why| return refuse(collector, rel, label, why);
        }
        for (world.entitiesWith(components.Terrain)) |other| {
            if (other == land) continue;
            const beside = world.getComponent(other, components.Terrain) orelse continue;
            if (!window_place.reachesOver(volume, size, ground, terrain, hierarchy.worldTransform(world, other), beside)) continue;
            var land_buffer: [96]u8 = undefined;
            var other_buffer: [96]u8 = undefined;
            return collector.add(.warn, rel, null, "{s}: TerrainVolume reaches over the edge of {s} onto {s}; only the terrain under its middle is left open for it, so it ends in a wall at that edge: keep it on one", .{ label, labelOf(world, land, &land_buffer), labelOf(world, other, &other_buffer) });
        }
    }

    fn refuse(collector: anytype, rel: []const u8, label: []const u8, why: window_place.Why) error{OutOfMemory}!void {
        try collector.add(.warn, rel, null, "{s}: TerrainVolume.cuts_terrain, but {s}; it stands as a volume of its own", .{ label, why.text() });
    }

    /// Quads along the map of `terrain`, by its files' headers, or null for one
    /// that can't be used.
    fn quadsOf(self: *Cuts, entity: Entity, terrain: *const components.Terrain) error{OutOfMemory}!?u32 {
        const slot = try self.maps.getOrPut(self.allocator, entity);
        if (slot.found_existing) return slot.value_ptr.*;
        slot.value_ptr.* = null;
        var report: height_files.Report = .{};
        const plan = height_files.inspect(self.allocator, .{ .io = blocking_io.io(), .root = self.project.root }, terrain.getHeightmap(), &report) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Refused => return null,
        };
        slot.value_ptr.* = plan.side() - 1;
        return slot.value_ptr.*;
    }
};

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
        error.InvalidEditLog => {
            var words: [newer_file.max_words]u8 = undefined;
            if (newer_file.inText(allocator, .edits, text, &words)) |why| return collector.add(.err, path, null, "{s} (the edits of {s})", .{ why, label });
            try collector.add(.err, path, null, "not a valid edit log (the edits of {s}): {{\"version\": 1, \"edits\": [{{\"op\": \"dig\", \"shape\": \"sphere\", \"at\": [x, y, z], \"radius\": r}}]}}", .{label});
        },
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
