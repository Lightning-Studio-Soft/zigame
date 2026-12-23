//! **The scene rays are traced through** (docs/RENDERING.md → "The scene rays are
//! traced through"): what `shaders/trace_scene.wgsl` walks. It knows meshes,
//! instances of them and lights, and nothing of the world they come from:
//! `gpu/trace_collect.zig` tells it what a world has in it.
//!
//! - **A mesh** is asked for by a key and built once, off the frame where a build
//!   has threads (`TraceScene.addMesh`). Until it is ready nothing meets it.
//! - **An instance** is a mesh, where it stands and what it looks like. Those
//!   that stand still are in one tree, made seldom; those that moved lately are in
//!   a second, small one, made again whenever one of them moves.
//! - **`commit`**, once a frame, brings the GPU up to date and leaves in `changes`
//!   the boxes light may have changed in.
//!
//! Everything the shader reads is in bind group 1 (`layout`, `bindGroup`): two
//! storage buffers, one small uniform buffer and the materials' pictures
//! (`gpu/trace_tiles.zig`). Rays in hardware would keep this file's face and replace
//! the trees behind it.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");
const loader_mod = @import("../assets/loader.zig");
const blocking_io = @import("../util/blocking_io.zig");
const culling = @import("culling.zig");
const compute = @import("compute.zig");
const light_mod = @import("../scene/light/light.zig");
const pipeline_share = @import("pipeline_share.zig");
const trace_bvh = @import("trace_bvh.zig");
const trace_mesh = @import("trace_mesh.zig");
const trace_pass = @import("trace_pass.zig");
const trace_pool = @import("trace_pool.zig");
const trace_tiles = @import("trace_tiles.zig");
const log = @import("../util/log.zig").scoped(.render);

const Allocator = std.mem.Allocator;
const Box = culling.Box;
const Mat = math.Mat;
const Word = trace_mesh.Word;
const text = trace_pass.text;
const dropBuffer = trace_pass.dropBuffer;

/// Words of one instance (`TRACE_INSTANCE_WORDS`) and of one light.
pub const instance_words = 8;
pub const light_words = 4;
/// The bind group every pass that traces gives to this scene.
pub const group_index = 1;

/// The most GPU memory meshes and trees take: what a storage buffer may be
/// bound at in every WebGPU.
pub const most_geometry_bytes: u64 = 128 << 20;

/// Which mesh: what it was made from, which part of that, and how often that
/// has changed since.
pub const MeshKey = struct {
    source: u64,
    part: u32 = 0,
    version: u32 = 0,
};

/// The triangles a mesh is built from. The scene owns them from `addMesh` on.
pub const Triangles = struct {
    vertices: []mesh_mod.Vertex,
    indices: []u32,
    paint: ?[][4]u8 = null,

    pub fn deinit(self: *Triangles, allocator: Allocator) void {
        allocator.free(self.vertices);
        allocator.free(self.indices);
        if (self.paint) |paint| allocator.free(paint);
        self.* = undefined;
    }
};

/// Triangles worked out where the mesh is built, off the frame: `make` from
/// `numbers`, and from nothing else, because the world goes on meanwhile.
pub const Recipe = struct {
    numbers: [12]u32 = @splat(0),
    make: *const fn (allocator: Allocator, numbers: *const [12]u32) Allocator.Error!Triangles,
};

/// One mesh of the scene. Its address doesn't change while anything uses it.
pub const Mesh = struct {
    key: MeshKey,
    allocator: Allocator,
    job: loader_mod.Job = .{ .run = run },
    /// Until it is built.
    triangles: ?Triangles,
    recipe: ?Recipe = null,
    built: ?trace_mesh.TraceMesh = null,
    /// Its first word in the pool, once it is there.
    at: ?u32 = null,
    /// No ray can meet it: nothing in it, or no room for it.
    empty: bool = false,
    /// Instances of it.
    users: u32 = 0,
    /// The commit somebody last asked for it or used it.
    seen: u64 = 0,

    fn run(job: *loader_mod.Job, _: std.Io) void {
        const self: *Mesh = @alignCast(@fieldParentPtr("job", job));
        self.build();
    }

    fn build(self: *Mesh) void {
        if (self.recipe) |*recipe| self.triangles = recipe.make(self.allocator, &recipe.numbers) catch null;
        var triangles = self.triangles orelse return;
        self.triangles = null;
        defer triangles.deinit(self.allocator);
        self.built = trace_mesh.build(self.allocator, .{
            .vertices = triangles.vertices,
            .indices = triangles.indices,
            .paint = triangles.paint,
        }) catch null;
    }

    fn destroy(self: *Mesh) void {
        if (self.triangles) |*triangles| triangles.deinit(self.allocator);
        if (self.built) |*built| built.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Whether rays can meet it now.
    pub fn ready(self: *const Mesh) bool {
        return self.at != null;
    }
};

/// What an instance looks like to a ray.
pub const Surface = struct {
    /// Linear colour, times the base picture's.
    base: [3]f32 = .{ 0.8, 0.8, 0.8 },
    metallic: f32 = 0,
    roughness: f32 = 0.5,
    /// Light the surface gives off, times the glow picture's.
    glow: [3]f32 = .{ 0, 0, 0 },
    uv_scale: [2]f32 = .{ 1, 1 },
    uv_offset: [2]f32 = .{ 0, 0 },
    /// Places in the scene's `tiles`.
    base_tile: u32 = trace_tiles.no_tile,
    glow_tile: u32 = trace_tiles.no_tile,
    /// Metal in blue and roughness in green, as glTF has them.
    numbers_tile: u32 = trace_tiles.no_tile,
    normal_tile: u32 = trace_tiles.no_tile,
    normal_scale: f32 = 1,
    /// Above 0, what the base picture's alpha has to reach to be there at all.
    alpha: f32 = 1,
    cutoff: f32 = 0,
    two_sided: bool = false,
    /// It stops light on its way (`MeshRenderer.cast_shadows`).
    casts: bool = true,
    /// Its colour is what it shows, whatever the light (`Material.unlit`).
    unlit: bool = false,
    /// Its vertex colours count.
    painted: bool = false,

    fn pictures(self: *const Surface) [4]u32 {
        return .{ self.base_tile, self.glow_tile, self.numbers_tile, self.normal_tile };
    }
};

/// Bits of an instance's flags (`TRACE_CASTS` and the rest in the shader).
const flag_casts: u32 = 1;
const flag_two_sided: u32 = 2;
const flag_cutout: u32 = 4;
const flag_painted: u32 = 8;
const flag_unlit: u32 = 16;
const flag_moves: u32 = 32;

pub const InstanceId = u32;

const Instance = struct {
    mesh: *Mesh,
    matrix: Mat,
    surface: Surface,
    /// In the world; whole once `place` is `still` or `loose`.
    box: Box,
    place: Place,
    /// Which child of the still tree leads here: its node times four, and which.
    child: u32 = 0,
    /// The commit it last moved in.
    moved: u64,
    /// It hasn't moved since it was placed, so it is taken to stand still.
    fresh: bool = true,
    /// It moved lately, and rays that meet it are told so.
    moves: bool = false,

    const Place = enum {
        /// Nobody's: in the free list.
        free,
        /// Its mesh isn't built yet.
        waiting,
        /// Nothing to meet: an empty mesh, or a matrix that flattens it.
        absent,
        /// On its way into the still tree, which is being made off the frame.
        joining,
        /// In the tree of what stands still.
        still,
        /// In the tree of what moved lately.
        loose,
    };

    /// Whether its mesh is there, and with it `box` and a record on the GPU.
    fn isBuilt(self: *const Instance) bool {
        return switch (self.place) {
            .free, .waiting, .absent => false,
            .joining, .still, .loose => true,
        };
    }
};

/// A stretch of the world where light may have changed.
pub const Change = struct {
    box: Box,
    /// What stands still there is another shape now: something came, went,
    /// started to move or came to rest.
    shape: bool,
};

/// One of the two trees over instances.
const TopTree = struct {
    nodes: []trace_bvh.Node = &.{},
    at: ?u32 = null,
    room: u32 = 0,
    /// Instances in it.
    count: u32 = 0,

    /// The number of its root among all nodes of the pool.
    fn root(self: *const TopTree) u32 {
        const at = self.at orelse return no_root;
        return if (self.count == 0) no_root else at / trace_mesh.node_words;
    }
};

/// A tree that isn't there (`TRACE_NOTHING`).
const no_root: u32 = 0xffff_ffff;

/// `TraceFrame` in the shader.
const Frame = extern struct {
    still_root: u32,
    moving_root: u32,
    lights_at: u32,
    light_count: u32,
    tile_size: u32,
    tiles_across: u32,
    sun_count: u32,
    spare: u32 = 0,
};

/// The still tree being made again, here or on the loader's thread.
const StillJob = struct {
    job: loader_mod.Job = .{ .run = run },
    allocator: Allocator,
    ids: []InstanceId,
    boxes: []Box,
    /// `Instance.moved` when the boxes were taken: one that moved since stays loose.
    moved: []u64,
    tree: ?trace_bvh.Tree = null,

    fn create(allocator: Allocator, count: usize) Allocator.Error!*StillJob {
        const self = try allocator.create(StillJob);
        errdefer allocator.destroy(self);
        const ids = try allocator.alloc(InstanceId, count);
        errdefer allocator.free(ids);
        const boxes = try allocator.alloc(Box, count);
        errdefer allocator.free(boxes);
        self.* = .{ .allocator = allocator, .ids = ids, .boxes = boxes, .moved = try allocator.alloc(u64, count) };
        return self;
    }

    fn run(job: *loader_mod.Job, _: std.Io) void {
        const self: *StillJob = @alignCast(@fieldParentPtr("job", job));
        self.build();
    }

    fn build(self: *StillJob) void {
        self.tree = topTree(self.allocator, self.boxes) catch null;
    }

    fn destroy(self: *StillJob) void {
        const allocator = self.allocator;
        if (self.tree) |*tree| tree.deinit(allocator);
        allocator.free(self.ids);
        allocator.free(self.boxes);
        allocator.free(self.moved);
        allocator.destroy(self);
    }
};

/// A tree over instances, one in each leaf, which leaves a mesh's its half of
/// the stack a ray keeps.
fn topTree(allocator: Allocator, boxes: []const Box) Allocator.Error!trace_bvh.Tree {
    var tree = try trace_bvh.build(allocator, boxes, .{ .leaf = 1 });
    if (tree.stack < trace_bvh.stack_size / 2) return tree;
    tree.deinit(allocator);
    return trace_bvh.build(allocator, boxes, .{ .leaf = 1, .balanced = true });
}

/// Up to this many instances the still tree is made inside `commit`, in about
/// a millisecond; more go to the loader's thread.
const still_at_once = 2000;
/// Commits without moving before something may go back to the still tree.
const rest_commits = 60;
/// Commits without moving before rays no longer hear that something moves.
const stop_commits = 10;
/// Fewer than this many standing still in the moving tree are left there.
const fewest_to_settle = 32;
/// Commits the moving tree is only stretched for, while the same things move, and
/// how much its nodes may grow by that.
const most_stretches = 16;
const most_stretched = 1.3;
/// Commits a mesh nobody uses is kept for.
const keep_commits = 240;

pub const Options = struct {
    /// Texels along a side of the picture each material map is kept as.
    tile: u32 = 64,
    /// Build off the frame. False builds every mesh before `commit` answers.
    background: bool = true,
};

pub const TraceScene = struct {
    allocator: Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    options: Options,
    loader: ?*loader_mod.Loader = null,
    pool: trace_pool.Pool,
    tiles: trace_tiles.Tiles,
    meshes: std.AutoHashMapUnmanaged(MeshKey, *Mesh) = .empty,
    instances: std.ArrayList(Instance) = .empty,
    /// The GPU's instances, as they are there or will be after `commit`.
    records: std.ArrayList([instance_words]Word) = .empty,
    free: std.ArrayList(InstanceId) = .empty,
    waiting: std.ArrayList(InstanceId) = .empty,
    loose: std.ArrayList(InstanceId) = .empty,
    dirty: std.ArrayList(InstanceId) = .empty,
    /// Suns first.
    lights: std.ArrayList(light_mod.GpuLight) = .empty,
    sun_count: u32 = 0,
    still: TopTree = .{},
    moving: TopTree = .{},
    still_job: ?*StillJob = null,
    /// The moving tree with its own numbers, whose boxes it was built over, how
    /// large its nodes were together in the commit after that, and how often it has
    /// been stretched.
    moving_tree: ?trace_bvh.Tree = null,
    moving_ids: std.ArrayList(InstanceId) = .empty,
    moving_size: ?f32 = null,
    stretches: u32 = 0,
    /// Counts the still trees there have been: things joined it, or left it for good.
    still_version: u64 = 0,
    moving_stale: bool = false,
    changes: std.ArrayList(Change) = .empty,
    /// More changed than is worth listing: a new scene.
    changed_all: bool = true,
    /// Instances that came or went since the last commit.
    turnover: usize = 0,
    commits: u64 = 0,
    /// How far from where it stands `move` may put what hasn't moved, in metres:
    /// not at all, but in the picture in which the origin did (`shiftOrigin`).
    slack: f32 = 0,
    world_buffer: ?wgpu.WGPUBuffer = null,
    /// Instances and lights `world_buffer` has room for.
    world_room: u32 = 0,
    light_room: u32 = 0,
    frame_buffer: wgpu.WGPUBuffer,
    frame: Frame = undefined,
    frame_known: bool = false,
    layout: wgpu.WGPUBindGroupLayout,
    group: ?wgpu.WGPUBindGroup = null,
    group_key: [3]u32 = .{ 0, 0, 0 },
    world_generation: u32 = 0,
    warned_full: bool = false,

    pub fn init(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, options: Options) TraceScene {
        const entries = [_]wgpu.WGPUBindGroupLayoutEntry{
            compute.storageBufferEntry(0, true),
            compute.storageBufferEntry(1, true),
            compute.uniformBufferEntry(2),
            trace_tiles.layoutEntry(3),
        };
        return .{
            .allocator = allocator,
            .device = device,
            .queue = queue,
            .options = options,
            .pool = .init(device, queue, "trace_geometry", most_geometry_bytes / trace_pool.word_bytes),
            .tiles = .init(allocator, device, queue, options.tile),
            .frame_buffer = wgpu.wgpuDeviceCreateBuffer(device, &.{
                .nextInChain = null,
                .label = text("trace_frame"),
                .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst,
                .size = @sizeOf(Frame),
                .mappedAtCreation = 0,
            }),
            .layout = trace_pass.bindGroupLayout(device, "trace_scene", &entries),
        };
    }

    pub fn deinit(self: *TraceScene) void {
        const allocator = self.allocator;
        self.stopBuilding();
        if (self.loader) |loader| loader.destroy();
        var meshes = self.meshes.valueIterator();
        while (meshes.next()) |mesh| mesh.*.destroy();
        self.meshes.deinit(allocator);
        self.instances.deinit(allocator);
        self.records.deinit(allocator);
        self.free.deinit(allocator);
        self.waiting.deinit(allocator);
        self.loose.deinit(allocator);
        self.dirty.deinit(allocator);
        self.changes.deinit(allocator);
        self.lights.deinit(allocator);
        allocator.free(self.still.nodes);
        allocator.free(self.moving.nodes);
        if (self.moving_tree) |*tree| tree.deinit(allocator);
        self.moving_ids.deinit(allocator);
        if (self.group) |group| wgpu.wgpuBindGroupRelease(group);
        dropBuffer(self.world_buffer);
        dropBuffer(self.frame_buffer);
        self.pool.deinit(allocator);
        self.tiles.deinit();
        pipeline_share.releaseBindGroupLayout(self.layout);
        self.* = undefined;
    }

    /// Take every job back from the loader: what it was running is waited for.
    fn stopBuilding(self: *TraceScene) void {
        const loader = self.loader orelse {
            if (self.still_job) |job| job.destroy();
            self.still_job = null;
            return;
        };
        loader.stop();
        while (loader.takeQueued()) |_| {}
        while (loader.takeDone()) |_| {}
        if (self.still_job) |job| job.destroy();
        self.still_job = null;
    }

    /// Bytes of GPU memory the scene holds.
    pub fn byteCount(self: *const TraceScene) u64 {
        const world: u64 = @as(u64, self.world_room) * instance_words + @as(u64, self.light_room) * light_words;
        return self.pool.byteCount() + self.tiles.byteCount() + world * trace_pool.word_bytes;
    }

    /// Triangles rays can meet, each instance's its own.
    pub fn triangleCount(self: *const TraceScene) u64 {
        var total: u64 = 0;
        for (self.instances.items) |*instance| {
            if (instance.place != .still and instance.place != .loose) continue;
            total += instance.mesh.built.?.triangles;
        }
        return total;
    }

    // ─── Meshes ───────────────────────────────────────────────────────────────

    /// The mesh `key` names, or null when nobody has added it.
    pub fn findMesh(self: *TraceScene, key: MeshKey) ?*Mesh {
        const mesh = self.meshes.get(key) orelse return null;
        mesh.seen = self.commits;
        return mesh;
    }

    /// Start building `triangles` as the mesh `key` names. They are the scene's
    /// now, whatever happens.
    pub fn addMesh(self: *TraceScene, key: MeshKey, triangles: Triangles) Allocator.Error!*Mesh {
        var owned = triangles;
        errdefer owned.deinit(self.allocator);
        return self.startMesh(key, owned, null);
    }

    /// `addMesh` for triangles that are work to make: `recipe` makes them on the
    /// thread that builds the mesh.
    pub fn addRecipe(self: *TraceScene, key: MeshKey, recipe: Recipe) Allocator.Error!*Mesh {
        return self.startMesh(key, null, recipe);
    }

    fn startMesh(self: *TraceScene, key: MeshKey, triangles: ?Triangles, recipe: ?Recipe) Allocator.Error!*Mesh {
        std.debug.assert(!self.meshes.contains(key));
        const mesh = try self.allocator.create(Mesh);
        errdefer self.allocator.destroy(mesh);
        mesh.* = .{ .key = key, .allocator = self.allocator, .triangles = triangles, .recipe = recipe, .seen = self.commits };
        try self.meshes.put(self.allocator, key, mesh);
        if (self.options.background) if (self.builder()) |loader| {
            loader.submit(&mesh.job);
            return mesh;
        };
        mesh.build();
        self.land(mesh);
        return mesh;
    }

    /// The loader that builds off the frame, started the first time it is
    /// needed; null where a build has no threads.
    fn builder(self: *TraceScene) ?*loader_mod.Loader {
        if (self.loader) |loader| return loader;
        const cores = std.Thread.getCpuCount() catch 1;
        self.loader = loader_mod.Loader.createWith(self.allocator, @min(loader_mod.workersFor(cores), 2)) catch return null;
        return self.loader;
    }

    /// Put a built mesh on the GPU.
    fn land(self: *TraceScene, mesh: *Mesh) void {
        const built = &(mesh.built orelse {
            mesh.empty = true;
            return;
        });
        if (built.triangles == 0) {
            mesh.empty = true;
            return;
        }
        const len: u32 = @intCast(alignNode(built.words.len));
        const at = self.pool.take(self.allocator, len) catch null orelse {
            mesh.empty = true;
            if (!self.warned_full) log.warn("light bouncing off surfaces: {d} MB of triangles is all it keeps, so some meshes send none back", .{most_geometry_bytes >> 20});
            self.warned_full = true;
            return;
        };
        self.pool.write(at, built.words);
        mesh.at = at;
    }

    fn dropMesh(self: *TraceScene, mesh: *Mesh) void {
        std.debug.assert(mesh.users == 0);
        // One still being built is waited for: its job is inside it.
        if (self.loader) |loader| loader.claim(&mesh.job, blocking_io.io());
        if (mesh.at) |at| self.pool.release(self.allocator, .{ .at = at, .len = @intCast(alignNode(mesh.built.?.words.len)) }) catch {};
        _ = self.meshes.remove(mesh.key);
        mesh.destroy();
    }

    // ─── Instances ────────────────────────────────────────────────────────────

    /// Stand `mesh` in the world. Rays meet it from the next `commit` on, or
    /// from when the mesh is built.
    pub fn place(self: *TraceScene, mesh: *Mesh, matrix: Mat, surface: Surface) Allocator.Error!InstanceId {
        try self.waiting.ensureUnusedCapacity(self.allocator, 1);
        const id: InstanceId = self.free.pop() orelse made: {
            const next: InstanceId = @intCast(self.instances.items.len);
            // Room to give every one of them back, so `remove` can't fail.
            try self.free.ensureTotalCapacity(self.allocator, self.instances.items.len + 1);
            try self.records.ensureUnusedCapacity(self.allocator, 1);
            try self.instances.append(self.allocator, undefined);
            self.records.appendAssumeCapacity(@splat(@splat(0)));
            break :made next;
        };
        self.instances.items[id] = .{ .mesh = mesh, .matrix = matrix, .surface = surface, .box = undefined, .place = .waiting, .moved = self.commits };
        for (surface.pictures()) |tile| self.tiles.hold(tile);
        mesh.users += 1;
        self.waiting.appendAssumeCapacity(id);
        self.turnover += 1;
        return id;
    }

    /// Move an instance. Nothing happens when `matrix` is where it stands.
    pub fn move(self: *TraceScene, id: InstanceId, matrix: Mat) Allocator.Error!void {
        const instance = &self.instances.items[id];
        if (std.mem.eql(u8, std.mem.asBytes(&instance.matrix), std.mem.asBytes(&matrix))) return;
        const same = self.slack > 0 and standsAs(instance.matrix, matrix, self.slack);
        instance.matrix = matrix;
        if (same) return if (instance.isBuilt()) self.refresh(id);
        instance.moved = self.commits;
        instance.fresh = false;
        const stood = !instance.moves;
        instance.moves = self.options.background;
        switch (instance.place) {
            .free => unreachable,
            .waiting => {},
            .joining => try self.loosen(id),
            .absent => {
                instance.place = .waiting;
                try self.waiting.append(self.allocator, id);
            },
            .still => {
                try self.noteChange(instance.box, stood);
                self.detach(instance);
                try self.loosen(id);
            },
            .loose => {
                try self.noteChange(instance.box, stood);
                if (!self.settle(instance)) {
                    self.dropLoose(id);
                    instance.place = .absent;
                    return;
                }
                try self.noteChange(instance.box, !instance.moves);
                self.moving_stale = true;
                try self.refresh(id);
            },
        }
    }

    /// The world's origin moved (docs/PROCGEN.md -> "The floating origin"), and all
    /// there is stands `by` metres from where it stood: the trees and what is in them
    /// go along, and nothing changed. What `move` says of them before the next
    /// `commit` may be off by a rounding.
    pub fn shiftOrigin(self: *TraceScene, by: [3]f64) Allocator.Error!void {
        // A tree on its way has its boxes where things stood.
        try self.finishStill();
        try self.dirty.ensureUnusedCapacity(self.allocator, self.instances.items.len);
        for (self.instances.items, 0..) |*instance, id| {
            if (instance.place == .free) continue;
            var at: [4]f32 = instance.matrix[3];
            shiftPlace(at[0..3], by);
            instance.matrix[3] = at;
            if (!instance.isBuilt()) continue;
            shiftPlace(&instance.box.min, by);
            shiftPlace(&instance.box.max, by);
            self.records.items[id] = recordOf(instance);
            self.dirty.appendAssumeCapacity(@intCast(id));
        }
        for (self.still.nodes) |*node| shiftPlace(&node.origin, by);
        if (self.still.at) |at| self.pool.write(at, @ptrCast(self.still.nodes));
        self.moving_stale = true;
        const farthest = @max(@abs(by[0]), @abs(by[1]), @abs(by[2]));
        // Some roundings of a number as large as where things stood.
        self.slack = @floatCast(farthest * 0x1p-20);
    }

    /// Change what an instance looks like.
    pub fn repaint(self: *TraceScene, id: InstanceId, surface: Surface) Allocator.Error!void {
        const instance = &self.instances.items[id];
        if (std.meta.eql(instance.surface, surface)) return;
        for (surface.pictures()) |tile| self.tiles.hold(tile);
        for (instance.surface.pictures()) |tile| self.tiles.drop(tile);
        instance.surface = surface;
        switch (instance.place) {
            .free => unreachable,
            .waiting, .absent => {},
            .joining => try self.refresh(id),
            .still, .loose => {
                try self.noteChange(instance.box, false);
                try self.refresh(id);
            },
        }
    }

    /// Take an instance out of the world. Its number is somebody else's next.
    pub fn remove(self: *TraceScene, id: InstanceId) void {
        const instance = &self.instances.items[id];
        switch (instance.place) {
            .free => unreachable,
            .waiting => {
                const index = std.mem.indexOfScalar(InstanceId, self.waiting.items, id).?;
                _ = self.waiting.swapRemove(index);
            },
            .absent, .joining => {},
            .still => {
                self.noteChange(instance.box, !instance.moves) catch {
                    self.changed_all = true;
                };
                self.detach(instance);
            },
            .loose => {
                self.noteChange(instance.box, !instance.moves) catch {
                    self.changed_all = true;
                };
                self.dropLoose(id);
            },
        }
        for (instance.surface.pictures()) |tile| self.tiles.drop(tile);
        instance.mesh.users -= 1;
        instance.mesh.seen = self.commits;
        instance.place = .free;
        self.free.appendAssumeCapacity(id);
        self.turnover += 1;
    }

    /// Where an instance is, or null while nothing can meet it.
    pub fn boxOf(self: *const TraceScene, id: InstanceId) ?Box {
        const instance = &self.instances.items[id];
        return if (instance.place == .still or instance.place == .loose) instance.box else null;
    }

    fn noteChange(self: *TraceScene, box: Box, shape: bool) Allocator.Error!void {
        if (self.changed_all) return;
        try self.changes.append(self.allocator, .{ .box = box, .shape = shape });
    }

    /// Work out where an instance is now; false when it is nowhere.
    fn settle(self: *TraceScene, instance: *Instance) bool {
        _ = self;
        instance.box = culling.transformBox(instance.mesh.built.?.bounds, instance.matrix);
        if (!trace_bvh.isWhole(instance.box)) return false;
        const size = zm.determinant(instance.matrix)[0];
        return std.math.isFinite(size) and @abs(size) > 1.0e-24;
    }

    /// Take an instance out of the still tree: its leaf leads nowhere now.
    fn detach(self: *TraceScene, instance: *Instance) void {
        const node = instance.child / trace_bvh.width;
        self.still.nodes[node].children[instance.child % trace_bvh.width] = trace_bvh.no_child;
        if (self.still.at) |at| self.pool.write(at + node * trace_mesh.node_words, @ptrCast(self.still.nodes[node..][0..1]));
        self.still.count -= 1;
    }

    fn dropLoose(self: *TraceScene, id: InstanceId) void {
        const index = std.mem.indexOfScalar(InstanceId, self.loose.items, id).?;
        _ = self.loose.swapRemove(index);
        self.moving_stale = true;
    }

    /// Put an instance in the moving tree, or nowhere when it has no size.
    fn loosen(self: *TraceScene, id: InstanceId) Allocator.Error!void {
        const instance = &self.instances.items[id];
        if (!self.settle(instance)) {
            instance.place = .absent;
            return;
        }
        try self.loose.append(self.allocator, id);
        instance.place = .loose;
        self.moving_stale = true;
        try self.noteChange(instance.box, !instance.moves);
        try self.refresh(id);
    }

    /// Write an instance's record again, and send it with the next `commit`.
    fn refresh(self: *TraceScene, id: InstanceId) Allocator.Error!void {
        const instance = &self.instances.items[id];
        self.records.items[id] = recordOf(instance);
        try self.dirty.append(self.allocator, id);
    }

    // ─── Lights ───────────────────────────────────────────────────────────────

    /// The lights of this frame, from the next `commit` on.
    pub fn setLights(self: *TraceScene, lights: []const light_mod.GpuLight) Allocator.Error!void {
        self.lights.clearRetainingCapacity();
        try self.lights.ensureUnusedCapacity(self.allocator, lights.len);
        for (lights) |light| if (light.dir_w < 0.5) self.lights.appendAssumeCapacity(light);
        self.sun_count = @intCast(self.lights.items.len);
        for (lights) |light| if (!(light.dir_w < 0.5)) self.lights.appendAssumeCapacity(light);
    }

    // ─── The frame ────────────────────────────────────────────────────────────

    /// Meshes asked for and not yet built.
    pub fn building(self: *TraceScene) usize {
        const loader = self.loader orelse return 0;
        return loader.outstanding();
    }

    /// Whether rays meet everything there is: no mesh and no tree is still on its way.
    pub fn whole(self: *TraceScene) bool {
        return self.building() == 0 and self.still_job == null;
    }

    /// How many instances there are.
    pub fn instanceCount(self: *const TraceScene) usize {
        return self.instances.items.len - self.free.items.len;
    }

    /// What moved lately has only been taken along to somewhere else, and stands
    /// there as it did before: a game may shift its whole world by itself.
    pub fn standStill(self: *TraceScene) Allocator.Error!void {
        for (self.loose.items) |id| {
            const instance = &self.instances.items[id];
            if (!instance.moves) continue;
            instance.moves = false;
            try self.refresh(id);
        }
    }

    /// Wait for everything that is being built, or for what is done in about
    /// `limit_ms`.
    pub fn finishBuilding(self: *TraceScene, limit_ms: ?i64) Allocator.Error!void {
        const loader = self.loader orelse return;
        const io = blocking_io.io();
        const began = std.Io.Timestamp.now(io, .awake);
        try self.finishStill();
        var meshes = self.meshes.valueIterator();
        while (meshes.next()) |entry| {
            const mesh = entry.*;
            if (mesh.at != null or mesh.empty) continue;
            if (limit_ms) |most| if (began.untilNow(io, .awake).toMilliseconds() >= most) return;
            loader.claim(&mesh.job, io);
            self.land(mesh);
        }
    }

    /// Wait for the still tree that is being made, and use it.
    fn finishStill(self: *TraceScene) Allocator.Error!void {
        const job = self.still_job orelse return;
        self.loader.?.claim(&job.job, blocking_io.io());
        defer job.destroy();
        self.still_job = null;
        try self.installStill(job.tree, job.ids, job.moved);
    }

    /// Bring the GPU up to date with everything said since the last one. What
    /// is in `changes` afterwards is the caller's to read and clear.
    pub fn commit(self: *TraceScene) Allocator.Error!void {
        self.commits += 1;
        self.turnover = 0;
        self.slack = 0;
        if (self.options.background) try self.takeBuilt() else try self.finishBuilding(null);
        try self.standUp();
        try self.comeToRest();
        try self.placeStill();
        if (self.moving_stale) try self.placeMoving();
        try self.dropUnused();
        try self.upload();
    }

    fn takeBuilt(self: *TraceScene) Allocator.Error!void {
        const loader = self.loader orelse return;
        while (loader.takeDone()) |job| {
            if (self.still_job) |still| if (job == &still.job) {
                defer still.destroy();
                self.still_job = null;
                try self.installStill(still.tree, still.ids, still.moved);
                continue;
            };
            const mesh: *Mesh = @alignCast(@fieldParentPtr("job", job));
            self.land(mesh);
        }
    }

    /// Give a place to what waited for its mesh and has it now.
    fn standUp(self: *TraceScene) Allocator.Error!void {
        var kept: usize = 0;
        for (self.waiting.items) |id| {
            const instance = &self.instances.items[id];
            if (instance.mesh.empty) {
                instance.place = .absent;
                continue;
            }
            if (!instance.mesh.ready()) {
                self.waiting.items[kept] = id;
                kept += 1;
                continue;
            }
            try self.loosen(id);
        }
        self.waiting.shrinkRetainingCapacity(kept);
    }

    /// Whether an instance of the moving tree belongs in the still one.
    fn rests(self: *const TraceScene, instance: *const Instance) bool {
        return !self.options.background or instance.fresh or instance.moved + rest_commits <= self.commits;
    }

    /// Of what has stood long enough, rays no longer hear that it moves.
    fn comeToRest(self: *TraceScene) Allocator.Error!void {
        for (self.loose.items) |id| {
            const instance = &self.instances.items[id];
            if (!instance.moves or instance.moved + stop_commits > self.commits) continue;
            instance.moves = false;
            try self.noteChange(instance.box, true);
            try self.refresh(id);
        }
    }

    /// Make the still tree again when enough stands still beside it.
    fn placeStill(self: *TraceScene) Allocator.Error!void {
        if (self.still_job != null or self.loose.items.len == 0) return;
        var rested: usize = 0;
        for (self.loose.items) |id| rested += @intFromBool(self.rests(&self.instances.items[id]));
        const few = rested < fewest_to_settle or rested * 16 < self.still.count;
        if (rested == 0 or (few and self.options.background and self.still.count > 0)) return;

        const total = self.still.count + rested;
        const job = try StillJob.create(self.allocator, total);
        var count: usize = 0;
        for (self.instances.items, 0..) |*instance, id| {
            if (instance.place != .still and !(instance.place == .loose and self.rests(instance))) continue;
            job.ids[count] = @intCast(id);
            job.boxes[count] = instance.box;
            job.moved[count] = instance.moved;
            count += 1;
        }
        std.debug.assert(count == total);
        if (self.options.background and total > still_at_once) if (self.builder()) |loader| {
            self.still_job = job;
            loader.submit(&job.job);
            self.sendToJoin();
            return;
        };
        defer job.destroy();
        job.build();
        try self.installStill(job.tree, job.ids, job.moved);
    }

    /// While the still tree is made, what is new to the world waits for it: the
    /// moving tree is made every frame, and thousands would make it slow.
    fn sendToJoin(self: *TraceScene) void {
        var kept: usize = 0;
        for (self.loose.items) |id| {
            const instance = &self.instances.items[id];
            if (instance.fresh) {
                instance.place = .joining;
                continue;
            }
            self.loose.items[kept] = id;
            kept += 1;
        }
        self.loose.shrinkRetainingCapacity(kept);
        self.moving_stale = true;
    }

    /// Make `built` the still tree: `ids` are its boxes' instances. One that
    /// moved or went after the boxes were taken is not in it.
    fn installStill(self: *TraceScene, built: ?trace_bvh.Tree, ids: []const InstanceId, moved: []const u64) Allocator.Error!void {
        const tree = built orelse return;
        const nodes = try self.allocator.dupe(trace_bvh.Node, tree.nodes);
        errdefer self.allocator.free(nodes);
        if (!try self.makeRoom(&self.still, nodes.len)) {
            self.allocator.free(nodes);
            return;
        }
        // What the old tree held and the new one doesn't goes loose, and so does
        // what waited for the new one.
        for (self.instances.items) |*instance| {
            if (instance.place == .joining) try self.noteChange(instance.box, true);
            if (instance.place == .still or instance.place == .joining) instance.place = .loose;
        }
        self.allocator.free(self.still.nodes);
        self.still.nodes = nodes;
        self.still.count = 0;
        const base = self.still.at.? / trace_mesh.node_words;
        for (nodes, 0..) |*node, index| {
            for (&node.children, 0..) |*child, slot| {
                if (child.* == trace_bvh.no_child) continue;
                const leaf = trace_bvh.Leaf.of(child.*) orelse {
                    child.* += base;
                    continue;
                };
                const number = tree.order[leaf.first];
                const id = ids[number];
                const instance = &self.instances.items[id];
                const same = instance.place == .loose and instance.moved == moved[number];
                child.* = if (same) trace_bvh.leaf_bit | id else trace_bvh.no_child;
                if (!same) continue;
                instance.place = .still;
                instance.child = @intCast(index * trace_bvh.width + slot);
                self.still.count += 1;
            }
        }
        self.pool.write(self.still.at.?, @ptrCast(nodes));
        self.still_version += 1;
        self.loose.clearRetainingCapacity();
        for (self.instances.items, 0..) |*instance, id| {
            if (instance.place == .loose) try self.loose.append(self.allocator, @intCast(id));
        }
        self.moving_stale = true;
    }

    fn placeMoving(self: *TraceScene) Allocator.Error!void {
        self.moving_stale = false;
        self.moving.count = 0;
        if (self.loose.items.len == 0) return;
        const boxes = try self.allocator.alloc(Box, self.loose.items.len);
        defer self.allocator.free(boxes);
        for (boxes, self.loose.items) |*box, id| box.* = self.instances.items[id].box;
        if (!try self.stretchMoving(boxes)) {
            const built = try topTree(self.allocator, boxes);
            if (self.moving_tree) |*old| old.deinit(self.allocator);
            self.moving_tree = built;
            self.moving_size = null;
            self.stretches = 0;
            self.moving_ids.clearRetainingCapacity();
            try self.moving_ids.appendSlice(self.allocator, self.loose.items);
        }
        const tree = &self.moving_tree.?;
        if (!try self.makeRoom(&self.moving, tree.nodes.len)) return;
        const nodes = try self.allocator.dupe(trace_bvh.Node, tree.nodes);
        defer self.allocator.free(nodes);
        const base = self.moving.at.? / trace_mesh.node_words;
        for (nodes) |*node| {
            for (&node.children) |*child| {
                if (child.* == trace_bvh.no_child) continue;
                child.* = if (trace_bvh.Leaf.of(child.*)) |leaf| trace_bvh.leaf_bit | self.loose.items[tree.order[leaf.first]] else child.* + base;
            }
        }
        self.pool.write(self.moving.at.?, @ptrCast(nodes));
        self.moving.count = @intCast(tree.order.len);
    }

    /// Put the moving tree there was around the things in it. Not when they are
    /// others now, nor when it has got much looser by it or is some frames old:
    /// then it is built anew.
    fn stretchMoving(self: *TraceScene, boxes: []const Box) Allocator.Error!bool {
        const tree = if (self.moving_tree) |*tree| tree else return false;
        if (self.stretches == most_stretches or !std.mem.eql(InstanceId, self.moving_ids.items, self.loose.items)) return false;
        self.stretches += 1;
        const size = try trace_bvh.stretch(self.allocator, tree, boxes) orelse return false;
        const first = self.moving_size orelse size;
        self.moving_size = first;
        return size <= first * most_stretched;
    }

    /// Room in the pool for `nodes` of a tree; false when there is none.
    fn makeRoom(self: *TraceScene, tree: *TopTree, nodes: usize) Allocator.Error!bool {
        if (tree.at != null and nodes <= tree.room) return true;
        if (tree.at) |at| try self.pool.release(self.allocator, .{ .at = at, .len = tree.room * trace_mesh.node_words });
        tree.at = null;
        const room: u32 = @intCast(nodes + nodes / 2 + 16);
        tree.at = try self.pool.take(self.allocator, room * trace_mesh.node_words) orelse return false;
        tree.room = room;
        return true;
    }

    /// Free meshes nobody has used for a while.
    fn dropUnused(self: *TraceScene) Allocator.Error!void {
        if (self.commits % 16 != 0) return;
        var stale: std.ArrayList(*Mesh) = .empty;
        defer stale.deinit(self.allocator);
        var meshes = self.meshes.valueIterator();
        while (meshes.next()) |entry| {
            const mesh = entry.*;
            if (mesh.users == 0 and mesh.seen + keep_commits < self.commits) try stale.append(self.allocator, mesh);
        }
        for (stale.items) |mesh| self.dropMesh(mesh);
    }

    fn upload(self: *TraceScene) Allocator.Error!void {
        const instances: u32 = @intCast(self.records.items.len);
        const lights: u32 = @intCast(self.lights.items.len);
        if (self.world_buffer == null or instances > self.world_room or lights > self.light_room) {
            dropBuffer(self.world_buffer);
            self.world_room = @max(instances + instances / 2, 256);
            self.light_room = @max(lights + lights / 2, 16);
            self.world_buffer = wgpu.wgpuDeviceCreateBuffer(self.device, &.{
                .nextInChain = null,
                .label = text("trace_world"),
                .usage = wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst,
                .size = (@as(u64, self.world_room) * instance_words + @as(u64, self.light_room) * light_words) * trace_pool.word_bytes,
                .mappedAtCreation = 0,
            });
            self.world_generation +%= 1;
            self.writeRecords(0, instances);
        } else {
            self.uploadDirty();
        }
        self.dirty.clearRetainingCapacity();
        if (lights > 0) {
            const bytes = std.mem.sliceAsBytes(self.lights.items);
            wgpu.wgpuQueueWriteBuffer(self.queue, self.world_buffer.?, self.lightsAt() * trace_pool.word_bytes, bytes.ptr, bytes.len);
        }
        try self.tiles.bake();
        const frame: Frame = .{
            .still_root = self.still.root(),
            .moving_root = self.moving.root(),
            .lights_at = @intCast(self.lightsAt()),
            .light_count = lights,
            .tile_size = self.tiles.size,
            .tiles_across = self.tiles.across(),
            .sun_count = self.sun_count,
        };
        if (!self.frame_known or !std.meta.eql(frame, self.frame)) {
            wgpu.wgpuQueueWriteBuffer(self.queue, self.frame_buffer, 0, std.mem.asBytes(&frame), @sizeOf(Frame));
            self.frame = frame;
            self.frame_known = true;
        }
    }

    fn lightsAt(self: *const TraceScene) u64 {
        return @as(u64, self.world_room) * instance_words;
    }

    /// Send the changed records, near ones together.
    fn uploadDirty(self: *TraceScene) void {
        const ids = self.dirty.items;
        if (ids.len == 0) return;
        std.mem.sortUnstable(InstanceId, ids, {}, std.sort.asc(InstanceId));
        var first = ids[0];
        var last = ids[0];
        for (ids[1..]) |id| {
            if (id > last + 16) {
                self.writeRecords(first, last + 1);
                first = id;
            }
            last = id;
        }
        self.writeRecords(first, last + 1);
    }

    fn writeRecords(self: *TraceScene, first: u32, end: u32) void {
        if (end <= first) return;
        const bytes = std.mem.sliceAsBytes(self.records.items[first..end]);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.world_buffer.?, @as(u64, first) * instance_words * trace_pool.word_bytes, bytes.ptr, bytes.len);
    }

    /// Bind group 1 of every pass that traces, as of the last `commit`.
    pub fn bindGroup(self: *TraceScene) Allocator.Error!wgpu.WGPUBindGroup {
        // A scene with nothing in it still has buffers to bind.
        if (self.pool.buffer == null) {
            const at = (try self.pool.take(self.allocator, trace_mesh.node_words)).?;
            try self.pool.release(self.allocator, .{ .at = at, .len = trace_mesh.node_words });
        }
        const key = [3]u32{ self.pool.generation, self.world_generation, self.tiles.generation };
        if (self.group) |group| {
            if (std.mem.eql(u32, &key, &self.group_key)) return group;
            wgpu.wgpuBindGroupRelease(group);
        }
        const entries = [_]wgpu.WGPUBindGroupEntry{
            compute.bufferBindGroupEntry(0, self.pool.buffer.?, self.pool.byteCount()),
            compute.bufferBindGroupEntry(1, self.world_buffer.?, wgpu.wgpuBufferGetSize(self.world_buffer.?)),
            compute.bufferBindGroupEntry(2, self.frame_buffer, @sizeOf(Frame)),
            self.tiles.groupEntry(3),
        };
        self.group = trace_pass.bindGroup(self.device, "trace_scene", self.layout, &entries);
        self.group_key = key;
        return self.group.?;
    }

    // ─── The same on the CPU ──────────────────────────────────────────────────

    /// Where a ray meets the scene first, worked out here: the shader's answer,
    /// for tests and for what the CPU asks itself. Pictures are left out, so a
    /// cutout counts as whole.
    pub fn trace(self: *const TraceScene, ray: trace_bvh.Ray, limit: f32) ?struct { instance: InstanceId, hit: trace_mesh.Hit } {
        var nearest = limit;
        var found: ?struct { instance: InstanceId, hit: trace_mesh.Hit } = null;
        for (self.instances.items, 0..) |*instance, id| {
            if (instance.place != .still and instance.place != .loose) continue;
            const inverse = zm.inverse(instance.matrix);
            const from: [4]f32 = zm.mul(math.vec4(ray.origin[0], ray.origin[1], ray.origin[2], 1), inverse);
            const along: [4]f32 = zm.mul(math.vec4(ray.direction[0], ray.direction[1], ray.direction[2], 0), inverse);
            const hit = instance.mesh.built.?.trace(.{ .origin = from[0..3].*, .direction = along[0..3].* }, nearest, false) orelse continue;
            nearest = hit.at;
            found = .{ .instance = @intCast(id), .hit = hit };
        }
        return if (found) |one| .{ .instance = one.instance, .hit = one.hit } else null;
    }
};

fn shiftPlace(place: *[3]f32, by: [3]f64) void {
    for (place, by) |*lane, metres| lane.* = @floatCast(@as(f64, lane.*) + metres);
}

/// Whether both are the same place, give or take `slack` metres, turned the same way.
fn standsAs(first: Mat, second: Mat, slack: f32) bool {
    if (!std.mem.eql(u8, std.mem.asBytes(first[0..3]), std.mem.asBytes(second[0..3]))) return false;
    const apart: [4]f32 = @abs(first[3] - second[3]);
    return apart[0] <= slack and apart[1] <= slack and apart[2] <= slack;
}

/// `len` rounded up so that a node can begin after it.
fn alignNode(len: usize) usize {
    return std.mem.alignForward(usize, len, trace_mesh.node_words);
}

fn halves(low: f32, high: f32) u32 {
    const first: u32 = @intFromFloat(@round(std.math.clamp(low, 0, 1) * 65535));
    const second: u32 = @intFromFloat(@round(std.math.clamp(high, 0, 1) * 65535));
    return first | second << 16;
}

/// An instance as the shader reads it (`trace_record` there).
fn recordOf(instance: *const Instance) [instance_words]Word {
    const mesh = &instance.mesh.built.?;
    const at = instance.mesh.at.?;
    const surface = &instance.surface;
    // Row vectors here, so the inverse's columns are the shader's rows.
    const rows = zm.transpose(zm.inverse(instance.matrix));
    var flags: u32 = 0;
    if (surface.casts) flags |= flag_casts;
    if (surface.two_sided) flags |= flag_two_sided;
    if (surface.cutoff > 0) flags |= flag_cutout;
    if (surface.painted) flags |= flag_painted;
    if (surface.unlit) flags |= flag_unlit;
    if (instance.moves) flags |= flag_moves;
    const uv = [4]f32{
        mesh.uv_box.lo[0] * surface.uv_scale[0] + surface.uv_offset[0],
        mesh.uv_box.lo[1] * surface.uv_scale[1] + surface.uv_offset[1],
        mesh.uv_box.size[0] * surface.uv_scale[0],
        mesh.uv_box.size[1] * surface.uv_scale[1],
    };
    return .{
        @bitCast(@as([4]f32, rows[0])),
        @bitCast(@as([4]f32, rows[1])),
        @bitCast(@as([4]f32, rows[2])),
        .{ at / trace_mesh.node_words, at + mesh.shapesAt(), at + mesh.looksAt(), flags },
        .{ @bitCast(surface.base[0]), @bitCast(surface.base[1]), @bitCast(surface.base[2]), halves(surface.metallic, surface.roughness) },
        .{ @bitCast(surface.glow[0]), @bitCast(surface.glow[1]), @bitCast(surface.glow[2]), halves(surface.alpha, surface.cutoff) },
        @bitCast(uv),
        .{ surface.base_tile | surface.glow_tile << 16, surface.numbers_tile | surface.normal_tile << 16, @bitCast(surface.normal_scale), 0 },
    };
}

test {
    _ = @import("trace_scene_tests.zig");
}
