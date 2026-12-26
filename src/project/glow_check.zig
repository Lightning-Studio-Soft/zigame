//! `zigame check` for what glows in a scene whose light bounces (docs/RENDERING.md →
//! "What glows"): a strip, a bulb or a candle shows too little of itself for the probes
//! and lights nothing, whatever its strength, and one a little larger throws only a part.
//! Said once a scene, of the one whose light is missed most, and not of one that has a
//! `Light` beside it.
//!
//! Whose glow counts is asked of the renderer's own measure (`gpu/glow_share.zig`).
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const asset_path = @import("../assets/asset_path.zig");
const culling = @import("../gpu/culling.zig");
const glow_groups = @import("../gpu/glow_groups.zig");
const glow_share = @import("../gpu/glow_share.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const primitive_mesh = @import("../scene/mesh/primitive.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;

/// Metres from a thing within which a `Light` is taken for its own.
const beside: f32 = 1;
/// The least light worth a word, as the `intensity` of a `Light` that gives as much: a
/// coin that shimmers is not a lamp.
const least_light: f32 = 0.1;
/// The least part of a thing's light worth a word: a twentieth less is not seen.
const least_part: f32 = 0.05;

/// One mesh of a model, and how brightly it glows.
const Part = struct {
    name: []const u8,
    shape: Shape,
    transform: math.Mat,
    shine: f32,
};

/// What of a mesh the measure asks for.
const Shape = struct {
    faces: glow_share.Faces = .{},
    box: culling.Box,

    fn of(mesh: *const mesh_mod.Mesh) Shape {
        var shape: Shape = .{ .box = .{ .min = @splat(std.math.inf(f32)), .max = @splat(-std.math.inf(f32)) } };
        for (mesh.vertices) |vertex| {
            for (&shape.box.min, &shape.box.max, [3]f32{ vertex.px, vertex.py, vertex.pz }) |*low, *high, lane| {
                low.* = @min(low.*, lane);
                high.* = @max(high.*, lane);
            }
        }
        var index: usize = 0;
        while (index + 3 <= mesh.indices.len) : (index += 3) {
            const corners = mesh.indices[index..][0..3];
            if (@max(corners[0], corners[1], corners[2]) >= mesh.vertices.len) continue;
            const from = mesh.vertices[corners[0]];
            var edges: [2][3]f32 = undefined;
            for (&edges, corners[1..]) |*edge, corner| {
                const to = mesh.vertices[corner];
                edge.* = .{ to.px - from.px, to.py - from.py, to.pz - from.pz };
            }
            shape.faces.add(edges[0], edges[1]);
        }
        return shape;
    }

    /// Square metres it shows of itself where `matrix` stands it.
    fn shown(self: *const Shape, matrix: math.Mat) f32 {
        var sides: [3]f32 = undefined;
        for (&sides, self.box.min, self.box.max) |*side, low, high| side.* = high - low;
        return glow_share.shownAt(self.faces, sides, matrix);
    }
};

/// What glows in the project's models and material files, kept as `validate.zig` reads them.
pub const Known = struct {
    arena: std.heap.ArenaAllocator,
    models: std.StringHashMapUnmanaged([]const Part) = .empty,
    materials: std.StringHashMapUnmanaged(f32) = .empty,
    shapes: std.StringHashMapUnmanaged(Shape) = .empty,

    pub fn init(allocator: std.mem.Allocator) Known {
        return .{ .arena = .init(allocator) };
    }

    pub fn deinit(self: *Known) void {
        self.arena.deinit();
    }

    /// Keep what glows in `model`, just read from `path`: once, however many draw it.
    pub fn keepModel(self: *Known, path: []const u8, model: *const gltf.Model) error{OutOfMemory}!void {
        const arena = self.arena.allocator();
        if (self.models.contains(path)) return;
        var parts: std.ArrayList(Part) = .empty;
        for (model.primitives) |*primitive| {
            const own: ?*const gltf.Material = if (primitive.material) |index| &model.materials[index] else null;
            const shine = if (own) |material| if (material.unlit) 0 else brightest(material.emissive) else 0;
            try parts.append(arena, .{ .name = try arena.dupe(u8, primitive.name), .shape = .of(&primitive.mesh), .transform = primitive.transform, .shine = shine });
        }
        try self.models.put(arena, try arena.dupe(u8, path), parts.items);
    }

    /// Keep how brightly the material file at `path` glows.
    pub fn keepMaterial(self: *Known, path: []const u8, material: *const components.MaterialComponent) error{OutOfMemory}!void {
        const arena = self.arena.allocator();
        if (self.materials.contains(path)) return;
        try self.materials.put(arena, try arena.dupe(u8, path), shineOf(material));
    }

    /// The built-in mesh of that name, as the renderer makes it.
    fn builtIn(self: *Known, name: []const u8) error{OutOfMemory}!?Shape {
        const arena = self.arena.allocator();
        if (self.shapes.get(name)) |shape| return shape;
        const primitive = primitive_mesh.Primitive.fromName(name) orelse return null;
        var mesh = primitive.build(arena) catch return error.OutOfMemory;
        defer mesh.deinit();
        const shape: Shape = .of(&mesh);
        try self.shapes.put(arena, try arena.dupe(u8, name), shape);
        return shape;
    }
};

/// A mesh of the scene that glows, how much it shows of itself, and what it counts for
/// beside the others.
const Seen = struct {
    entity: Entity,
    metres: f32,
    counts: f32,
    shine: f32,
    box: culling.Box,

    const All = struct {
        list: std.ArrayList(Seen) = .empty,

        pub fn counts(self: *All, id: u32, metres: f32) void {
            self.list.items[id].counts = metres;
        }
    };
};

/// How much light nobody gets from what glows too small, and the share it does throw.
const Lost = struct {
    light: f32 = 0,
    share: f32 = 1,
};

/// Look at what glows in `world`. `collector` has
/// `add(severity, path, line, comptime fmt, args) error{OutOfMemory}!void`.
pub fn check(collector: anytype, known: *Known, world: *const World, rel: []const u8) error{OutOfMemory}!void {
    const environment = components.environment_mod.active(world) orelse return;
    if (environment.bounced_light == .off) return;
    const arena = known.arena.allocator();
    var seen: Seen.All = .{};
    for (world.entitiesWith(components.MeshRenderer)) |entity| try lookAt(known, world, entity, &seen.list);
    var groups: glow_groups.GlowGroups = .init(arena);
    for (seen.list.items, 0..) |*part, id| {
        var middle: [3]f32 = undefined;
        for (&middle, part.box.min, part.box.max) |*lane, low, high| lane.* = low + (high - low) / 2;
        _ = groups.put(@intCast(id), .{ .at = middle, .metres = part.metres, .shine = part.shine });
    }
    groups.renew(&seen, null);
    var worst: Lost = .{};
    var its: ?Entity = null;
    var more: usize = 0;
    var parts: []const Seen = seen.list.items;
    while (parts.len > 0) {
        const entity = parts[0].entity;
        var count: usize = 1;
        while (count < parts.len and parts[count].entity == entity) count += 1;
        const lost = lostBy(world, parts[0..count]);
        parts = parts[count..];
        if (lost.light < least_light) continue;
        if (its) |other| {
            more += 1;
            if (worst.light > lost.light or (worst.light == lost.light and other < entity)) continue;
        }
        its = entity;
        worst = lost;
    }
    const found = its orelse return;
    var label_buffer: [96]u8 = undefined;
    const label = labelOf(world, found, &label_buffer);
    var share_buffer: [64]u8 = undefined;
    const percent: u32 = @intFromFloat(@round(worst.share * 100));
    const share = if (percent == 0)
        ""
    else if (more == 0)
        std.fmt.bufPrint(&share_buffer, " with more than {d} % of its glow", .{percent}) catch ""
    else
        std.fmt.bufPrint(&share_buffer, " with more than a part of its glow, the first with {d} %", .{percent}) catch "";
    const advice = " (its glow is smaller than about a computer screen): put a Light beside it (along a strip several in a row), and that light bounces";
    if (more == 0) {
        try collector.add(.warn, rel, null, "{s}: it glows, but is too small or too thin to light what is around it{s}" ++ advice, .{ label, share });
    } else {
        try collector.add(.warn, rel, null, "{s} and {d} more: they glow, but each is too small or too thin to light what is around it{s}" ++ advice, .{ label, more, share });
    }
}

/// Add each mesh of `entity` that glows to `seen`.
fn lookAt(known: *Known, world: *const World, entity: Entity, seen: *std.ArrayList(Seen)) error{OutOfMemory}!void {
    const component = world.getComponent(entity, components.MeshRenderer) orelse return;
    if (!component.visible) return;
    const own = world.getComponent(entity, components.MaterialComponent);
    if (own) |material| if (material.unlit) return;
    const from_file: ?f32 = if (component.getMaterial().len > 0) known.materials.get(component.getMaterial()) orelse 0 else null;
    const worn: ?f32 = if (own) |material| (if (shineOf(material) > 0) shineOf(material) else from_file) else from_file;
    const matrix = world_matrices.worldOf(world, entity);
    const mesh = component.getMesh();
    if (components.mesh_renderer_mod.isPrimitiveMesh(mesh)) {
        const shape = (try known.builtIn(mesh)) orelse return;
        try add(known, seen, entity, &shape, matrix, worn orelse 0);
    } else {
        const ref = asset_path.parseRef(mesh);
        for (known.models.get(ref.path) orelse return) |*part| {
            if (ref.fragment) |fragment| if (!std.mem.eql(u8, part.name, fragment)) continue;
            try add(known, seen, entity, &part.shape, math.mul(part.transform, matrix), worn orelse part.shine);
        }
    }
}

fn add(known: *Known, seen: *std.ArrayList(Seen), entity: Entity, shape: *const Shape, matrix: math.Mat, shine: f32) error{OutOfMemory}!void {
    if (!(shine > 0)) return;
    const metres = shape.shown(matrix);
    if (!std.math.isFinite(metres)) return;
    try seen.append(known.arena.allocator(), .{ .entity = entity, .metres = metres, .counts = metres, .shine = shine, .box = culling.transformBox(shape.box, matrix) });
}

/// The light one thing gives off, by its `parts`, and nobody has of it, or none: it is large
/// enough, or stands with others that are together, or a lamp stands beside it. As the
/// `intensity` of a `Light` as bright.
fn lostBy(world: *const World, parts: []const Seen) Lost {
    var lost: f32 = 0;
    var thrown: f32 = 0;
    var whole = false;
    // With what glows beside it: many weak pieces close together are missed as one is.
    var here: f32 = 0;
    var around: culling.Box = .{ .min = @splat(std.math.inf(f32)), .max = @splat(-std.math.inf(f32)) };
    for (parts) |*part| {
        const share = glow_share.share(part.counts);
        lost += part.metres * part.shine * (1 - share);
        thrown += part.metres * part.shine * share;
        whole = whole or share > 1 - least_part;
        here = @max(here, part.counts * part.shine * (1 - share));
        for (&around.min, &around.max, part.box.min, part.box.max) |*low, *high, least, most| {
            low.* = @min(low.*, least);
            high.* = @max(high.*, most);
        }
    }
    // What lights the room by a large part of itself is no thin thing, whatever hangs on it.
    const missed = @max(lost, here);
    if (!(missed >= least_light) or !(lost > if (whole) thrown else least_part * (lost + thrown))) return .{};
    return if (hasLamp(world, around)) .{} else .{ .light = missed, .share = thrown / (lost + thrown) };
}

/// Whether a lamp that isn't the sun stands in `box` or right beside it.
fn hasLamp(world: *const World, box: culling.Box) bool {
    for (world.entitiesWith(components.LightComponent)) |entity| {
        const light = world.getComponent(entity, components.LightComponent) orelse continue;
        if (light.kind == .directional) continue;
        const at: [4]f32 = world_matrices.positionOf(world, entity);
        var squared: f32 = 0;
        for (at[0..3], box.min, box.max) |lane, low, high| {
            const off = @max(low - lane, lane - high, 0);
            squared += off * off;
        }
        if (squared <= beside * beside) return true;
    }
    return false;
}

fn shineOf(material: *const components.MaterialComponent) f32 {
    if (material.unlit) return 0;
    const glow: [4]f32 = material.emissiveRadiance();
    return brightest(glow[0..3].*);
}

fn brightest(glow: [3]f32) f32 {
    const most = @max(glow[0], glow[1], glow[2]);
    return if (std.math.isFinite(most)) @max(most, 0) else 0;
}

fn labelOf(world: *const World, entity: Entity, buffer: []u8) []const u8 {
    if (world.getName(entity)) |name| {
        return std.fmt.bufPrint(buffer, "\"{s}\" (id {d})", .{ name, entity }) catch "entity";
    }
    return std.fmt.bufPrint(buffer, "entity {d}", .{entity}) catch "entity";
}

test {
    _ = @import("glow_check_tests.zig");
}
