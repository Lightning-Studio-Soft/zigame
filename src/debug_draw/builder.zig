//! **The debug draw: what the simulation thinks is there, drawn over the
//! picture** (docs/PHYSICS.md → "Seeing it: the
//! debug draw").
//!
//! `Builder.build` walks a `World` once per frame and appends the lines of
//! every layer that is on into an overlay `Batch`; the editor's preview, the
//! headless screenshot and the MCP `screenshot` all draw that batch with the
//! same overlay pass the gizmo uses. It is core tier and pure: no device, no
//! editor, no `ops` — a world, the physics world, the switches and a camera in,
//! vertices out — so every shape is tested by `zig build test`.
//!
//! **It draws what the engine USES, not what an author meant.** Each shape
//! follows the rule the system that owns it follows, so the picture can show
//! why something happened:
//!
//! - a collider is built the way `physics/jolt_world.zig` / `box2d_world.zig`
//!   build the body — the world transform, the offset turned by the rotation,
//!   `scaled` or not, a plane's top face at the entity's Y, a mesh from the
//!   physics world's own cache and its `size` as a box when the file cannot be
//!   had, the XY plane only in a 2D project;
//! - a behaviour volume is the axis-aligned box `components/volume.zig`
//!   tests against — around the entity's own `Transform.position`, so a
//!   parented trigger shows where it really listens;
//! - a collider with no body (no `RigidBody`, `enabled` off, or on an entity a
//!   `CharacterBody` owns) is drawn grey and dashed: the floor is there to the
//!   eye and not to physics, which is the commonest reason for falling through.
//!
//! Allocation-free per frame once warm: the batch keeps its capacity, contacts
//! are copied into a fixed array, and a tile map's merged boxes are cached by
//! the map's signature.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const Transform = @import("../math/transform.zig").Transform;
const physics_mod = @import("../physics/physics.zig");
const tile_colliders = @import("../physics/tile_colliders.zig");
const crowd_mod = @import("../crowd/crowd.zig");
const cloth_mod = @import("../cloth/cloth.zig");
const animation_library = @import("../animation/library.zig");
const body_sample = @import("../animation/body_sample.zig");
const body_draw = @import("body_draw.zig");
const overlay_batch = @import("../gpu/overlay_batch.zig");
const toggles_mod = @import("toggles.zig");
const pen_mod = @import("pen.zig");
const nav_draw = @import("nav_draw.zig");
const planet = @import("../procgen/planet.zig");
const water_surface = @import("../water/surface.zig");
const ropes_mod = @import("../physics/ropes.zig");
const net_layers = @import("net_layers.zig");

const World = world_mod.World;
const Entity = sparse_set.Entity;
const Vec = math.Vec;
const Quat = math.Quat;
const Batch = overlay_batch.Batch;
const Pen = pen_mod.Pen;
const Color = pen_mod.Color;
const Style = pen_mod.Style;

pub const View = pen_mod.View;
pub const Toggles = toggles_mod.Toggles;
pub const PhysicsWorld = physics_mod.PhysicsWorld;

// ─── The colours ────────────────────────────────────────────────────────────

/// **One hue per collision layer**, by the layer's index in `project.json` →
/// `collision.layers` (`default` is 0, and green). Sixteen, because that is
/// how many layers a project may have.
pub const layer_colors = [16]Color{
    .{ 0.29, 0.87, 0.50, 1 }, // default: green
    .{ 0.22, 0.74, 0.97, 1 }, // sky
    .{ 0.96, 0.45, 0.71, 1 }, // pink
    .{ 0.98, 0.80, 0.08, 1 }, // yellow
    .{ 0.65, 0.55, 0.98, 1 }, // violet
    .{ 0.98, 0.57, 0.24, 1 }, // orange
    .{ 0.18, 0.83, 0.75, 1 }, // teal
    .{ 0.97, 0.44, 0.44, 1 }, // red
    .{ 0.64, 0.90, 0.21, 1 }, // lime
    .{ 0.38, 0.65, 0.98, 1 }, // blue
    .{ 0.91, 0.47, 0.98, 1 }, // fuchsia
    .{ 0.99, 0.90, 0.54, 1 }, // cream
    .{ 0.20, 0.83, 0.60, 1 }, // emerald
    .{ 0.75, 0.52, 0.99, 1 }, // purple
    .{ 0.99, 0.65, 0.65, 1 }, // rose
    .{ 0.58, 0.77, 0.99, 1 }, // ice
};

/// A static body: its layer's hue at this brightness, so a floor reads as the
/// backdrop and a moving body as the thing moving.
pub const static_brightness: f32 = 0.6;
/// Not in the simulation at all.
pub const inert_color: Color = .{ 0.62, 0.62, 0.66, 1 };
/// The boxes behaviours notice things with (not physics, so no layer).
pub const volume_color: Color = .{ 1.0, 0.69, 0.13, 1 };
pub const grounded_color: Color = .{ 0.29, 0.87, 0.50, 1 };
pub const airborne_color: Color = .{ 0.97, 0.36, 0.36, 1 };
pub const normal_color: Color = .{ 0.55, 0.93, 1.0, 1 };
pub const step_color: Color = .{ 0.98, 0.80, 0.08, 1 };
pub const frustum_color: Color = .{ 0.93, 0.93, 0.96, 1 };
pub const light_color: Color = .{ 1.0, 0.86, 0.35, 1 };
pub const audio_color: Color = .{ 0.40, 0.80, 1.0, 1 };
pub const waypoint_color: Color = .{ 0.93, 0.36, 0.95, 1 };
pub const target_color: Color = .{ 1.0, 1.0, 1.0, 1 };
pub const contact_color: Color = .{ 1.0, 0.25, 0.25, 1 };
pub const contact_normal_color: Color = .{ 1.0, 0.90, 0.20, 1 };
/// A `Joint`: its anchor, its axis and what it holds on to (colliders layer).
pub const joint_color: Color = .{ 0.98, 0.55, 0.16, 1 };
/// An `ActiveRagdoll`'s motors and balance target, a `Grab`'s grip (motors layer).
pub const motor_color: Color = .{ 0.60, 0.95, 0.45, 1 };
/// A `Rope`'s links and anchor (ropes layer).
pub const rope_color: Color = .{ 0.95, 0.85, 0.40, 1 };
/// A motor ring's radius, metres — never under `motor_ring_px` on screen.
const motor_ring_radius: f32 = 0.05;
/// The least a motor ring's radius is on screen, physical pixels: a doll ten
/// metres off still shows every driven joint (the live check's finding).
const motor_ring_px: f32 = 5;
/// A balance target's or rope anchor's cross, in pixels.
const cross_px: f32 = 8;
/// A `Buoyancy` pool (triggers layer): the water's box, its surface solid.
pub const water_color: Color = .{ 0.24, 0.56, 1.0, 1 };
/// A fighter's boxes (hitboxes layer): where it can be hit, its body, where
/// its move hits and where a throw grabs — the colours fighting games use.
pub const fight_hurt_color: Color = .{ 0.30, 0.90, 0.45, 1 };
pub const fight_push_color: Color = .{ 0.98, 0.85, 0.20, 1 };
pub const fight_hit_color: Color = .{ 1.0, 0.22, 0.22, 1 };
pub const fight_throw_color: Color = .{ 0.95, 0.35, 0.95, 1 };
/// A crowd's flow field (flow_field layer): its region and each cell's
/// direction; a blocked cell is `contact_color`, a target cell `target_color`.
pub const flow_color: Color = .{ 0.24, 0.78, 0.78, 1 };
/// Most cells one crowd's field draws per frame: a bigger field is sampled
/// every n-th cell along both axes, so a 512 m region stays readable and
/// inside the pen's budget.
pub const max_flow_cells: usize = 4096;
/// A cell's direction is drawn this fraction of the cell long.
pub const flow_arrow: f32 = 0.4;

/// The hue of collision layer `index` (wraps past 16, which a project cannot
/// have anyway).
pub fn layerColor(index: u8) Color {
    return layer_colors[index % layer_colors.len];
}

fn dimmed(color: Color, factor: f32) Color {
    return .{ color[0] * factor, color[1] * factor, color[2] * factor, color[3] };
}

// ─── Sizes, in pixels on screen or metres in the world ──────────────────────

/// A contact's cross and a waypoint's, in physical pixels at a stroke of 1.
pub const marker_px: f32 = 9;
/// How long a contact normal is drawn, in pixels.
pub const normal_px: f32 = 28;
/// How far a character's ground probe is drawn below the feet, in metres:
/// the engine's own probe reach (`jolt_world.ground_probe_reach`).
pub const probe_reach: f32 = 0.15;
/// A `plane` collider is 500 m to a side; the grid drawn on its top face is
/// this many metres around the entity, every `plane_grid_step` metres.
pub const plane_grid_half: f32 = 20;
pub const plane_grid_step: f32 = 2;
/// The frustum is drawn out to its far plane or this many metres, whichever is
/// nearer (a 1000 m far plane is a pyramid nobody can see the end of); a cut
/// far plane is dashed.
pub const frustum_max_depth: f32 = 50;
/// A directional light's arrow, in metres.
pub const sun_arrow_length: f32 = 2;
/// Mesh wireframe edges one frame draws before it gives up on the rest.
pub const max_mesh_edges: usize = 60_000;
/// Jolt clamps every dimension to this (`jolt_world.min_extent`).
const min_extent: f32 = 0.001;
/// Half-extent and half-thickness of a `plane` collider (both engines).
const plane_half_extent = physics_mod.JoltWorld.plane_half_extent;
const plane_half_thickness = physics_mod.JoltWorld.plane_half_thickness;

// ─── The builder ────────────────────────────────────────────────────────────

/// Everything one frame of debug draw reads.
pub const Input = struct {
    world: *const World,
    /// The simulation: collision layers (the colours), contacts, mesh and tile
    /// geometry, and which engine — 2D draws the XY plane. Null draws every
    /// collider in 3D on layer 0 with no contacts (a session whose physics
    /// could not start).
    physics: ?*PhysicsWorld = null,
    /// The procedural worlds (docs/PROCGEN.md), for the `chunks` layer; null
    /// draws none.
    chunks: ?*const planet.Registry = null,
    /// The models the animation plays, for the `bodies` layer; null draws none.
    models: ?*animation_library.Library = null,
    toggles: Toggles,
    view: View,
    /// How the project plays over the network (`Session.netView`), for the
    /// `told` layer; null draws none.
    net: ?net_layers.NetView = null,
    /// How often the `nav_mesh` layer may look at uneven ground for this frame.
    /// What it could not finish is in a later one; a picture somebody asked for
    /// has all of it.
    ground_looks: usize = std.math.maxInt(usize),
};

/// What a frame drew, for the tests and the cost bound.
pub const Stats = struct {
    /// Shapes drawn (a collider, a volume, a probe, a path, a contact …).
    shapes: u32 = 0,
    /// Vertices added to the batch.
    vertices: usize = 0,
    /// The vertex budget ran out, or a mesh had more edges than one frame
    /// draws: the picture is missing something and says so in the log.
    truncated: bool = false,
};

pub const Builder = struct {
    allocator: std.mem.Allocator,
    /// The last step's contact points, copied here so a frame allocates
    /// nothing to draw them.
    contacts: [physics_mod.world.max_contact_points]physics_mod.types.ContactPoint = undefined,
    /// Every tile map's merged boxes, keyed by entity and rebuilt only when its
    /// signature changes.
    tiles: std.AutoHashMapUnmanaged(Entity, TileBoxes) = .empty,
    /// Scratch for the tile merge (one flag per cell).
    tile_used: std.ArrayList(bool) = .empty,
    /// Warned once about a truncated frame.
    warned: bool = false,
    /// What the network layer works with, for one frame.
    scratch: std.heap.ArenaAllocator,
    /// The walkable ground as the last frame had it.
    ground: nav_draw.Kept,

    const TileBoxes = struct {
        signature: u64,
        boxes: std.ArrayList(tile_colliders.Box) = .empty,
    };

    pub fn init(allocator: std.mem.Allocator) Builder {
        return .{ .allocator = allocator, .scratch = .init(allocator), .ground = .init(allocator) };
    }

    pub fn deinit(self: *Builder) void {
        self.scratch.deinit();
        self.ground.deinit();
        var entries = self.tiles.valueIterator();
        while (entries.next()) |entry| entry.boxes.deinit(self.allocator);
        self.tiles.deinit(self.allocator);
        self.tile_used.deinit(self.allocator);
    }

    /// Append this frame's debug geometry for every layer that is on to
    /// `batch`. Nothing on appends nothing, so a host that never turns a
    /// layer on renders byte for byte what it did before.
    pub fn build(self: *Builder, batch: *Batch, input: Input) !Stats {
        var stats: Stats = .{};
        if (!input.toggles.any()) return stats;
        const before = batch.vertexCount();
        var frame: Frame = .{
            .builder = self,
            .pen = Pen.init(batch, input.view),
            .input = input,
            .stats = &stats,
            .flat = if (input.physics) |simulation| simulation.engine() == .two_d else false,
        };
        const toggles = input.toggles;
        if (toggles.colliders) try frame.colliders();
        if (toggles.triggers) try frame.triggers();
        if (toggles.probes) try frame.probes();
        if (toggles.frustum) try frame.frustum();
        if (toggles.lights) try frame.lights();
        if (toggles.audio) try frame.audio();
        if (toggles.waypoints) try frame.waypoints();
        if (toggles.contacts) try frame.contacts();
        if (toggles.chunks) try frame.chunks();
        if (toggles.hitboxes) try frame.hitboxes();
        if (toggles.motors) try frame.motors();
        if (toggles.ropes) try frame.ropes();
        if (toggles.flow_field) try frame.flowFields();
        if (toggles.cloth) try frame.cloths();
        if (toggles.bodies) try frame.bodies();
        if (toggles.told) try frame.told();
        if (toggles.shots) try frame.shots();
        if (toggles.nav_mesh) stats.shapes += try nav_draw.draw(&frame.pen, input.world, &self.ground, input.ground_looks);
        stats.vertices = batch.vertexCount() - before;
        if (frame.pen.truncated) stats.truncated = true;
        if (stats.truncated and !self.warned) {
            self.warned = true;
            log.warn("debug draw: more than one frame's worth of lines; some shapes are not drawn", .{});
        }
        return stats;
    }
};

const log = @import("../util/log.zig").scoped(.debug_draw);

/// A chunk's colour by level: white at the finest, blue at the coarsest.
fn chunkColor(level: u8, detail: f32) Color {
    const t = std.math.clamp(@as(f32, @floatFromInt(level)) / detail, 0, 1);
    return .{ 1.0 - 0.7 * t, 1.0 - 0.45 * t, 1.0, 1 };
}

/// One frame's walk: the pen, the input and the running totals.
const Frame = struct {
    builder: *Builder,
    pen: Pen,
    input: Input,
    stats: *Stats,
    /// A 2D project: Box2D's shapes, in the XY plane at the entity's depth.
    flat: bool,

    fn world(self: *const Frame) *const World {
        return self.input.world;
    }

    fn layerIndex(self: *const Frame, name: []const u8) u8 {
        const simulation = self.input.physics orelse return 0;
        return simulation.layerMatrix().indexOrDefault(name);
    }

    // ─── Crowd flow fields ─────────────────────────────────────────────

    /// Each crowd's region as a dashed rectangle on the ground and its flow
    /// field cell by cell, on the cell's own top: the direction a unit there
    /// is sent as a short line (teal), a blocked cell as a cross (red), a
    /// target cell as a ring (white). The field is read through the hidden
    /// `crowd.Handle` the side table put on the entity, so a session that
    /// has not made the crowd yet draws its region alone.
    fn flowFields(self: *Frame) !void {
        const w = self.world();
        for (w.entitiesWith(components.Crowd)) |entity| {
            const handle = w.getComponent(entity, crowd_mod.Handle) orelse continue;
            const sim = &handle.instance.sim;
            const region = sim.region;
            const centre = math.vec3(region.min_x + region.size_x / 2, world_matrices.positionOf(w, entity)[1], region.min_z + region.size_z / 2);
            try self.pen.rectangle(centre, math.vec3(1, 0, 0), math.vec3(0, 0, 1), region.size_x / 2, region.size_z / 2, flow_color, .dashed);
            self.stats.shapes += 1;

            const field = &sim.field;
            const cells = field.cellCount();
            var stride: u32 = 1;
            while (cells / (@as(usize, stride) * stride) > max_flow_cells) stride += 1;
            // A sampled field draws its arrows as long as the cells it skips,
            // so a 400 m region reads from the camera that takes it in.
            const arrow = field.cell_size * @as(f32, @floatFromInt(stride)) * flow_arrow;
            const stroke = self.input.view.stroke_px;
            var cz: u32 = 0;
            while (cz < field.height) : (cz += stride) {
                var cx: u32 = 0;
                while (cx < field.width) : (cx += stride) {
                    const cell = cz * field.width + cx;
                    const flat = field.cellCentre(cell);
                    const point = math.vec3(flat[0], field.top[cell] + 0.05, flat[1]);
                    if (field.isBlocked(cell)) {
                        try self.pen.cross(point, marker_px * stroke, contact_color);
                    } else if (field.isTarget(cell)) {
                        try self.pen.circle(point, math.vec3(1, 0, 0), math.vec3(0, 0, 1), arrow, target_color, .solid);
                    } else {
                        const direction = field.directionAt(cell);
                        if (direction[0] == 0 and direction[1] == 0) continue;
                        const tip = point + math.vec3(direction[0], 0, direction[1]) * math.splat3(arrow);
                        try self.pen.line(point, tip, flow_color, .solid);
                    }
                }
            }
        }
    }

    // ─── Colliders ─────────────────────────────────────────────────────

    fn colliders(self: *Frame) !void {
        const w = self.world();
        for (w.entitiesWith(components.Collider)) |entity| {
            const shape = (w.getComponent(entity, components.Collider) orelse continue).*;
            if (w.getComponent(entity, Transform) == null) continue;
            const rigid = w.getComponent(entity, components.RigidBody);
            // A trigger body is the triggers layer's.
            if (rigid) |body| {
                if (body.is_trigger) continue;
            }
            const simulated = rigid != null and shape.enabled and w.getComponent(entity, components.CharacterBody) == null;
            var color = inert_color;
            var style: Style = .dashed;
            if (simulated) {
                const hue = layerColor(self.layerIndex(shape.getLayer()));
                color = if (rigid.?.motion == .static) dimmed(hue, static_brightness) else hue;
                style = .solid;
            }
            try self.collider(entity, shape, color, style);
        }
        for (w.entitiesWith(components.CharacterBody)) |entity| {
            const body = (w.getComponent(entity, components.CharacterBody) orelse continue).*;
            if (w.getComponent(entity, Transform) == null) continue;
            const position = world_matrices.transformOf(w, entity).position;
            const color = layerColor(self.layerIndex(body.getLayer()));
            const centre = position + math.vec3(0, body.capsuleOffset(), 0);
            try self.capsule(centre, math.qidentity, body.radius, body.capsuleHeight(), color, .solid);
            self.stats.shapes += 1;
        }
        for (w.entitiesWith(components.Tilemap)) |entity| {
            const tilemap = (w.getComponent(entity, components.Tilemap) orelse continue).*;
            if (tilemap.solid == .none) continue;
            // An entity with its own `Collider` keeps that one (docs/PHYSICS.md).
            if (w.getComponent(entity, components.Collider) != null) continue;
            if (w.getComponent(entity, Transform) == null) continue;
            try self.tileColliders(entity, tilemap);
        }
        try self.joints();
        try self.vehicles();
    }

    /// **Joints** (docs/PHYSICS.md → "Joints"): a cross at the anchor, the
    /// axis both ways for a hinge, slider or cone (and the cone's rim), the
    /// rope to its far end for a distance joint, and a dashed line to the
    /// target's origin. Off or snapped: grey and dashed.
    fn joints(self: *Frame) !void {
        const w = self.world();
        for (w.entitiesWith(components.Joint)) |entity| {
            const joint = (w.getComponent(entity, components.Joint) orelse continue).*;
            if (w.getComponent(entity, Transform) == null) continue;
            const own = world_matrices.transformOf(w, entity);
            const anchor = own.position + math.rotate(own.rotation, joint.anchor);
            const live = joint.enabled and !joint.broken;
            const color = if (live) joint_color else inert_color;
            const style: Style = if (live) .solid else .dashed;
            const stroke = self.pen.view.stroke_px;
            try self.pen.cross(anchor, marker_px * stroke, color);
            const axis = math.normalize3(math.rotate(own.rotation, components.joint_mod.unitAxis(joint)));
            switch (joint.kind) {
                .hinge, .slider => {
                    try self.pen.ray(anchor, axis, normal_px * stroke, color);
                    try self.pen.ray(anchor, -axis, normal_px * stroke, color);
                },
                .cone => {
                    const reach = self.pen.view.metresPerPixel(anchor) * normal_px * stroke;
                    try self.pen.ray(anchor, axis, normal_px * stroke, color);
                    const sides = pen_mod.perpendiculars(axis);
                    const rim = reach * @tan(std.math.degreesToRadians(@min(joint.cone_angle, 89)));
                    try self.pen.circle(anchor + axis * math.splat3(reach), sides[0], sides[1], rim, color, style);
                },
                .distance => {
                    const far = if (joint.target != sparse_set.null_entity and w.getComponent(joint.target, Transform) != null) blk: {
                        const other = world_matrices.transformOf(w, joint.target);
                        break :blk other.position + math.rotate(other.rotation, joint.target_anchor);
                    } else joint.target_anchor;
                    try self.pen.line(anchor, far, color, style);
                    try self.pen.cross(far, marker_px * stroke, color);
                },
                .fixed, .point => {},
            }
            if (joint.target != sparse_set.null_entity and joint.kind != .distance and w.getComponent(joint.target, Transform) != null) {
                try self.pen.line(anchor, world_matrices.transformOf(w, joint.target).position, color, .dashed);
            }
            self.stats.shapes += 1;
        }
    }

    /// **A vehicle's wheels** (docs/PHYSICS.md → "Vehicles") where its
    /// layout puts them at the middle of their travel: a ring per wheel in
    /// the car's own forward/up plane (in 2D, the one wheel an axle has in the
    /// side view, in the XY plane), in the chassis's collider colour.
    fn vehicles(self: *Frame) !void {
        const w = self.world();
        for (w.entitiesWith(components.Vehicle)) |entity| {
            const car = (w.getComponent(entity, components.Vehicle) orelse continue).*;
            if (w.getComponent(entity, Transform) == null) continue;
            const chassis = world_matrices.transformOf(w, entity);
            const color = if (car.enabled) joint_color else inert_color;
            const hang = (@max(car.suspension_min, 0) + @max(car.suspension_max, car.suspension_min)) * 0.5;
            const plan = car.plan();
            if (self.flat) {
                for (plan.axles()) |axle| {
                    const wheel = plan.sideView(axle);
                    const centre = chassis.position + math.rotate(chassis.rotation, math.vec3(-wheel.position[2], wheel.position[1] - hang, 0));
                    try self.pen.circle(centre, math.vec3(1, 0, 0), math.vec3(0, 1, 0), @max(wheel.radius, min_extent), color, .solid);
                }
            } else {
                const forward = math.rotate(chassis.rotation, math.vec3(0, 0, -1));
                const up = math.rotate(chassis.rotation, math.vec3(0, 1, 0));
                for (plan.wheels()) |wheel| {
                    const centre = chassis.position + math.rotate(chassis.rotation, math.vec3(wheel.position[0], wheel.position[1] - hang, wheel.position[2]));
                    try self.pen.circle(centre, forward, up, @max(wheel.radius, min_extent), color, .solid);
                }
            }
            self.stats.shapes += 1;
        }
    }

    /// **Ragdoll motors** (docs/PHYSICS.md → "Active ragdolls"): for every
    /// `ActiveRagdoll`, a cross where the balance controller pulls the pelvis
    /// to and a line from the pelvis (the part with no joint) to it, and a
    /// camera-facing ring at every driven joint's anchor — solid while the motors are on,
    /// grey and dashed when limp; every `Grab` holding something draws its
    /// grip line to what it holds.
    fn motors(self: *Frame) !void {
        const w = self.world();
        for (w.entitiesWith(components.ActiveRagdoll)) |root| {
            const doll = (w.getComponent(root, components.ActiveRagdoll) orelse continue).*;
            const children = w.getChildren(root) orelse continue;
            const live = !doll.limp and (doll.strength > 0 or doll.balance > 0);
            const color = if (live) motor_color else inert_color;
            const style: Style = if (live) .solid else .dashed;
            // The balance target exists once a step has computed it (a
            // stopped scene's is the origin, not a place worth a line).
            const balancing = live and doll.balance > 0 and doll.pelvis_height > 0;
            for (children) |part| {
                if (w.getComponent(part, Transform) == null) continue;
                const own = world_matrices.transformOf(w, part);
                if (w.getComponent(part, components.Joint)) |joint| {
                    // Facing the camera, so a ring reads as a ring from any
                    // angle rather than as a sliver seen edge on.
                    const anchor = own.position + math.rotate(own.rotation, joint.anchor);
                    const view = self.pen.view;
                    const axes = pen_mod.perpendiculars(view.towardEye(anchor));
                    const radius = @max(motor_ring_radius, motor_ring_px * view.metresPerPixel(anchor));
                    try self.pen.circle(anchor, axes[0], axes[1], radius, color, style);
                    self.stats.shapes += 1;
                } else if (balancing and w.getComponent(part, components.RigidBody) != null) {
                    // The pelvis: a line to the balance target and a cross there.
                    try self.pen.line(own.position, doll.target, motor_color, .dashed);
                    try self.pen.cross(doll.target, cross_px, motor_color);
                    self.stats.shapes += 1;
                }
            }
        }
        for (w.entitiesWith(components.Grab)) |hand| {
            const grab = (w.getComponent(hand, components.Grab) orelse continue).*;
            if (!grab.held or grab.holding == sparse_set.null_entity or !w.isAlive(grab.holding)) continue;
            if (w.getComponent(hand, Transform) == null or w.getComponent(grab.holding, Transform) == null) continue;
            try self.pen.line(world_matrices.transformOf(w, hand).position, world_matrices.transformOf(w, grab.holding).position, motor_color, .solid);
            self.stats.shapes += 1;
        }
    }

    /// **Ropes** (docs/PHYSICS.md → "Ropes and cables"): every `Rope`'s
    /// anchor, a line along each link that is out (the winch's slack dashed
    /// from the anchor to the first link), and a ring at the anchor for the
    /// links wound in.
    fn ropes(self: *Frame) !void {
        const w = self.world();
        for (w.entitiesWith(components.Rope)) |entity| {
            const rope = (w.getComponent(entity, components.Rope) orelse continue).*;
            if (w.getComponent(entity, Transform) == null) continue;
            const own = world_matrices.transformOf(w, entity);
            const anchor = own.position + math.rotate(own.rotation, rope.anchor);
            const color = if (rope.enabled and rope.built) rope_color else inert_color;
            try self.pen.cross(anchor, cross_px, color);
            // Not built yet (a stopped scene): where it will hang, dashed —
            // a cross alone is lost against the hook it sits on.
            if (!rope.built and rope.target != sparse_set.null_entity and w.isAlive(rope.target) and w.getComponent(rope.target, Transform) != null) {
                const held = world_matrices.transformOf(w, rope.target);
                try self.pen.line(anchor, held.position + math.rotate(held.rotation, rope.target_anchor), color, .dashed);
            }
            // The links: every entity marked as one of this rope's.
            var first: ?math.Vec = null;
            for (w.entitiesWith(ropes_mod.Link)) |link| {
                const mark = (w.getComponent(link, ropes_mod.Link) orelse continue).*;
                if (mark.rope != entity) continue;
                if (w.getComponent(link, Transform) == null) continue;
                const collider_value = w.getComponent(link, components.Collider) orelse continue;
                if (!collider_value.enabled) continue;
                const transform = world_matrices.transformOf(w, link);
                const half = math.rotate(transform.rotation, math.vec3(0, collider_value.height * 0.5, 0));
                try self.pen.line(transform.position + half, transform.position - half, color, .solid);
                if (first == null or (transform.position + half)[1] > first.?[1]) first = transform.position + half;
                self.stats.shapes += 1;
            }
            if (first) |top| {
                if (rope.slack > 0.001) try self.pen.line(anchor, top, color, .dashed);
            }
            const wound: usize = @as(usize, rope.segments) -| @as(usize, rope.segment_count);
            if (rope.built and wound > 0) {
                const axes = pen_mod.perpendiculars(math.vec3(0, 1, 0));
                try self.pen.circle(anchor, axes[0], axes[1], rope.radius * 3, color, .solid);
            }
            self.stats.shapes += 1;
        }
    }

    /// One collider in the shape its body has.
    fn collider(self: *Frame, entity: Entity, collider_value: components.Collider, color: Color, style: Style) !void {
        const w = self.world();
        const transform = world_matrices.transformOf(w, entity);
        self.stats.shapes += 1;
        if (self.flat) return self.collider2d(collider_value, transform, color, style);
        const scale = shapeScale(collider_value, transform);
        const centre = transform.position + math.rotate(transform.rotation, collider_value.offset);
        const rotation = transform.rotation;
        switch (collider_value.shape) {
            .box => try self.pen.box(centre, rotation, boxHalf(collider_value, scale), color, style),
            .sphere => try self.sphere(centre, @max(collider_value.radius, min_extent) * maxOf(scale), color, style),
            .capsule => try self.capsuleScaled(centre, rotation, collider_value, scale, color, style),
            .plane => try self.plane(centre, rotation, color, style),
            .mesh, .convex => {
                // What physics built: an empty `mesh` is the entity's own model.
                const source = collider_value.withOwnModel(w.getComponent(entity, components.MeshRenderer));
                const geometry = if (self.input.physics) |simulation| simulation.meshGeometry(source.getMesh()) else null;
                if (geometry) |found| {
                    try self.wireframe(found, centre, rotation, scale, color);
                } else {
                    // The body is this box when the file cannot be had.
                    try self.pen.box(centre, rotation, boxHalf(collider_value, scale), color, style);
                }
            },
        }
    }

    /// Box2D's version of the same collider: the XY plane, turned about Z by
    /// the body's angle, at the entity's own depth.
    fn collider2d(self: *Frame, value: components.Collider, transform: Transform, color: Color, style: Style) !void {
        const shape = scaled2d(value, transform);
        const angle = angleOf(transform.rotation);
        const u = math.vec3(@cos(angle), @sin(angle), 0);
        const v = math.vec3(-@sin(angle), @cos(angle), 0);
        const origin = math.vec3(transform.position[0], transform.position[1], transform.position[2]);
        const centre = origin + u * math.splat3(shape.offset[0]) + v * math.splat3(shape.offset[1]);
        switch (value.shape) {
            .box, .mesh, .convex => try self.pen.rectangle(centre, u, v, @max(shape.size[0], min_extent), @max(shape.size[1], min_extent), color, style),
            .sphere => try self.pen.circle(centre, u, v, @max(shape.radius, min_extent), color, style),
            .capsule => try self.capsule2d(centre, u, v, shape.radius, shape.height, color, style),
            .plane => {
                const top = centre - v * math.splat3(plane_half_thickness);
                try self.pen.rectangle(top, u, v, plane_half_extent, plane_half_thickness, color, style);
            },
        }
    }

    fn sphere(self: *Frame, centre: Vec, radius: f32, color: Color, style: Style) !void {
        return self.pen.sphere(centre, radius, color, style);
    }

    fn capsuleScaled(self: *Frame, centre: Vec, rotation: Quat, value: components.Collider, scale: [3]f32, color: Color, style: Style) !void {
        // Jolt scales the capsule shape: the radius by the wider of x and z,
        // the height by y (a `ScaledShape` round a capsule).
        const radius = @max(value.radius, min_extent) * @max(scale[0], scale[2]);
        const height = value.height * scale[1];
        try self.capsule(centre, rotation, radius, height, color, style);
    }

    /// A capsule `height` tall tip to tip, standing on its own Y.
    fn capsule(self: *Frame, centre: Vec, rotation: Quat, radius_value: f32, height: f32, color: Color, style: Style) !void {
        const radius = @max(radius_value, min_extent);
        return self.pen.capsule(centre, rotation, radius, @max((height - 2 * radius) * 0.5, min_extent), color, style);
    }

    fn capsule2d(self: *Frame, centre: Vec, u: Vec, v: Vec, radius_value: f32, height: f32, color: Color, style: Style) !void {
        const radius = @max(radius_value, min_extent);
        const half = @max((height - 2 * radius) * 0.5, min_extent);
        const top = centre + v * math.splat3(half);
        const bottom = centre - v * math.splat3(half);
        try self.pen.line(bottom + u * math.splat3(radius), top + u * math.splat3(radius), color, style);
        try self.pen.line(bottom - u * math.splat3(radius), top - u * math.splat3(radius), color, style);
        const segments = pen_mod.circle_segments / 2;
        try self.pen.arc(top, u, v, radius, 0, std.math.pi, segments, color, style);
        try self.pen.arc(bottom, u, v, radius, std.math.pi, std.math.tau, segments, color, style);
    }

    /// A `plane` collider's top face — at the entity's Y — as a grid round the
    /// entity: a 500 m square's edges are over the horizon, and the part that
    /// matters is the part the game stands on.
    fn plane(self: *Frame, top: Vec, rotation: Quat, color: Color, style: Style) !void {
        const across = math.rotate(rotation, math.vec3(1, 0, 0));
        const depth = math.rotate(rotation, math.vec3(0, 0, 1));
        const lines: usize = @intFromFloat(plane_grid_half * 2 / plane_grid_step);
        var index: usize = 0;
        while (index <= lines) : (index += 1) {
            const offset = -plane_grid_half + @as(f32, @floatFromInt(index)) * plane_grid_step;
            try self.pen.line(
                top + across * math.splat3(offset) - depth * math.splat3(plane_grid_half),
                top + across * math.splat3(offset) + depth * math.splat3(plane_grid_half),
                color,
                style,
            );
            try self.pen.line(
                top + depth * math.splat3(offset) - across * math.splat3(plane_grid_half),
                top + depth * math.splat3(offset) + across * math.splat3(plane_grid_half),
                color,
                style,
            );
        }
    }

    /// Every triangle edge of a mesh collider, as hairlines.
    fn wireframe(self: *Frame, geometry: *const physics_mod.mesh_shapes.Geometry, centre: Vec, rotation: Quat, scale: [3]f32, color: Color) !void {
        const triangles = geometry.indices.len / 3;
        const drawn = @min(triangles, max_mesh_edges / 3);
        if (drawn < triangles) self.stats.truncated = true;
        for (0..drawn) |triangle| {
            var corners: [3]Vec = undefined;
            for (&corners, 0..) |*corner, index| {
                const vertex = geometry.indices[triangle * 3 + index];
                if (vertex >= geometry.positions.len) return;
                const local = geometry.positions[vertex];
                corner.* = centre + math.rotate(rotation, math.vec3(local[0] * scale[0], local[1] * scale[1], local[2] * scale[2]));
            }
            try self.pen.hairline(corners[0], corners[1], color);
            try self.pen.hairline(corners[1], corners[2], color);
            try self.pen.hairline(corners[2], corners[0], color);
        }
    }

    /// A tile map's merged boxes — the static body it becomes.
    fn tileColliders(self: *Frame, entity: Entity, tilemap: components.Tilemap) !void {
        const boxes = try self.tileBoxes(entity, tilemap);
        if (boxes.len == 0) return;
        const transform = world_matrices.transformOf(self.world(), entity);
        const color = dimmed(layerColor(self.layerIndex(tilemap.getSolidLayer())), static_brightness);
        self.stats.shapes += 1;
        if (self.flat) {
            const angle = angleOf(transform.rotation);
            const u = math.vec3(@cos(angle), @sin(angle), 0);
            const v = math.vec3(-@sin(angle), @cos(angle), 0);
            for (boxes) |box| {
                const centre = transform.position + u * math.splat3(box.centre[0]) + v * math.splat3(box.centre[1]);
                try self.pen.rectangle(centre, u, v, @max(box.half[0], min_extent), @max(box.half[1], min_extent), color, .solid);
            }
            return;
        }
        for (boxes) |box| {
            const centre = transform.position + math.rotate(transform.rotation, math.vec3(box.centre[0], box.centre[1], box.centre[2]));
            try self.pen.box(centre, transform.rotation, math.vec3(box.half[0], box.half[1], box.half[2]), color, .solid);
        }
    }

    /// The boxes, from the cache when the map has not changed. Merging a map
    /// allocates, so it happens when the signature moves and not per frame.
    fn tileBoxes(self: *Frame, entity: Entity, tilemap: components.Tilemap) ![]const tile_colliders.Box {
        const builder = self.builder;
        const signature = tile_colliders.signature(tilemap);
        const entry = try builder.tiles.getOrPut(builder.allocator, entity);
        if (entry.found_existing and entry.value_ptr.signature == signature) return entry.value_ptr.boxes.items;
        if (!entry.found_existing) entry.value_ptr.* = .{ .signature = signature };
        entry.value_ptr.signature = signature;
        entry.value_ptr.boxes.clearRetainingCapacity();
        const simulation = self.input.physics orelse return entry.value_ptr.boxes.items;
        const grid = simulation.tileGrid(tilemap.getMap()) orelse return entry.value_ptr.boxes.items;
        try builder.tile_used.resize(builder.allocator, grid.tiles.len);
        var runs: [tile_colliders.max_boxes]tile_colliders.Run = undefined;
        const count = tile_colliders.merge(tilemap, grid, builder.tile_used.items, &runs);
        const cell_w = @max(tilemap.cell_size[0], 1e-4);
        const cell_h = @max(tilemap.cell_size[1], 1e-4);
        for (runs[0..count]) |run| {
            try entry.value_ptr.boxes.append(builder.allocator, tile_colliders.boxOf(run, cell_w, cell_h, tilemap.solid_depth));
        }
        return entry.value_ptr.boxes.items;
    }

    // ─── Triggers ──────────────────────────────────────────────────────

    fn triggers(self: *Frame) !void {
        const w = self.world();
        // Trigger BODIES: physics sensors, in their layer's hue, dashed.
        for (w.entitiesWith(components.RigidBody)) |entity| {
            const rigid = w.getComponent(entity, components.RigidBody) orelse continue;
            if (!rigid.is_trigger) continue;
            const shape = (w.getComponent(entity, components.Collider) orelse continue).*;
            if (w.getComponent(entity, Transform) == null) continue;
            const simulated = shape.enabled and w.getComponent(entity, components.CharacterBody) == null;
            const color = if (simulated) layerColor(self.layerIndex(shape.getLayer())) else inert_color;
            try self.collider(entity, shape, color, .dashed);
        }
        // Behaviour VOLUMES: the boxes `components/volume.zig` tests.
        try self.volumes(components.Trigger, w);
        try self.volumes(components.Checkpoint, w);
        try self.volumes(components.Switch, w);
        try self.volumes(components.SceneLoader, w);
        try self.volumes(components.SaveTrigger, w);
        for (w.entitiesWith(components.Hitbox)) |entity| {
            const hitbox = w.getComponent(entity, components.Hitbox) orelse continue;
            const box = components.hitbox_mod.boxOf(w, entity) orelse continue;
            try self.volume(box, if (hitbox.enabled) volume_color else inert_color);
        }
        for (w.entitiesWith(components.Collectible)) |entity| {
            const collectible = w.getComponent(entity, components.Collectible) orelse continue;
            if (collectible.taken) continue;
            const here = (w.getComponent(entity, Transform) orelse continue).position;
            const color = if (collectible.enabled) volume_color else inert_color;
            try self.sphere(here, @max(collectible.radius, min_extent), color, .dashed);
            self.stats.shapes += 1;
        }
        // Water (docs/PHYSICS.md → "Buoyancy"): the pool's box dashed, at the
        // entity's WORLD position as physics reads it, and the surface solid.
        for (w.entitiesWith(components.Buoyancy)) |entity| {
            const pool = (w.getComponent(entity, components.Buoyancy) orelse continue).*;
            if (w.getComponent(entity, Transform) == null) continue;
            var centre = world_matrices.transformOf(w, entity).position + pool.offset;
            var half = math.vec3(@abs(pool.size[0]), @abs(pool.size[1]), @abs(pool.size[2]));
            if (pool.follow_water) {
                // The box that holds all of its waves, from its floor to their crests.
                const waves = water_surface.Surface.of(w, entity, 0) orelse continue;
                const low, const high = waves.box();
                centre = math.vec3(0.5 * (low[0] + high[0]), 0.5 * (low[1] + high[1]), 0.5 * (low[2] + high[2]));
                half = math.vec3(0.5 * (high[0] - low[0]), 0.5 * (high[1] - low[1]), 0.5 * (high[2] - low[2]));
            }
            const color = if (pool.enabled) water_color else inert_color;
            const surface = centre + math.vec3(0, half[1], 0);
            if (self.flat) {
                try self.pen.rectangle(centre, math.vec3(1, 0, 0), math.vec3(0, 1, 0), half[0], half[1], color, .dashed);
                try self.pen.line(surface - math.vec3(half[0], 0, 0), surface + math.vec3(half[0], 0, 0), color, .solid);
            } else {
                try self.pen.box(centre, math.qidentity, half, color, .dashed);
                try self.pen.rectangle(surface, math.vec3(1, 0, 0), math.vec3(0, 0, 1), half[0], half[2], color, .solid);
            }
            self.stats.shapes += 1;
        }
    }

    /// Every entity carrying `T`, a behaviour with a `size`/`offset` box and an
    /// `enabled` switch.
    fn volumes(self: *Frame, comptime T: type, w: *const World) !void {
        for (w.entitiesWith(T)) |entity| {
            const settings = w.getComponent(entity, T) orelse continue;
            const box = components.volume.boxOf(w, entity, settings.offset, settings.size) orelse continue;
            try self.volume(box, if (settings.enabled) volume_color else inert_color);
        }
    }

    fn volume(self: *Frame, box: components.volume.Box, color: Color) !void {
        const half = math.vec3(@abs(box.half[0]), @abs(box.half[1]), @abs(box.half[2]));
        if (self.flat) {
            try self.pen.rectangle(box.centre, math.vec3(1, 0, 0), math.vec3(0, 1, 0), half[0], half[1], color, .dashed);
        } else {
            try self.pen.box(box.centre, math.qidentity, half, color, .dashed);
        }
        self.stats.shapes += 1;
    }

    // ─── Character probes ──────────────────────────────────────────────

    /// What a character's ground probe asks and what it found: the ray from
    /// the capsule's bottom sphere down past the feet (green on the ground,
    /// red in the air), the normal of what it stands on, and a ring at the
    /// height it can step up.
    fn probes(self: *Frame) !void {
        const w = self.world();
        for (w.entitiesWith(components.CharacterBody)) |entity| {
            const body = (w.getComponent(entity, components.CharacterBody) orelse continue).*;
            if (w.getComponent(entity, Transform) == null) continue;
            const position = world_matrices.transformOf(w, entity).position;
            const radius = @max(body.radius, min_extent);
            const feet = position - math.vec3(0, body.height * 0.5, 0);
            const start = feet + math.vec3(0, radius, 0);
            const reach = radius + probe_reach;
            const color = if (body.grounded) grounded_color else airborne_color;
            try self.pen.line(start, start - math.vec3(0, reach, 0), color, .solid);
            try self.pen.cross(feet, marker_px * self.pen.view.stroke_px, color);
            if (body.grounded) {
                const normal = math.normalize3(math.vec3(body.ground_normal[0], body.ground_normal[1], body.ground_normal[2]));
                if (std.math.isFinite(normal[0])) try self.pen.ray(feet, normal, normal_px * self.pen.view.stroke_px, normal_color);
            }
            // The tallest step it climbs without jumping.
            const step = feet + math.vec3(0, @max(body.step_height, 0), 0);
            if (self.flat) {
                try self.pen.line(step - math.vec3(radius * 1.5, 0, 0), step + math.vec3(radius * 1.5, 0, 0), step_color, .dashed);
            } else {
                try self.pen.circle(step, math.vec3(1, 0, 0), math.vec3(0, 0, 1), radius * 1.25, step_color, .dashed);
            }
            self.stats.shapes += 1;
        }
    }

    // ─── The camera, lights, sound ─────────────────────────────────────

    /// What the scene's active camera sees: its near and far planes and the
    /// edges between them, at the target's aspect.
    fn frustum(self: *Frame) !void {
        const w = self.world();
        const entity = components.camera_mod.activeEntity(w) orelse return;
        const camera = (w.getComponent(entity, components.CameraComponent) orelse return).*;
        const transform = world_matrices.transformOf(w, entity);
        const view = self.pen.view;
        const aspect = if (view.height > 0) view.width / view.height else 1;
        const forward = transform.forward();
        const up_vector = transform.up();
        const right = math.normalize3(math.cross3(forward, up_vector));
        const up = math.cross3(right, forward);
        const near = @max(camera.near, 0.001);
        const far_wanted = @max(camera.far, near + 0.01);
        const far = @min(far_wanted, frustum_max_depth);
        const cut = far < far_wanted;
        var corners: [2][4]Vec = undefined;
        for ([_]f32{ near, far }, 0..) |distance, plane_index| {
            const half_h = switch (camera.mode) {
                .perspective => distance * @tan(math.toRadians(std.math.clamp(camera.fov, 1.0, 179.0)) * 0.5),
                .orthographic => camera.ortho_size,
            };
            const half_w = half_h * aspect;
            const middle = transform.position + forward * math.splat3(distance);
            corners[plane_index] = .{
                middle - right * math.splat3(half_w) - up * math.splat3(half_h),
                middle + right * math.splat3(half_w) - up * math.splat3(half_h),
                middle + right * math.splat3(half_w) + up * math.splat3(half_h),
                middle - right * math.splat3(half_w) + up * math.splat3(half_h),
            };
        }
        for (0..4) |index| {
            const next = (index + 1) % 4;
            try self.pen.line(corners[0][index], corners[0][next], frustum_color, .solid);
            try self.pen.line(corners[1][index], corners[1][next], frustum_color, if (cut) .dashed else .solid);
            try self.pen.line(corners[0][index], corners[1][index], frustum_color, .solid);
        }
        // Which way is up in the picture: a small tick over the near plane.
        const tick_base = (corners[0][2] + corners[0][3]) * math.splat3(0.5);
        try self.pen.line(tick_base, tick_base + up * math.splat3(math.length3(corners[0][2] - corners[0][3])[0] * 0.25), frustum_color, .solid);
        self.stats.shapes += 1;
    }

    /// A point light's range, a spot's cone out to its range, a sun's
    /// direction.
    fn lights(self: *Frame) !void {
        const w = self.world();
        for (w.entitiesWith(components.LightComponent)) |entity| {
            const light = (w.getComponent(entity, components.LightComponent) orelse continue).*;
            const transform = if (w.getComponent(entity, Transform) != null) world_matrices.transformOf(w, entity) else Transform{};
            const position = transform.position;
            const range = @max(light.range, 0.01);
            switch (light.kind) {
                .point => try self.sphere(position, range, light_color, .solid),
                .spot => {
                    const forward = transform.forward();
                    const axes = pen_mod.perpendiculars(forward);
                    for ([_]f32{ light.outer_cone, light.inner_cone }, 0..) |cone, index| {
                        const angle = math.toRadians(std.math.clamp(cone, 0.1, 89.9));
                        const radius = range * @sin(angle);
                        const along = range * @cos(angle);
                        const rim = position + forward * math.splat3(along);
                        const style: Style = if (index == 0) .solid else .dashed;
                        try self.pen.circle(rim, axes[0], axes[1], radius, light_color, style);
                        if (index == 0) {
                            inline for (.{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } }) |sides| {
                                const edge = rim + axes[0] * math.splat3(radius * sides[0]) + axes[1] * math.splat3(radius * sides[1]);
                                try self.pen.line(position, edge, light_color, .solid);
                            }
                        }
                    }
                },
                .directional => {
                    const forward = transform.forward();
                    const axes = pen_mod.perpendiculars(forward);
                    // Three parallel arrows round the light's position.
                    inline for (.{ .{ 0, 0 }, .{ 0.3, 0 }, .{ -0.15, 0.26 } }) |shift| {
                        const from = position + axes[0] * math.splat3(shift[0]) + axes[1] * math.splat3(shift[1]);
                        const to = from + forward * math.splat3(sun_arrow_length);
                        try self.pen.line(from, to, light_color, .solid);
                        try self.pen.line(to, to - forward * math.splat3(0.3) + axes[0] * math.splat3(0.12), light_color, .solid);
                        try self.pen.line(to, to - forward * math.splat3(0.3) - axes[0] * math.splat3(0.12), light_color, .solid);
                    }
                },
            }
            self.stats.shapes += 1;
        }
    }

    /// A spatial sound's two distances: full volume inside the solid sphere,
    /// silent (or at its floor) past the dashed one.
    fn audio(self: *Frame) !void {
        const w = self.world();
        for (w.entitiesWith(components.AudioSource)) |entity| {
            const source = (w.getComponent(entity, components.AudioSource) orelse continue).*;
            if (!source.spatial) continue;
            if (w.getComponent(entity, Transform) == null) continue;
            const position = world_matrices.transformOf(w, entity).position;
            try self.sphere(position, @max(source.min_distance, 0.01), audio_color, .solid);
            if (source.max_distance > source.min_distance) try self.sphere(position, source.max_distance, audio_color, .dashed);
            self.stats.shapes += 1;
        }
        // Rooms (docs/AUDIO.md → "Reverb zones"): the zone's box dashed and,
        // `fade` metres inside it, the box where the room is heard in full.
        for (w.entitiesWith(components.ReverbZone)) |entity| {
            const zone = (w.getComponent(entity, components.ReverbZone) orelse continue).*;
            if (w.getComponent(entity, Transform) == null) continue;
            const centre = world_matrices.transformOf(w, entity).position + zone.offset;
            const half = math.vec3(@abs(zone.size[0]), @abs(zone.size[1]), @abs(zone.size[2]));
            const color = if (zone.enabled) audio_color else inert_color;
            try self.pen.box(centre, math.qidentity, half, color, .dashed);
            const fade = @max(zone.fade, 0);
            const inner = half - math.splat3(fade);
            if (fade > 0 and inner[0] > 0 and inner[1] > 0 and inner[2] > 0) try self.pen.box(centre, math.qidentity, inner, color, .solid);
            self.stats.shapes += 1;
        }
    }

    // ─── Movers ────────────────────────────────────────────────────────

    /// A `waypoints` mover's path — its points in order, closing back to the
    /// first when it loops — with the point it is walking to marked; an
    /// `oscillate` mover's span.
    fn waypoints(self: *Frame) !void {
        const w = self.world();
        for (w.entitiesWith(components.Mover)) |entity| {
            const mover = w.getComponent(entity, components.Mover) orelse continue;
            const style: Style = if (mover.enabled) .solid else .dashed;
            switch (mover.mode) {
                .waypoints => {
                    const path = mover.path();
                    if (path.len == 0) continue;
                    for (path, 0..) |point, index| {
                        const here = point.position;
                        const marker = if (index == mover.index) target_color else waypoint_color;
                        try self.pen.cross(here, marker_px * self.pen.view.stroke_px, marker);
                        if (index + 1 < path.len) try self.pen.line(here, path[index + 1].position, waypoint_color, style);
                    }
                    if (mover.loop == .loop and path.len > 2) try self.pen.line(path[path.len - 1].position, path[0].position, waypoint_color, .dashed);
                    // Where it is now, to where it is going.
                    if (w.getComponent(entity, Transform) != null and mover.index < path.len) {
                        const now = world_matrices.transformOf(w, entity).position;
                        try self.pen.line(now, path[mover.index].position, target_color, .dashed);
                    }
                },
                .oscillate => {
                    if (w.getComponent(entity, Transform) == null) continue;
                    const origin = if (mover.origin_set) mover.origin else world_matrices.transformOf(w, entity).position;
                    const axis = math.normalize3(mover.axis);
                    if (!std.math.isFinite(axis[0])) continue;
                    const reach = axis * math.splat3(mover.amplitude);
                    try self.pen.line(origin - reach, origin + reach, waypoint_color, style);
                    try self.pen.cross(origin - reach, marker_px * self.pen.view.stroke_px, waypoint_color);
                    try self.pen.cross(origin + reach, marker_px * self.pen.view.stroke_px, waypoint_color);
                },
                .rotate, .look_at => continue,
            }
            self.stats.shapes += 1;
        }
    }

    // ─── The network ───────────────────────────────────────────────────

    /// Who the host tells of what (`net_layers.zig`).
    fn told(self: *Frame) !void {
        const view = self.input.net orelse return;
        _ = self.builder.scratch.reset(.retain_capacity);
        self.stats.shapes += try net_layers.told(&self.pen, self.builder.scratch.allocator(), self.world(), self.input.physics, view, self.flat);
    }

    /// How the players' last blows came out.
    fn shots(self: *Frame) !void {
        self.stats.shapes += try net_layers.shots(&self.pen, self.input.net orelse return, self.flat);
    }

    // ─── Fighting boxes ────────────────────────────────────────────────

    /// Each fighter's boxes as the fight wrote them this frame (world metres
    /// on the stage's plane): outlines, the hit and throw boxes drawn last so
    /// they read on top.
    fn hitboxes(self: *Frame) !void {
        const w = self.world();
        for (w.entitiesWith(components.Fighter)) |entity| {
            const fighter = w.getComponent(entity, components.Fighter) orelse continue;
            if (fighter.shown_count == 0) continue;
            for ([_]bool{ false, true }) |attacks| {
                for (fighter.shownBoxes()) |shown| {
                    const is_attack = shown.kind == .hit or shown.kind == .throw;
                    if (is_attack != attacks) continue;
                    const color: Color = switch (shown.kind) {
                        .hurt => fight_hurt_color,
                        .push => fight_push_color,
                        .hit => fight_hit_color,
                        .throw => fight_throw_color,
                    };
                    const z = fighter.plane_z;
                    const corners = [4]math.Vec{
                        .{ shown.min[0], shown.min[1], z, 1 },
                        .{ shown.max[0], shown.min[1], z, 1 },
                        .{ shown.max[0], shown.max[1], z, 1 },
                        .{ shown.min[0], shown.max[1], z, 1 },
                    };
                    const style: Style = if (shown.kind == .push) .dashed else .solid;
                    for (corners, 0..) |corner, index| try self.pen.line(corner, corners[(index + 1) % 4], color, style);
                }
            }
            self.stats.shapes += 1;
        }
    }

    // ─── Contacts ──────────────────────────────────────────────────────

    /// **Terrain chunks** (docs/PROCGEN.md → "Drawing"): every visible chunk
    /// of every `Planet` / `TerrainVolume` as its box in the entity's space,
    /// white at the finest level shading to blue at the coarsest; a wanted
    /// chunk still to be built dashed. What "the LOD is wrong here" looks like.
    fn chunks(self: *Frame) !void {
        const registry = self.input.chunks orelse return;
        const w = self.world();
        var instances = registry.iterator();
        while (instances.next()) |entry| {
            const instance = entry.*;
            if (!w.isAlive(instance.entity)) continue;
            const own = world_matrices.transformOf(w, instance.entity);
            const detail: f32 = @floatFromInt(@max(instance.world.currentSpec().detail, 1));
            for (instance.world.visibleChunks()) |key| {
                try self.chunkBox(&instance.world, key, own, chunkColor(key.level, detail), .solid);
            }
            for (instance.world.wantedChunks()) |key| {
                if (instance.world.chunkAt(key) != null) continue;
                try self.chunkBox(&instance.world, key, own, chunkColor(key.level, detail), .dashed);
            }
        }
    }

    fn chunkBox(self: *Frame, chunk_world: *const planet.ChunkWorld, key: planet.ChunkKey, own: Transform, color: Color, style: Style) !void {
        const box = chunk_world.chunkBox(key);
        const local_centre = math.vec3((box.min[0] + box.max[0]) * 0.5, (box.min[1] + box.max[1]) * 0.5, (box.min[2] + box.max[2]) * 0.5);
        const half = math.vec3((box.max[0] - box.min[0]) * 0.5 * own.scale[0], (box.max[1] - box.min[1]) * 0.5 * own.scale[1], (box.max[2] - box.min[2]) * 0.5 * own.scale[2]);
        const centre = own.position + math.rotate(own.rotation, local_centre * own.scale);
        try self.pen.box(centre, own.rotation, half, color, style);
        self.stats.shapes += 1;
    }

    fn contacts(self: *Frame) !void {
        const simulation = self.input.physics orelse return;
        const count = simulation.contactPoints(&self.builder.contacts);
        for (self.builder.contacts[0..count]) |contact| {
            const point = math.vec3(contact.point[0], contact.point[1], contact.point[2]);
            try self.pen.cross(point, marker_px * self.pen.view.stroke_px, contact_color);
            const normal = math.normalize3(math.vec3(contact.normal[0], contact.normal[1], contact.normal[2]));
            if (std.math.isFinite(normal[0])) try self.pen.ray(point, normal, normal_px * self.pen.view.stroke_px, contact_normal_color);
            self.stats.shapes += 1;
        }
    }

    /// Cloth debug layer: garment structural edges (soft violet), pinned anchors
    /// (gold), and `ClothCollider` tapered capsules / spheres / boxes (cyan).
    /// The parts of every `Ragdoll` where its model is drawn now.
    fn bodies(self: *Frame) !void {
        const library = self.input.models orelse return;
        const scene = self.world();
        const found = scene.entitiesWith(components.Ragdoll);
        if (found.len == 0) return;
        // Its own scratch: a stopped scene has no tick that drops the library's.
        var arena = std.heap.ArenaAllocator.init(self.builder.allocator);
        defer arena.deinit();
        for (found) |entity| {
            _ = arena.reset(.retain_capacity);
            const ragdoll = scene.getComponent(entity, components.Ragdoll) orelse continue;
            const mesh = body_sample.meshOf(scene, entity) orelse continue;
            const body = library.body(mesh, ragdoll.getBody()) orelse continue;
            const loaded = library.get(mesh) orelse continue;
            const places = body_sample.placesOf(arena.allocator(), scene, entity, loaded, body, .shown) orelse continue;
            const frame = body_draw.Frame.of(world_matrices.worldOf(scene, entity));
            try body_draw.draw(&self.pen, &body.plan, places[0..body.plan.count], frame, .{ .left = body.left, .joints = ragdoll.state == .limp });
            self.stats.shapes += body.plan.count;
        }
    }

    fn cloths(self: *Frame) !void {
        const cloth_wire_color: Color = .{ 0.78, 0.56, 0.98, 0.9 };
        const cloth_pin_color: Color = .{ 1.0, 0.84, 0.22, 1.0 };
        const cloth_col_color: Color = .{ 0.22, 0.88, 0.96, 1.0 };

        for (self.input.world.entitiesWith(cloth_mod.Handle)) |entity| {
            const handle = self.input.world.getComponent(entity, cloth_mod.Handle) orelse continue;
            const sim = &handle.instance.sim;
            const struct_edges = sim.topology.stretch_edges[0..sim.topology.structural_edge_count];
            // Draw full structural wireframe for typical garments; stride only on huge meshes.
            const stride: usize = @max(1, struct_edges.len / 6000);
            var idx: usize = 0;
            while (idx < struct_edges.len) : (idx += stride) {
                const edge = struct_edges[idx];
                const p0 = sim.positions[edge.p0];
                const p1 = sim.positions[edge.p1];
                try self.pen.hairline(math.vec3(p0[0], p0[1], p0[2]), math.vec3(p1[0], p1[1], p1[2]), cloth_wire_color);
            }
            for (sim.topology.inv_masses, 0..) |inv_mass, pid| {
                if (inv_mass != 0.0) continue;
                const pt = sim.positions[pid];
                try self.pen.cross(math.vec3(pt[0], pt[1], pt[2]), 5.0 * self.pen.view.stroke_px, cloth_pin_color);
            }
            self.stats.shapes += 1;
        }

        for (self.input.world.entitiesWith(components.ClothCollider)) |entity| {
            const col = self.input.world.getComponent(entity, components.ClothCollider) orelse continue;
            if (!col.enabled) continue;
            const mat = world_matrices.worldOf(self.input.world, entity);
            const pa_raw = cloth_mod.math3.transformPoint(mat, .{ col.offset_a[0], col.offset_a[1], col.offset_a[2] });
            const pb_raw = cloth_mod.math3.transformPoint(mat, .{ col.offset_b[0], col.offset_b[1], col.offset_b[2] });
            const pa = math.vec3(pa_raw[0], pa_raw[1], pa_raw[2]);
            const pb = math.vec3(pb_raw[0], pb_raw[1], pb_raw[2]);
            switch (col.kind) {
                .sphere => {
                    try self.pen.circle(pa, math.vec3(1, 0, 0), math.vec3(0, 1, 0), col.radius_a, cloth_col_color, .solid);
                    try self.pen.circle(pa, math.vec3(0, 0, 1), math.vec3(0, 1, 0), col.radius_a, cloth_col_color, .solid);
                    try self.pen.circle(pa, math.vec3(1, 0, 0), math.vec3(0, 0, 1), col.radius_a, cloth_col_color, .solid);
                },
                .capsule, .tapered_capsule => {
                    const rb = if (col.kind == .tapered_capsule) col.radius_b else col.radius_a;
                    const diff = pb - pa;
                    const axis = if (math.length3(diff)[0] > 1e-5) math.normalize3(diff) else math.vec3(0, 1, 0);
                    const perps = pen_mod.perpendiculars(axis);
                    try self.pen.circle(pa, perps[0], perps[1], col.radius_a, cloth_col_color, .solid);
                    try self.pen.circle(pb, perps[0], perps[1], rb, cloth_col_color, .solid);
                    inline for (.{ perps[0], -perps[0], perps[1], -perps[1] }) |side| {
                        try self.pen.line(pa + side * math.splat3(col.radius_a), pb + side * math.splat3(rb), cloth_col_color, .solid);
                    }
                },
                .box => {
                    const tf = self.input.world.getComponent(entity, components.Transform) orelse &Transform{};
                    try self.pen.box(pa, tf.rotation, math.vec3(col.size[0] * 0.5, col.size[1] * 0.5, col.size[2] * 0.5), cloth_col_color, .solid);
                },
                .plane, .mesh => {
                    try self.pen.cross(pa, 8.0 * self.pen.view.stroke_px, cloth_col_color);
                },
            }
            self.stats.shapes += 1;
        }
    }
};

// ─── The shape rules, as the physics backends apply them ────────────────────

/// The scale baked into a collider's shape: the entity's when `scaled` is on,
/// `[1, 1, 1]` otherwise (both backends' `shapeScale`).
pub fn shapeScale(collider: components.Collider, transform: Transform) [3]f32 {
    if (!collider.scaled) return .{ 1, 1, 1 };
    return .{
        @max(@abs(transform.scale[0]), min_extent),
        @max(@abs(transform.scale[1]), min_extent),
        @max(@abs(transform.scale[2]), min_extent),
    };
}

fn boxHalf(collider: components.Collider, scale: [3]f32) Vec {
    return math.vec3(
        @max(collider.size[0], min_extent) * scale[0],
        @max(collider.size[1], min_extent) * scale[1],
        @max(collider.size[2], min_extent) * scale[2],
    );
}

fn maxOf(scale: [3]f32) f32 {
    return @max(scale[0], @max(scale[1], scale[2]));
}

/// Box2D has no scaled-shape wrapper, so a scaled collider is its scaled size
/// (`box2d_world.scaledCollider`).
fn scaled2d(collider: components.Collider, transform: Transform) components.Collider {
    if (!collider.scaled) return collider;
    const scale = shapeScale(collider, transform);
    var copy = collider;
    copy.size = .{ collider.size[0] * scale[0], collider.size[1] * scale[1], collider.size[2] * scale[2], 0 };
    copy.radius = collider.radius * @max(scale[0], scale[1]);
    copy.height = collider.height * scale[1];
    copy.offset = .{ collider.offset[0] * scale[0], collider.offset[1] * scale[1], collider.offset[2] * scale[2], 0 };
    return copy;
}

/// The rotation about Z a quaternion carries — all a 2D body keeps
/// (`box2d_world.angleOf`).
pub fn angleOf(rotation: Quat) f32 {
    return std.math.atan2(
        2 * (rotation[3] * rotation[2] + rotation[0] * rotation[1]),
        1 - 2 * (rotation[1] * rotation[1] + rotation[2] * rotation[2]),
    );
}

test {
    _ = @import("builder_tests.zig");
}
