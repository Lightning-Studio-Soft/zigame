//! Collision for file and rule placements. The loader owns the model and file
//! until the simulation first needs them. Neither a view nor a render cache
//! participates. Only the copies meeting a body's swept box enter Jolt.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const physics = @import("../physics/physics.zig");
const shape_mod = @import("../physics/scatter_shape.zig");
const places = @import("../assets/places.zig");
const gltf = @import("../assets/gltf.zig");
const asset_path = @import("../assets/asset_path.zig");
const decode = @import("../assets/decode.zig");
const loader_mod = @import("../assets/loader.zig");
const scatter = @import("../terrain/scatter.zig");
const ground_rules = @import("../terrain/ground_rules.zig");
const height_map = @import("../terrain/height_map.zig");
const blocking_io = @import("../util/blocking_io.zig");
const log = @import("../util/log.zig").scoped(.physics);
const Session = @import("ops.zig").Session;
const Entity = @import("api.zig").Entity;
const Allocator = std.mem.Allocator;
const Point = [3]f32;
const identity = [4]f32{ 0, 0, 0, 1 };
const margin = 2;
const max_bodies = 4096;

const Work = struct {
    job: loader_mod.Job = .{ .run = run },
    allocator: Allocator,
    root: []const u8,
    owner: Entity,
    rule: ?u32,
    mesh: []u8,
    path: []u8,
    grid: ?places.Grid = null,
    shape: ?shape_mod.Shape = null,
    wanted: bool = true,
    stale: bool = false,
    done: bool = false,

    fn run(job: *loader_mod.Job, io: std.Io) void {
        const self: *Work = @fieldParentPtr("job", job);
        const source = decode.Source{ .io = io, .allocator = self.allocator };
        self.load(source) catch |err| log.warn("scatter {s}: cannot build collision ({s})", .{ self.mesh, @errorName(err) });
    }

    fn load(self: *Work, source: decode.Source) !void {
        if (self.rule == null) {
            var buf: [asset_path.max_path_len]u8 = undefined;
            const key = asset_path.normalize(&buf, self.path) orelse return error.InvalidPath;
            const file = try asset_path.joinUnder(self.allocator, self.root, key) orelse return error.InvalidPath;
            defer self.allocator.free(file);
            self.grid = decode.decodePlaces(source, key, file) orelse return;
        }
        self.shape = try shape_mod.load(source, self.root, self.mesh);
    }

    fn destroy(self: *Work) void {
        const allocator = self.allocator;
        if (self.grid) |*grid| grid.deinit(allocator);
        if (self.shape) |*shape| shape.deinit(allocator);
        allocator.free(self.mesh);
        allocator.free(self.path);
        allocator.destroy(self);
    }

    fn wait(self: *Work, state: *State) void {
        if (self.done) return;
        state.loader.?.claim(&self.job, blocking_io.io());
        self.done = true;
    }
};

const Body = struct {
    position: Point,
    needed: bool,
};

pub const State = struct {
    loader: ?*loader_mod.Loader = null,
    work: std.ArrayList(*Work) = .empty,
    active: std.AutoArrayHashMapUnmanaged(u64, Body) = .empty,
    boxes: std.ArrayList(physics.Box) = .empty,
    generated: std.ArrayList(scatter.Placed) = .empty,
    points: std.ArrayList(Point) = .empty,
    failed: bool = false,

    pub fn deinit(self: *State, allocator: Allocator) void {
        if (self.loader) |loader| {
            loader.stop();
            while (loader.takeQueued() != null) {}
            while (loader.takeDone() != null) {}
            loader.destroy();
        }
        for (self.work.items) |item| item.destroy();
        self.work.deinit(allocator);
        self.active.deinit(allocator);
        self.boxes.deinit(allocator);
        self.generated.deinit(allocator);
        self.points.deinit(allocator);
    }

    fn request(self: *State, session: *Session, owner: Entity, rule: ?u32, mesh: []const u8, path: []const u8) !void {
        for (self.work.items) |item| {
            if (item.stale or item.owner != owner or item.rule != rule) continue;
            if (!std.mem.eql(u8, item.mesh, mesh) or !std.mem.eql(u8, item.path, path)) continue;
            item.wanted = true;
            return;
        }
        const allocator = session.host_allocator;
        const item = try allocator.create(Work);
        errdefer allocator.destroy(item);
        const model_name = try allocator.dupe(u8, mesh);
        errdefer allocator.free(model_name);
        const file = try allocator.dupe(u8, path);
        errdefer allocator.free(file);
        item.* = .{ .allocator = allocator, .root = session.project.root, .owner = owner, .rule = rule, .mesh = model_name, .path = file };
        try self.work.append(session.allocator, item);
        if (self.loader == null) self.loader = loader_mod.Loader.createWith(allocator, 2) catch null;
        if (self.loader) |loader| {
            loader.submit(&item.job);
        } else {
            Work.run(&item.job, blocking_io.io());
            item.done = true;
        }
    }

    fn match(self: *State, session: *Session) !void {
        if (self.loader) |loader| {
            while (loader.takeDone()) |job| {
                const item: *Work = @fieldParentPtr("job", job);
                item.done = true;
            }
        }
        for (self.work.items) |item| item.wanted = false;
        const world = &session.world;
        for (world.entitiesWith(components.ModelScatter)) |owner| {
            const set = world.getComponent(owner, components.ModelScatter).?;
            if (set.solid) try self.request(session, owner, null, set.getMesh(), set.getPlaces());
        }
        for (world.entitiesWith(components.TerrainScatter)) |owner| {
            const set = world.getComponent(owner, components.TerrainScatter).?;
            for (set.used(), 0..) |*rule, index| {
                if (rule.solid != .whole or asset_path.kindOf(asset_path.parseRef(rule.getMesh()).path) != .gltf) continue;
                try self.request(session, owner, @intCast(index), rule.getMesh(), "");
            }
        }
        var left = self.work.items.len;
        while (left > 0) {
            left -= 1;
            const item = self.work.items[left];
            if (item.wanted) continue;
            // Leave a load in progress to the worker. A removed or superseded
            // set never holds up a picture, nor can it enter the next step.
            if (!item.done and !self.loader.?.cancel(&item.job)) continue;
            item.destroy();
            _ = self.work.orderedRemove(left);
        }
    }

    fn update(self: *State, session: *Session, dt: f32) !void {
        const simulation = session.physics orelse return;
        self.boxes.clearRetainingCapacity();
        try simulation.movingBoxes(session.allocator, dt, &self.boxes);
        for (self.active.values()) |*body| body.needed = false;
        if (self.boxes.items.len != 0) for (self.work.items) |item| {
            if (!item.wanted) continue;
            item.wait(self);
            const shape = if (item.shape) |*shape| shape else continue;
            const parent = hierarchy.worldMatrix(&session.world, item.owner);
            const inverse = zm.inverse(parent);
            if (!std.math.isFinite(inverse[0][0])) continue;
            for (self.boxes.items) |box| {
                var region = gltf.Bounds{ .min = box.min, .max = box.max };
                for (&region.min, &region.max) |*low, *high| {
                    low.* -= margin;
                    high.* += margin;
                }
                const local = region.transformed(inverse);
                if (item.grid) |*grid| {
                    const pad = shape.radius * grid.max_scale;
                    for (grid.columns(local.min[0] - pad, local.max[0] + pad)) |cell| {
                        const z = @as(f32, @floatFromInt(cell.z)) * places.side;
                        if (z > local.max[2] + pad or z + places.side < local.min[2] - pad or cell.low > local.max[1] + pad or cell.high < local.min[1] - pad) continue;
                        for (grid.inCell(cell)) |*place| try self.consider(session, item, shape, parent, region, place);
                    }
                } else try self.onGround(session, item, shape, parent, region, local);
            }
        };
        var left = self.active.count();
        while (left != 0) {
            left -= 1;
            if (self.active.values()[left].needed) continue;
            simulation.removeStaticMesh(self.active.keys()[left]);
            self.active.swapRemoveAt(left);
        }
    }

    fn onGround(self: *State, session: *Session, item: *const Work, shape: *const shape_mod.Shape, parent: math.Mat, region: gltf.Bounds, local: gltf.Bounds) !void {
        const world = &session.world;
        const owner = item.owner;
        const terrain = world.getComponent(owner, components.Terrain) orelse return;
        const handle = world.getComponent(owner, height_map.Handle) orelse return;
        const masks = world.getComponent(owner, ground_rules.Masks);
        const materials = world.getComponent(owner, components.TerrainMaterials);
        const set = world.getComponent(owner, components.TerrainScatter) orelse return;
        const index = item.rule.?;
        if (index >= set.used().len) return;
        const rule = &set.used()[index];
        const pad = shape.radius * @reduce(.Max, @abs(rule.scale)) * (1 + @abs(rule.scale_jitter));
        const no_masks: [ground_rules.max_materials]?*const ground_rules.Mask = @splat(null);
        const ground = scatter.Ground{
            .map = handle.map,
            .scale = .of(terrain.size, terrain.height),
            .materials = if (materials) |rows| rows.rows() else &.{},
            .material_masks = if (masks) |held| &held.materials else &no_masks,
        };
        self.generated.clearRetainingCapacity();
        try scatter.placeBetween(session.allocator, ground, rule, if (masks) |held| held.rules[index] else null, index, .{ local.min[0] - pad, local.min[2] - pad }, .{ local.max[0] + pad, local.max[2] + pad }, &self.generated);
        for (self.generated.items) |*place| try self.consider(session, item, shape, parent, region, place);
    }

    fn consider(self: *State, session: *Session, item: *const Work, shape: *const shape_mod.Shape, parent: math.Mat, region: gltf.Bounds, place: *const scatter.Placed) !void {
        var transform = math.mul(scatter.matrixOf(place, 0), parent);
        const bounds = shape.bounds.transformed(transform);
        for (bounds.min, bounds.max, region.min, region.max) |low, high, from, to| if (high < from or low > to) return;
        const origin = Point{ transform[3][0], transform[3][1], transform[3][2] };
        transform[3] = .{ 0, 0, 0, 1 };
        var hasher = std.hash.Wyhash.init(shape.signature);
        hasher.update(std.mem.asBytes(&item.owner));
        hasher.update(item.mesh);
        hasher.update(std.mem.asBytes(place));
        hasher.update(std.mem.asBytes(&transform));
        const key = hasher.final();
        const simulation = session.physics.?;
        if (self.active.getPtr(key)) |body| {
            body.needed = true;
            if (!std.meta.eql(body.position, origin)) {
                simulation.moveStaticMesh(key, origin, identity);
                body.position = origin;
            }
            return;
        }
        if (self.active.count() >= max_bodies) return error.TooManyBodies;
        try self.points.resize(session.allocator, shape.vertices.len);
        for (self.points.items, shape.vertices) |*point, raw| point.* = gltf.placePoint(transform, raw);
        try self.active.ensureUnusedCapacity(session.allocator, 1);
        try simulation.setStaticMesh(key, item.owner, self.points.items, shape.indices, origin, identity);
        self.active.putAssumeCapacity(key, .{ .position = origin, .needed = true });
    }
};

/// Start loading before play. First use by the simulation is a barrier.
pub fn prepare(session: *Session) bool {
    const state = &session.procgen.model_solids;
    state.match(session) catch |err| warn(state, err);
    return state.work.items.len != 0 or state.active.count() != 0;
}

/// Real-time hosts keep drawing while collision loads. Do not accumulate
/// simulation time here. An explicit step or replay still waits in beforeStep.
pub fn loadingForPlay(session: *Session) bool {
    const world = &session.world;
    if (world.entitiesWith(components.ModelScatter).len == 0 and world.entitiesWith(components.TerrainScatter).len == 0) return false;
    if (world.entitiesWith(components.CharacterBody).len == 0 and world.entitiesWith(components.RigidBody).len == 0) return false;
    if (!prepare(session)) return false;
    for (session.procgen.model_solids.work.items) |item| if (item.wanted and !item.done) return true;
    return false;
}

pub fn beforeStep(session: *Session, dt: f32) void {
    const state = &session.procgen.model_solids;
    if (state.work.items.len == 0 and state.active.count() == 0) return;
    state.update(session, dt) catch |err| warn(state, err);
}

fn warn(state: *State, err: anyerror) void {
    if (!state.failed) log.warn("some scattered models have no collision ({s})", .{@errorName(err)});
    state.failed = true;
}
