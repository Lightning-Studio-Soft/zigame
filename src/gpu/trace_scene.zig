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
const constants = @import("constants.zig");
const glow_groups = @import("glow_groups.zig");
const glow_share = @import("glow_share.zig");
const light_movers = @import("light_movers.zig");
const light_mod = @import("../scene/light/light.zig");
const painted_glows = @import("painted_glows.zig");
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
pub const glow_words = 2;
/// The bind group every pass that traces gives to this scene.
pub const group_index = 1;

/// The most GPU memory meshes and trees take: what a storage buffer may be
/// bound at in every WebGPU.
pub const most_geometry_bytes: u64 = 128 << 20;
/// The most things rays can meet, and the most lights they ask. The buffer they share with what glows, which may be
/// all of the things, is then never larger than the same limit: past it the card refuses every picture's work.
pub const most_instances: u32 = 800_000;
pub const most_lights: u32 = (most_geometry_bytes / trace_pool.word_bytes - @as(u64, most_instances) * (instance_words + glow_words)) / light_words;
/// The end of it, one part in so many, is kept for the trees: however many
/// triangles there are, rays have to find their way to them.
const tree_share = 16;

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
    /// It found no room, and is put in the pool once there is some.
    homeless: bool = false,
    /// It is with the loader.
    sent: bool = false,
    /// Instances of it.
    users: u32 = 0,
    /// The commit somebody last asked for it or used it.
    seen: u64 = 0,
    /// What was worked out about the pictures it glows by.
    painted: painted_glows.PaintedGlows = .{},

    fn run(job: *loader_mod.Job, _: std.Io) void {
        const self: *Mesh = @alignCast(@fieldParentPtr("job", job));
        self.build();
    }

    /// Refused the memory for it, it keeps what it is made from and can be built
    /// another time.
    fn build(self: *Mesh) void {
        if (self.triangles == null) if (self.recipe) |*recipe| {
            self.triangles = recipe.make(self.allocator, &recipe.numbers) catch return;
        };
        if (self.triangles == null) return;
        const triangles = &self.triangles.?;
        self.built = trace_mesh.build(self.allocator, .{
            .vertices = triangles.vertices,
            .indices = triangles.indices,
            .paint = triangles.paint,
        }) catch return;
        triangles.deinit(self.allocator);
        self.triangles = null;
    }

    fn destroy(self: *Mesh) void {
        if (self.triangles) |*triangles| triangles.deinit(self.allocator);
        if (self.built) |*built| built.deinit(self.allocator);
        self.painted.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// How much of the mesh glows by the picture `small`, `scale` times as large, in square
    /// metres (`glow_share.painted`). Null when that can't be known. Worked out by thousands
    /// of looks at the picture, and kept.
    fn paintedBy(self: *Mesh, small: trace_tiles.Tiles.Small, surface: *const Surface, scale: [3]f32) ?f32 {
        const mesh = &self.built.?;
        var asked: painted_glows.Look = .{ .number = small.number, .uv_scale = surface.uv_scale, .uv_offset = surface.uv_offset, .scale = scale };
        // A picture that scrolls over all of itself shows as much of it as before.
        for (&asked.uv_offset, surface.uv_scale, mesh.uv_box.size) |*offset, larger, size| {
            if (@abs(larger) * size > 0.999) offset.* = 0;
        }
        if (self.painted.get(self.allocator, asked)) |metres| return metres;
        const look = asked.rounded();
        const picture = small.picture.brightness() orelse return null;
        var marks: [glow_share.mark_count]glow_share.Mark = undefined;
        const area = mesh.mark(&marks);
        if (!(area > 0)) return null;
        var lights: [glow_share.mark_count]f32 = undefined;
        for (&lights, &marks) |*light, *place| {
            var uv: [2]f32 = undefined;
            for (&uv, place.uv, look.uv_scale, look.uv_offset) |*to, from, larger, offset| to.* = from * larger + offset;
            light.* = small.picture.lightAt(picture, uv);
        }
        const metres = glow_share.painted(&marks, &lights, area, look.scale);
        self.painted.put(self.allocator, asked, metres);
        return metres;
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
    /// How many times as much the thing shows of itself that this is a part of: a limb
    /// throws as much of its glow as the whole character does.
    whole: f32 = 1,
    /// It is the ball around a limb, which is thicker than that: what begins on the skin begins inside of it.
    ball: bool = false,

    /// The light it gives off in its brightest colour, taking its glow picture for white.
    fn brightest(self: *const Surface) f32 {
        const glow = @max(self.glow[0], self.glow[1], self.glow[2]);
        return if (self.unlit) glow + @max(self.base[0], self.base[1], self.base[2]) else glow;
    }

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
const flag_small_glow: u32 = 64;
const flag_goes: u32 = 128;
const flag_ball: u32 = 256;
const flag_closed: u32 = 512;

/// The longest side of what is taken for the glass of a lamp in it, in metres.
const most_glass = 0.5;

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
    /// It has stood since, but is somebody, or a thing like them (`isBody`): for rays it goes on moving.
    roams: bool = false,
    /// It is on its way: `left_at` it was `a_step` from where it had been, at `left` now, and that was no longer than
    /// `stays_after` ago. Who only sways isn't.
    goes: bool = false,
    left: [3]f32 = .{ 0, 0, 0 },
    /// Where it was at the commit before it moved the last time.
    from: [3]f32 = .{ 0, 0, 0 },
    left_at: u32 = 0,
    /// It came to where it is bit by bit, not from one picture to the next.
    slid: bool = false,
    /// How often it has begun to of late: one less for every `calm_commits` it stood.
    starts: u8 = 0,
    /// Its record is in `TraceScene.dirty`.
    unsent: bool = false,
    /// The part of its glow rays are told of, as of `box` (`Options.large_glow_only`).
    throws: f32 = 1,
    /// It is in `TraceScene.glowing`.
    listed: bool = false,
    /// When it was last seen to glow there, by the scene's clock.
    glowed_at: ?u32 = null,

    const Place = enum {
        /// Nobody's: in the free list.
        free,
        /// Its mesh isn't built yet.
        waiting,
        /// Nothing to meet: an empty mesh, a matrix that flattens it, or no room for it (`hasRoom`).
        absent,
        /// On its way into the still tree, which is being made off the frame.
        joining,
        /// In the tree of what stands still.
        still,
        /// In the tree of what moved lately.
        loose,
    };

    /// The light it throws, in its brightest colour.
    fn brightness(self: *const Instance) f32 {
        return self.surface.brightest() * self.throws;
    }

    /// Whether a place can ask it for its light at `clock`, as it asks a lamp. Only its rays know where a cutout has holes. A sign
    /// that is switched off may still glow by a thousandth, and one that blinks is asked while it is dark: each time it came
    /// back all around it began anew, and was blotchy.
    fn isAsked(self: *const Instance, clock: u32) bool {
        if (!self.isBuilt() or self.surface.cutoff > 0) return false;
        if (self.brightness() > least_glow) return true;
        return self.darkFor(clock) < asked_after;
    }

    /// Milliseconds since it last glowed.
    fn darkFor(self: *const Instance, clock: u32) u32 {
        return if (self.glowed_at) |at| clock -% at else std.math.maxInt(u32);
    }

    /// Whether it stands about and shuts no opening, as somebody does, a barrel or a crate: it is less than `large`
    /// along a second side, and no sheet. A sheet is at most half as thick as broad, as the door of a safe, and a
    /// narrow one a quarter, as a cupboard's: somebody is half as thick too. Measured along its own sides, or a door
    /// that is ajar would be a body.
    fn isBody(self: *const Instance) bool {
        const built = self.mesh.built orelse return false;
        const bounds = &built.bounds;
        const scale = glow_share.scaleOf(self.matrix);
        var sides: [3]f32 = undefined;
        for (&sides, bounds.min, bounds.max, scale) |*side, low, high, larger| side.* = (high - low) * larger;
        std.mem.sort(f32, &sides, {}, std.sort.desc(f32));
        const sheet: f32 = if (sides[1] >= broad) 2 else 4;
        return sides[1] < large and sides[1] < sheet * sides[2];
    }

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
    /// It starts and stops again and again, as a lift does.
    usual: bool = false,
    /// The shape is of somebody, or of a thing like them, and shuts no opening (`Instance.isBody`).
    body: bool = false,
    /// It did so from one picture to the next: it came, went or is somewhere else, or it
    /// began or stopped to glow.
    sudden: bool = false,
    /// It is on its way (`Instance.goes`), and doesn't sway where it stands.
    goes: bool = false,
    /// It came there bit by bit and stands now, as a door does that has swung open or shut.
    stops: bool = false,
    /// The light it throws, or threw until now, in its brightest colour.
    glow: f32 = 0,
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

/// One of the things that glow, as `trace_glow` in the shader has it.
const Glow = extern struct {
    middle: [3]f32,
    /// Its light times what it shows of itself, about: only how often it is asked goes by it.
    power: f32,
    instance: u32,
    triangles: u32,
    /// From its middle to its farthest corner, in metres.
    reach: f32,
    /// It went dark, and nothing of it is shown any more (`shown_after`).
    dark: u32,

    fn of(id: InstanceId, instance: *const Instance, clock: u32) Glow {
        const low: @Vector(3, f32) = instance.box.min;
        const high: @Vector(3, f32) = instance.box.max;
        const sides = high - low;
        return .{
            .middle = (low + high) * @as(@Vector(3, f32), @splat(0.5)),
            .power = instance.brightness() * (sides[0] * sides[1] + sides[1] * sides[2] + sides[2] * sides[0]),
            .instance = id,
            .triangles = instance.mesh.built.?.triangles,
            .reach = 0.5 * @sqrt(@reduce(.Add, sides * sides)),
            .dark = @intFromBool(instance.brightness() <= least_glow and instance.darkFor(clock) >= shown_after),
        };
    }
};

/// `TraceFrame` in the shader.
const Frame = extern struct {
    still_root: u32,
    moving_root: u32,
    lights_at: u32,
    light_count: u32,
    tile_size: u32,
    tiles_across: u32,
    sun_count: u32,
    lamp_near: f32 = constants.POINT_SHADOW_NEAR,
    glows_at: u32,
    glow_count: u32,
    unused: [2]u32 = .{ 0, 0 },

    comptime {
        std.debug.assert(constants.POINT_SHADOW_NEAR == constants.SPOT_SHADOW_NEAR);
    }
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

/// Commits without moving before something may go back to the still tree.
const rest_commits = 60;
/// Commits without moving before rays no longer hear that something moves.
pub const stop_commits = 10;
/// Metres somebody gets away from where they stood once they are on their way, and milliseconds without that after
/// which they stay, though they sway. A crate that is pushed along at a tenth of a walk is still on its way.
const a_step = 0.05;
const stays_after = 500;
/// Metres from which a thing is large: along two sides, and it shuts an opening as a wall does.
pub const large = 1.5;
/// Metres along a second side from which a door is broad enough for somebody to go through.
pub const broad = 0.8;
/// What part of its size a thing has to be from where it was, and what part of its glow has
/// to be another one, from one picture to the next, to be a sudden change.
pub const leap_part = 0.25;
const flare_part = 0.5;
/// The least glow whose light on a wall one can see, however near.
const least_glow = 0.003;
/// Milliseconds after a thing went dark in which the places around it still show what they found of it, and in which they
/// ask it. A broken tube is dark for less than the first, and most signs that blink for less than the second.
const shown_after = 250;
const asked_after = 10_000;
/// How often something may begin to move before that is what it does all the time, and
/// commits without moving after which one of them counts no more.
const most_starts = 3;
const calm_commits = 300;
/// Fewer than this many standing still in the moving tree are left there.
const fewest_to_settle = 32;
/// Commits the moving tree is only stretched for, while the same things move, and
/// how much its nodes may grow by that.
const most_stretches = 16;
const most_stretched = 1.3;
/// Small things that glow and their neighbours a frame looks at, at most, so that thousands of
/// them that move at once cost no more than hundreds: each has its turn some frames later.
const glow_pairs = 100_000;
/// Commits a mesh nobody uses is kept for.
const keep_commits = 240;

pub const Options = struct {
    /// Texels along a side of the picture each material map is kept as.
    tile: u32 = 64,
    /// Build off the frame. False builds every mesh before `commit` answers.
    background: bool = true,
    /// Every commit is for a picture that knows of none before it, a still. Nothing has moved there or gone dark, and all
    /// of it is in the still tree and waited for. Only its meshes are built off the frame.
    alone: bool = false,
    /// What glows and is small gives rays no light, for those who send too few to find it
    /// (`glow_share.zig`).
    large_glow_only: bool = false,
    /// Up to this many instances the still tree is made inside `commit`, in about a
    /// millisecond; more go to the loader's thread.
    still_at_once: u32 = 2000,
    /// The most things there is room for: fewer than `most_instances` in a test.
    most: u32 = most_instances,
};

pub const TraceScene = struct {
    allocator: Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    options: Options,
    loader: ?*loader_mod.Loader = null,
    pool: trace_pool.Pool,
    tiles: trace_tiles.Tiles,
    /// What glows and is small, and what of that stands together.
    glows: glow_groups.GlowGroups,
    meshes: std.AutoHashMapUnmanaged(MeshKey, *Mesh) = .empty,
    instances: std.ArrayList(Instance) = .empty,
    /// The GPU's instances, as they are there or will be after `commit`.
    records: std.ArrayList([instance_words]Word) = .empty,
    free: std.ArrayList(InstanceId) = .empty,
    /// Free numbers past the last the GPU has room for, taken when there is no other.
    beyond: std.ArrayList(InstanceId) = .empty,
    /// Instances that have such a number, so nothing meets them (`makesRoom`).
    crowded: usize = 0,
    waiting: std.ArrayList(InstanceId) = .empty,
    loose: std.ArrayList(InstanceId) = .empty,
    /// Whose records the GPU doesn't have yet, each once.
    dirty: std.ArrayList(InstanceId) = .empty,
    /// Meshes the pool had no room for, and `Pool.chances` when they last looked.
    homeless: usize = 0,
    looked_at: ?u64 = null,
    /// A mesh was refused the memory to build it.
    unbuilt: bool = false,
    /// Suns first.
    lights: std.ArrayList(light_mod.GpuLight) = .empty,
    sun_count: u32 = 0,
    /// What glows, and may be asked for its light; and as the GPU has it since the last `commit`.
    glowing: std.ArrayList(InstanceId) = .empty,
    glow_entries: std.ArrayList(Glow) = .empty,
    still: TopTree = .{},
    /// The nodes of the still tree something left since the last `commit`: the first of
    /// them, and the one behind the last.
    emptied: [2]u32 = .{ 0, 0 },
    moving: TopTree = .{},
    still_job: ?*StillJob = null,
    /// The commit in which there was no memory or no room for a new still tree.
    still_refused: ?u64 = null,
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
    /// Instances that came, went or left where they stood since the last commit, and
    /// those that went on moving.
    turnover: usize = 0,
    wandered: usize = 0,
    commits: u64 = 0,
    /// Milliseconds of the scene that have passed, and how many do with the next commit.
    clock: u32 = 0,
    passes: u32 = 17,
    /// How far from where it stands `move` may put what hasn't moved, in metres:
    /// not at all, but in the picture in which the origin did (`shiftOrigin`).
    slack: f32 = 0,
    world_buffer: ?wgpu.WGPUBuffer = null,
    /// Instances and lights `world_buffer` has room for.
    world_room: u32 = 0,
    light_room: u32 = 0,
    glow_room: u32 = 0,
    frame_buffer: wgpu.WGPUBuffer,
    frame: Frame = undefined,
    frame_known: bool = false,
    layout: wgpu.WGPUBindGroupLayout,
    group: ?wgpu.WGPUBindGroup = null,
    group_key: [3]u32 = .{ 0, 0, 0 },
    world_generation: u32 = 0,
    warned_full: bool = false,
    warned_crowded: bool = false,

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
            .glows = .init(allocator),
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
        self.beyond.deinit(allocator);
        self.waiting.deinit(allocator);
        self.loose.deinit(allocator);
        self.dirty.deinit(allocator);
        self.changes.deinit(allocator);
        self.lights.deinit(allocator);
        self.glowing.deinit(allocator);
        self.glow_entries.deinit(allocator);
        allocator.free(self.still.nodes);
        allocator.free(self.moving.nodes);
        if (self.moving_tree) |*tree| tree.deinit(allocator);
        self.moving_ids.deinit(allocator);
        if (self.group) |group| wgpu.wgpuBindGroupRelease(group);
        dropBuffer(self.world_buffer);
        dropBuffer(self.frame_buffer);
        self.pool.deinit(allocator);
        self.tiles.deinit();
        self.glows.deinit();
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
        const world: u64 = self.glowsAt() + @as(u64, self.glow_room) * glow_words;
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
        self.build(mesh);
        return mesh;
    }

    /// Whether a commit goes on from the one before it. If not, all there is stands where it was put.
    fn goesOn(self: *const TraceScene) bool {
        return self.options.background and !self.options.alone;
    }

    fn build(self: *TraceScene, mesh: *Mesh) void {
        if (self.options.background) if (self.builder()) |loader| {
            mesh.sent = true;
            loader.submit(&mesh.job);
            return;
        };
        mesh.build();
        self.land(mesh);
    }

    /// Build those again that were refused the memory for it.
    fn buildAgain(self: *TraceScene) void {
        if (!self.unbuilt) return;
        self.unbuilt = false;
        var meshes = self.meshes.valueIterator();
        while (meshes.next()) |entry| {
            const mesh = entry.*;
            if (!mesh.sent and mesh.built == null) self.build(mesh);
        }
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
        mesh.sent = false;
        if (mesh.built == null) {
            self.unbuilt = true;
            return;
        }
        const built = &mesh.built.?;
        mesh.empty = true;
        if (built.triangles == 0) return;
        const at = self.pool.take(self.allocator, lengthOf(built), self.meshEnd()) catch null orelse {
            if (!mesh.homeless) self.homeless += 1;
            mesh.homeless = true;
            return;
        };
        if (mesh.homeless) self.homeless -= 1;
        mesh.homeless = false;
        mesh.empty = false;
        self.pool.write(at, built.words);
        mesh.at = at;
    }

    /// The word of the pool behind the last that meshes may have.
    fn meshEnd(self: *const TraceScene) u32 {
        return self.pool.most - self.pool.most / tree_share;
    }

    /// Have the meshes that found no room look again when there may be some: what
    /// nobody uses makes way for them.
    fn findRoom(self: *TraceScene) void {
        if (self.homeless == 0) return;
        self.dropUnused(1);
        if (self.looked_at == self.pool.chances) return self.sayFull();
        self.looked_at = self.pool.chances;
        var meshes = self.meshes.valueIterator();
        while (meshes.next()) |entry| if (entry.*.homeless) self.land(entry.*);
        for (self.instances.items, 0..) |*instance, id| {
            if (instance.place != .absent or instance.mesh.empty) continue;
            instance.place = .waiting;
            self.waiting.appendAssumeCapacity(@intCast(id));
        }
    }

    fn sayFull(self: *TraceScene) void {
        if (self.warned_full) return;
        self.warned_full = true;
        log.warn("light bouncing off surfaces: {d} MB of triangles is all it keeps, so some things neither throw light back nor stand in its way", .{@as(u64, self.meshEnd()) * trace_pool.word_bytes >> 20});
    }

    fn dropMesh(self: *TraceScene, mesh: *Mesh) void {
        std.debug.assert(mesh.users == 0);
        // One still being built is waited for: its job is inside it.
        if (self.loader) |loader| loader.claim(&mesh.job, blocking_io.io());
        if (mesh.homeless) self.homeless -= 1;
        if (mesh.at) |at| self.pool.release(self.allocator, .{ .at = at, .len = lengthOf(&mesh.built.?) });
        _ = self.meshes.remove(mesh.key);
        mesh.destroy();
    }

    // ─── Instances ────────────────────────────────────────────────────────────

    /// Stand `mesh` in the world. Rays meet it from the next `commit` on, or
    /// from when the mesh is built.
    pub fn place(self: *TraceScene, mesh: *Mesh, matrix: Mat, surface: Surface) Allocator.Error!InstanceId {
        const id = self.free.pop() orelse if (self.instances.items.len < self.options.most) try self.another() else self.beyond.pop() orelse try self.another();
        const instance = &self.instances.items[id];
        const unsent = instance.unsent;
        instance.* = .{ .mesh = mesh, .matrix = matrix, .surface = surface, .box = undefined, .place = .waiting, .moved = self.commits, .unsent = unsent, .left = placeOf(matrix), .from = placeOf(matrix) };
        for (surface.pictures()) |tile| self.tiles.hold(tile);
        mesh.users += 1;
        self.waiting.appendAssumeCapacity(id);
        self.turnover += 1;
        self.crowded += @intFromBool(!self.hasRoom(id));
        return id;
    }

    /// Whether the GPU has room for an instance. One that came when there was none has nothing to meet, until whoever
    /// placed it calls `takeIn` once `makesRoom` says so.
    pub fn hasRoom(self: *const TraceScene, id: InstanceId) bool {
        return id < self.options.most;
    }

    /// Whether something is left out and there is room for it by now.
    pub fn makesRoom(self: *const TraceScene) bool {
        return self.crowded > 0 and self.free.items.len > 0;
    }

    /// Give an instance that was left out the room of one that went, and answer its new number.
    pub fn takeIn(self: *TraceScene, id: InstanceId) Allocator.Error!InstanceId {
        const instance = self.instances.items[id];
        const taken = try self.place(instance.mesh, instance.matrix, instance.surface);
        self.remove(id);
        return taken;
    }

    /// Say once in each world how much of it is left out.
    fn sayCrowded(self: *TraceScene) void {
        if (self.crowded == 0 or self.warned_crowded) return;
        self.warned_crowded = true;
        log.warn("light bouncing off surfaces: {d} things are all it keeps, so {d} more neither throw light back nor stand in its way", .{ self.options.most, self.crowded });
    }

    /// One more instance, with room for its number in every list it may ever be in:
    /// nothing said of it later needs memory.
    fn another(self: *TraceScene) Allocator.Error!InstanceId {
        const count = self.instances.items.len + 1;
        for ([_]*std.ArrayList(InstanceId){ &self.free, &self.beyond, &self.waiting, &self.loose, &self.dirty, &self.glowing }) |list| try list.ensureTotalCapacity(self.allocator, count);
        try self.glow_entries.ensureTotalCapacity(self.allocator, count);
        try self.records.ensureTotalCapacity(self.allocator, count);
        const instance = try self.instances.addOne(self.allocator);
        instance.unsent = false;
        self.records.appendAssumeCapacity(@splat(@splat(0)));
        return @intCast(count - 1);
    }

    /// Move an instance. Nothing happens when `matrix` is where it stands.
    pub fn move(self: *TraceScene, id: InstanceId, matrix: Mat) void {
        const instance = &self.instances.items[id];
        if (std.mem.eql(u8, std.mem.asBytes(&instance.matrix), std.mem.asBytes(&matrix))) return;
        const same = self.slack > 0 and standsAs(instance.matrix, matrix, self.slack);
        // A limb goes along with its body first and then into its pose, before the next commit: where it was in between nobody saw. And
        // what was only put there since the last one was nowhere before.
        if (!same and instance.moved != self.commits) {
            instance.from = placeOf(instance.matrix);
        } else if (!same and instance.fresh) {
            instance.from = placeOf(matrix);
        }
        instance.matrix = matrix;
        if (same) return if (instance.isBuilt()) self.refresh(id);
        const solid = !instance.moves;
        const stood = solid or (instance.roams and instance.moved + stop_commits <= self.commits);
        if (stood) {
            const calm = std.math.lossyCast(u8, (self.commits - instance.moved) / calm_commits);
            // `@min` alone has as few bits as `most_starts` needs, and no room for one more.
            const before: u8 = @min(instance.starts -| calm, most_starts);
            instance.starts = before + 1;
        }
        instance.moved = self.commits;
        instance.fresh = false;
        // It may have grown, and be a wall where it stops.
        instance.roams = instance.roams and instance.isBody();
        if (stood) self.turnover += 1 else self.wandered += 1;
        instance.moves = self.goesOn();
        const now = placeOf(matrix);
        const apart = @as(@Vector(3, f32), now) - @as(@Vector(3, f32), instance.left);
        if (!(@reduce(.Add, apart * apart) < a_step * a_step)) {
            instance.goes = true;
            instance.left = now;
            instance.left_at = self.clock;
        }
        const leaps = stood and leapt(instance);
        instance.slid = !leaps;
        switch (instance.place) {
            .free => unreachable,
            .waiting => {},
            .joining => self.loosen(id, true),
            .absent => {
                instance.place = .waiting;
                self.waiting.appendAssumeCapacity(id);
            },
            .still => {
                self.noteChange(instance, solid, leaps);
                self.detach(instance);
                self.loosen(id, leaps);
            },
            .loose => {
                self.noteChange(instance, solid, leaps);
                if (!self.settle(id)) {
                    self.dropLoose(id);
                    instance.place = .absent;
                    return;
                }
                self.noteChange(instance, !instance.moves, leaps);
                self.moving_stale = true;
                self.refresh(id);
            },
        }
    }

    /// One of `loose`, for `light_movers.zig`: where it is, and whether it moved just now. Null for what isn't one of them any more.
    pub fn bodyOf(self: *const TraceScene, id: InstanceId) ?light_movers.Body {
        const instance = &self.instances.items[id];
        if (instance.place != .loose) return null;
        const built = instance.mesh.built orelse return null;
        return .{
            .at = placeOf(instance.matrix),
            .from = instance.from,
            .box = instance.box,
            .limb = .of(&built.bounds, instance.matrix),
            .moves = instance.goes or instance.moved + 1 >= self.commits,
            .fresh = instance.fresh,
        };
    }

    /// Whether it is an `isBody`: no wall that slides, and no lift.
    pub fn isSomebody(self: *const TraceScene, id: InstanceId) bool {
        return self.instances.items[id].isBody();
    }

    /// Whether a built instance is a good part of its size from where it was, at once: what
    /// swings or walks is not.
    fn leapt(instance: *const Instance) bool {
        if (!instance.isBuilt()) return false;
        const now = culling.transformBox(instance.mesh.built.?.bounds, instance.matrix);
        var off: f32 = 0;
        var size: f32 = 0;
        for (instance.box.min, instance.box.max, now.min, now.max) |low, high, lower, higher| {
            off = @max(off, @abs(lower - low), @abs(higher - high));
            size = @max(size, high - low);
        }
        return off > leap_part * size;
    }

    /// The world's origin moved (docs/PROCGEN.md -> "The floating origin"), and all
    /// there is stands `by` metres from where it stood: the trees and what is in them
    /// go along, and nothing changed. What `move` says of them before the next
    /// `commit` may be off by a rounding.
    pub fn shiftOrigin(self: *TraceScene, by: [3]f64) void {
        // A tree on its way has its boxes where things stood.
        self.finishStill();
        for (self.instances.items, 0..) |*instance, id| {
            if (instance.place == .free) continue;
            var at: [4]f32 = instance.matrix[3];
            shiftPlace(at[0..3], by);
            instance.matrix[3] = at;
            shiftPlace(&instance.left, by);
            shiftPlace(&instance.from, by);
            if (!instance.isBuilt()) continue;
            shiftPlace(&instance.box.min, by);
            shiftPlace(&instance.box.max, by);
            self.refresh(@intCast(id));
        }
        self.glows.shift(by);
        for (self.still.nodes) |*node| shiftPlace(&node.origin, by);
        if (self.still.at) |at| self.pool.write(at, @ptrCast(self.still.nodes));
        self.moving_stale = true;
        const farthest = @max(@abs(by[0]), @abs(by[1]), @abs(by[2]));
        // Some roundings of a number as large as where things stood.
        self.slack = @floatCast(farthest * 0x1p-20);
    }

    /// Change what an instance looks like.
    pub fn repaint(self: *TraceScene, id: InstanceId, surface: Surface) void {
        const instance = &self.instances.items[id];
        if (std.meta.eql(instance.surface, surface)) return;
        // What it gave off is gone with its old look.
        const gave = instance.brightness();
        const gives = surface.brightest() * instance.throws;
        const flares = @abs(gives - gave) > flare_part * @max(gives, gave);
        if (gave > gives and (instance.place == .still or instance.place == .loose)) self.noteChange(instance, false, flares);
        for (surface.pictures()) |tile| self.tiles.hold(tile);
        for (instance.surface.pictures()) |tile| self.tiles.drop(tile);
        instance.surface = surface;
        if (instance.isBuilt()) instance.throws = self.partThrown(id);
        switch (instance.place) {
            .free => unreachable,
            .waiting, .absent => {},
            .joining => self.refresh(id),
            .still, .loose => {
                self.noteChange(instance, false, flares);
                self.refresh(id);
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
                self.noteChange(instance, !instance.moves, true);
                self.detach(instance);
            },
            .loose => {
                self.noteChange(instance, !instance.moves, true);
                self.dropLoose(id);
            },
        }
        for (instance.surface.pictures()) |tile| self.tiles.drop(tile);
        self.glows.drop(id);
        if (instance.listed) {
            instance.listed = false;
            _ = self.glowing.swapRemove(std.mem.indexOfScalar(InstanceId, self.glowing.items, id).?);
        }
        instance.mesh.users -= 1;
        instance.mesh.seen = self.commits;
        instance.place = .free;
        if (self.hasRoom(id)) {
            self.free.appendAssumeCapacity(id);
        } else {
            self.beyond.appendAssumeCapacity(id);
            self.crowded -= 1;
        }
        self.turnover += 1;
    }

    /// Where an instance is, or null while nothing can meet it.
    pub fn boxOf(self: *const TraceScene, id: InstanceId) ?Box {
        const instance = &self.instances.items[id];
        return if (instance.place == .still or instance.place == .loose) instance.box else null;
    }

    /// Whether rays can't meet an instance yet, but will.
    pub fn isComing(self: *const TraceScene, id: InstanceId) bool {
        return switch (self.instances.items[id].place) {
            .waiting, .joining => true,
            .free, .absent, .still, .loose => false,
        };
    }

    fn noteChange(self: *TraceScene, instance: *const Instance, shape: bool, sudden: bool) void {
        if (self.changed_all) return;
        const change: Change = .{ .box = instance.box, .shape = shape, .usual = instance.starts > most_starts, .body = shape and instance.isBody(), .sudden = sudden, .goes = instance.goes, .glow = instance.brightness() };
        // Without the memory to say what, it may have been anything.
        self.changes.append(self.allocator, change) catch {
            self.changed_all = true;
        };
    }

    /// Work out where an instance is now; false when it is nowhere.
    fn settle(self: *TraceScene, id: InstanceId) bool {
        const instance = &self.instances.items[id];
        instance.box = culling.transformBox(instance.mesh.built.?.bounds, instance.matrix);
        const size = zm.determinant(instance.matrix)[0];
        if (!trace_bvh.isWhole(instance.box) or !std.math.isFinite(size) or @abs(size) <= 1.0e-24) {
            self.glows.drop(id);
            return false;
        }
        instance.throws = self.partThrown(id);
        return true;
    }

    /// The part of its glow an instance throws where it stands, as large as it is there and
    /// beside what glows around it.
    fn partThrown(self: *TraceScene, id: InstanceId) f32 {
        const instance = &self.instances.items[id];
        const shine = instance.surface.brightest();
        if (!self.options.large_glow_only) return 1;
        if (!(shine > 0)) {
            self.glows.drop(id);
            return 1;
        }
        const mesh = &instance.mesh.built.?;
        var sides: [3]f32 = undefined;
        for (&sides, mesh.bounds.min, mesh.bounds.max) |*side, low, high| side.* = high - low;
        const scale = glow_share.scaleOf(instance.matrix);
        var metres = glow_share.shown(mesh.faces, sides, scale);
        // Its picture says where it glows, when that is all it shows.
        if (!instance.surface.unlit) if (self.tiles.smallOf(instance.surface.glow_tile)) |small| {
            metres = @min(metres, instance.mesh.paintedBy(small, &instance.surface, scale) orelse metres);
        };
        metres *= instance.surface.whole;
        // A limb counts for all of its character already.
        if (instance.surface.whole != 1) return glow_share.share(metres);
        var middle: [3]f32 = undefined;
        for (&middle, instance.box.min, instance.box.max) |*lane, low, high| lane.* = low + (high - low) / 2;
        const counts = self.glows.put(id, .{ .at = middle, .metres = metres, .shine = shine });
        // One that was there before throws what it did until `renewGlows`.
        return if (counts) |alone| glow_share.share(alone) else instance.throws;
    }

    /// Whoever has another neighbour that glows may throw more or less of its own glow. After
    /// about `most_pairs` of them the rest waits for the next frame.
    fn renewGlows(self: *TraceScene, most_pairs: ?usize) void {
        const Listener = struct {
            scene: *TraceScene,

            pub fn counts(listener: @This(), id: InstanceId, metres: f32) void {
                const scene = listener.scene;
                const instance = &scene.instances.items[id];
                const throws = glow_share.share(metres);
                if (!instance.isBuilt() or throws == instance.throws) return;
                // What it threw is gone, or what it throws is new.
                const most = @max(throws, instance.throws);
                const flares = most - @min(throws, instance.throws) > flare_part * most;
                const seen = instance.place == .still or instance.place == .loose;
                if (seen and throws < instance.throws) scene.noteChange(instance, false, flares);
                const more = throws > instance.throws;
                instance.throws = throws;
                if (seen and more) scene.noteChange(instance, false, flares);
                scene.refresh(id);
            }
        };
        self.glows.renew(Listener{ .scene = self }, most_pairs);
    }

    /// Take an instance out of the still tree: its leaf leads nowhere now.
    fn detach(self: *TraceScene, instance: *Instance) void {
        const node = instance.child / trace_bvh.width;
        self.still.nodes[node].children[instance.child % trace_bvh.width] = trace_bvh.no_child;
        const none = self.emptied[0] == self.emptied[1];
        self.emptied = .{ if (none) node else @min(self.emptied[0], node), @max(self.emptied[1], node + 1) };
        self.still.count -= 1;
    }

    /// Send what left the still tree in one piece. A write for each would be a buffer
    /// for each, and a hundred thousand of those in a frame are more than Metal takes.
    fn sendEmptied(self: *TraceScene) void {
        const first, const end = self.emptied;
        self.emptied = .{ 0, 0 };
        if (first == end) return;
        if (self.still.at) |at| self.pool.write(at + first * trace_mesh.node_words, @ptrCast(self.still.nodes[first..end]));
    }

    fn dropLoose(self: *TraceScene, id: InstanceId) void {
        const index = std.mem.indexOfScalar(InstanceId, self.loose.items, id).?;
        _ = self.loose.swapRemove(index);
        self.moving_stale = true;
    }

    /// Put an instance in the moving tree, or nowhere when it has no size. `sudden` as in
    /// `Change`.
    fn loosen(self: *TraceScene, id: InstanceId, sudden: bool) void {
        const instance = &self.instances.items[id];
        if (!self.hasRoom(id) or !self.settle(id)) {
            instance.place = .absent;
            return;
        }
        self.loose.appendAssumeCapacity(id);
        instance.place = .loose;
        self.moving_stale = true;
        self.noteChange(instance, !instance.moves, sudden);
        self.refresh(id);
    }

    /// Write an instance's record again, and send it with the next `commit`.
    fn refresh(self: *TraceScene, id: InstanceId) void {
        const instance = &self.instances.items[id];
        self.records.items[id] = recordOf(instance);
        if (!instance.listed and instance.isAsked(self.clock)) {
            instance.listed = true;
            self.glowing.appendAssumeCapacity(id);
        }
        self.send(id);
    }

    fn send(self: *TraceScene, id: InstanceId) void {
        const instance = &self.instances.items[id];
        if (instance.unsent) return;
        instance.unsent = true;
        self.dirty.appendAssumeCapacity(id);
    }

    /// The things that glow as a place asks them, and in the record of each which of them it is, counted from one.
    fn listGlows(self: *TraceScene) void {
        var index: usize = 0;
        while (index < self.glowing.items.len) {
            const id = self.glowing.items[index];
            const instance = &self.instances.items[id];
            if (!self.options.alone and instance.brightness() > least_glow) instance.glowed_at = self.clock;
            if (instance.isAsked(self.clock)) {
                index += 1;
                continue;
            }
            instance.listed = false;
            _ = self.glowing.swapRemove(index);
            self.tellNumber(id, 0);
        }
        // By where they are: which one a place asks goes by its number, and a still picture is the same whatever came and went
        // before it.
        const ids = self.glowing.items;
        const instances: []const Instance = self.instances.items;
        if (!std.sort.isSorted(InstanceId, ids, instances, stoodBefore)) std.sort.pdq(InstanceId, ids, instances, stoodBefore);
        self.glow_entries.clearRetainingCapacity();
        for (ids, 1..) |id, told| {
            self.tellNumber(id, @intCast(told));
            self.glow_entries.appendAssumeCapacity(Glow.of(id, &instances[id], self.clock));
        }
    }

    fn tellNumber(self: *TraceScene, id: InstanceId, told: u32) void {
        if (!self.instances.items[id].isBuilt() or self.records.items[id][7][3] == told) return;
        self.records.items[id][7][3] = told;
        self.send(id);
    }

    fn stoodBefore(instances: []const Instance, one: InstanceId, other: InstanceId) bool {
        const first = &instances[one];
        const second = &instances[other];
        for (first.box.min ++ first.box.max, second.box.min ++ second.box.max) |here, there| if (here != there) return here < there;
        return first.brightness() < second.brightness();
    }

    // ─── Lights ───────────────────────────────────────────────────────────────

    /// The lights of this frame, from the next `commit` on.
    pub fn setLights(self: *TraceScene, lights: []const light_mod.GpuLight) Allocator.Error!void {
        try self.lights.ensureTotalCapacity(self.allocator, lights.len);
        self.lights.clearRetainingCapacity();
        for (lights) |light| if (light.dir_w < 0.5) self.lights.appendAssumeCapacity(light);
        self.sun_count = @intCast(@min(self.lights.items.len, most_lights));
        for (lights) |light| if (!(light.dir_w < 0.5)) self.lights.appendAssumeCapacity(light);
        self.lights.shrinkRetainingCapacity(@min(self.lights.items.len, most_lights));
    }

    // ─── The frame ────────────────────────────────────────────────────────────

    /// Meshes asked for and not yet built.
    pub fn building(self: *TraceScene) usize {
        const loader = self.loader orelse return 0;
        return loader.outstanding();
    }

    /// Whether rays meet everything there is: no mesh and no tree is still on its way.
    pub fn whole(self: *TraceScene) bool {
        return self.building() == 0 and self.still_job == null and !self.unbuilt;
    }

    /// How many instances there are.
    pub fn instanceCount(self: *const TraceScene) usize {
        return self.instances.items.len - self.free.items.len - self.beyond.items.len;
    }

    /// Whether most of what stood still at the last commit is other things now, or
    /// stands elsewhere. Somebody who runs, joint by joint, says nothing about that.
    pub fn isAnother(self: *const TraceScene) bool {
        return self.turnover * 2 > self.instanceCount() -| self.wandered;
    }

    /// What moved lately has only been taken along to somewhere else, and stands
    /// there as it did before: a game may shift its whole world by itself.
    pub fn standStill(self: *TraceScene) void {
        for (self.waiting.items) |id| self.instances.items[id].moves = false;
        for (self.loose.items) |id| {
            const instance = &self.instances.items[id];
            if (!instance.moves or instance.roams) continue;
            instance.moves = false;
            self.refresh(id);
        }
    }

    /// The world is another one, whose things have the numbers of the last one's:
    /// none of them moved there, each stands where it was put.
    pub fn standAnew(self: *TraceScene) void {
        self.warned_crowded = false;
        for ([_][]const InstanceId{ self.waiting.items, self.loose.items }) |ids| {
            for (ids) |id| {
                self.instances.items[id].fresh = true;
                self.instances.items[id].roams = false;
            }
        }
        self.standStill();
    }

    /// Wait for everything that is being built, or for what is done in about
    /// `limit_ms`.
    pub fn finishBuilding(self: *TraceScene, limit_ms: ?i64) void {
        const loader = self.loader orelse return;
        const io = blocking_io.io();
        const began = std.Io.Timestamp.now(io, .awake);
        self.finishStill();
        var meshes = self.meshes.valueIterator();
        while (meshes.next()) |entry| {
            const mesh = entry.*;
            if (mesh.at != null or mesh.empty) continue;
            if (limit_ms) |most| if (began.untilNow(io, .awake).toMilliseconds() >= most) return;
            loader.claim(&mesh.job, io);
            if (mesh.built == null) mesh.build();
            self.land(mesh);
        }
    }

    /// Wait for the still tree that is being made, and use it.
    fn finishStill(self: *TraceScene) void {
        const job = self.still_job orelse return;
        self.loader.?.claim(&job.job, blocking_io.io());
        self.still_job = null;
        self.installStill(job);
        job.destroy();
    }

    /// Bring the GPU up to date with everything said since the last one. What
    /// is in `changes` afterwards is the caller's to read and clear. One that fails
    /// for want of memory is made good by the next.
    pub fn commit(self: *TraceScene) Allocator.Error!void {
        try self.commitWith(if (self.goesOn()) glow_pairs else null);
    }

    fn commitWith(self: *TraceScene, most_pairs: ?usize) Allocator.Error!void {
        self.commits += 1;
        self.clock +%= self.passes;
        self.turnover = 0;
        self.wandered = 0;
        self.slack = 0;
        self.pool.may_grow = trace_pass.asksAgain(self.commits, self.pool.lost);
        self.buildAgain();
        if (self.goesOn()) self.takeBuilt() else self.finishBuilding(null);
        if (self.commits % 16 == 0) self.dropUnused(keep_commits);
        self.findRoom();
        self.standUp();
        self.sayCrowded();
        self.renewGlows(most_pairs);
        self.comeToRest();
        self.placeStill();
        if (self.moving_stale) try self.placeMoving();
        self.upload();
    }

    /// `commit` for a still picture, which has everything in it: a tree that goes
    /// off the frame is waited for.
    pub fn commitWhole(self: *TraceScene) Allocator.Error!void {
        try self.commitWith(null);
        if (self.still_job == null) return;
        self.finishStill();
        try self.commit();
    }

    fn takeBuilt(self: *TraceScene) void {
        const loader = self.loader orelse return;
        while (loader.takeDone()) |job| {
            if (self.still_job) |still| if (job == &still.job) {
                self.still_job = null;
                self.installStill(still);
                still.destroy();
                continue;
            };
            const mesh: *Mesh = @alignCast(@fieldParentPtr("job", job));
            self.land(mesh);
        }
    }

    /// Give a place to what waited for its mesh and has it now.
    fn standUp(self: *TraceScene) void {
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
            self.loosen(id, true);
        }
        self.waiting.shrinkRetainingCapacity(kept);
    }

    /// Whether an instance of the moving tree belongs in the still one.
    fn rests(self: *const TraceScene, instance: *const Instance) bool {
        return !self.goesOn() or instance.fresh or (instance.moved + rest_commits <= self.commits and !instance.goes);
    }

    /// Of what has stood long enough, rays no longer hear that it moves. Of somebody who walked there they go on
    /// hearing it: were they a wall as soon as they stand, the probes beside them would lose sight of what they light,
    /// and those farther off would light it more than when nobody is there.
    fn comeToRest(self: *TraceScene) void {
        for (self.loose.items) |id| {
            const instance = &self.instances.items[id];
            if (instance.goes and self.clock -% instance.left_at >= stays_after) {
                instance.goes = false;
                if (instance.moves) self.refresh(id);
            }
            if (!instance.moves or instance.roams or instance.moved + stop_commits > self.commits) continue;
            if (instance.isBody()) {
                instance.roams = true;
                continue;
            }
            instance.moves = false;
            self.noteChange(instance, true, false);
            if (!self.changed_all) self.changes.items[self.changes.items.len - 1].stops = instance.slid;
            self.refresh(id);
        }
    }

    /// Make the still tree again when enough stands still beside it.
    fn placeStill(self: *TraceScene) void {
        if (self.still_job != null or self.loose.items.len == 0) return;
        if (self.still_refused) |refused| if (refused + rest_commits > self.commits) return;
        var rested: usize = 0;
        for (self.loose.items) |id| rested += @intFromBool(self.rests(&self.instances.items[id]));
        const few = rested < fewest_to_settle or rested * 16 < self.still.count;
        if (rested == 0 or (few and self.goesOn() and self.still.count > 0)) return;

        const total = self.still.count + rested;
        const job = StillJob.create(self.allocator, total) catch {
            self.still_refused = self.commits;
            return;
        };
        var count: usize = 0;
        for (self.instances.items, 0..) |*instance, id| {
            if (instance.place != .still and !(instance.place == .loose and self.rests(instance))) continue;
            job.ids[count] = @intCast(id);
            job.boxes[count] = instance.box;
            job.moved[count] = instance.moved;
            count += 1;
        }
        std.debug.assert(count == total);
        if (self.goesOn() and total > self.options.still_at_once) if (self.builder()) |loader| {
            self.still_job = job;
            loader.submit(&job.job);
            // Nobody waits for a tree that may not come this time either.
            if (self.still_refused == null) self.sendToJoin();
            return;
        };
        job.build();
        self.installStill(job);
        job.destroy();
    }

    /// While the still tree is made, what is new to the world waits for it: the
    /// moving tree is made every frame, and thousands would make it slow. As many as
    /// gather in play stay where rays meet them, or ground would be gone meanwhile.
    fn sendToJoin(self: *TraceScene) void {
        if (self.loose.items.len <= @max(self.options.still_at_once, self.still.count / 8)) return;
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

    /// Make the tree of `job` the still tree: `job.ids` are its boxes' instances. One
    /// that moved or went after the boxes were taken is not in it. Without the memory
    /// or the room for it the old tree stays, and what waited goes loose.
    fn installStill(self: *TraceScene, job: *StillJob) void {
        const placed = if (job.tree) |*tree| self.makeRoom(&self.still, tree.nodes.len) else false;
        self.still_refused = if (placed) null else self.commits;
        // What the old tree held and the new one doesn't goes loose, and so does
        // what waited for the new one.
        for (self.instances.items) |*instance| {
            if (instance.place == .joining) self.noteChange(instance, true, true);
            if (instance.place == .joining or (placed and instance.place == .still)) instance.place = .loose;
        }
        if (placed) self.fillStill(job);
        self.loose.clearRetainingCapacity();
        for (self.instances.items, 0..) |*instance, id| {
            if (instance.place == .loose) self.loose.appendAssumeCapacity(@intCast(id));
        }
        self.moving_stale = true;
    }

    fn fillStill(self: *TraceScene, job: *StillJob) void {
        const tree = &job.tree.?;
        self.allocator.free(self.still.nodes);
        self.still.nodes = tree.nodes;
        tree.nodes = &.{};
        self.still.count = 0;
        const base = self.still.at.? / trace_mesh.node_words;
        for (self.still.nodes, 0..) |*node, index| {
            for (&node.children, 0..) |*child, slot| {
                if (child.* == trace_bvh.no_child) continue;
                const leaf = trace_bvh.Leaf.of(child.*) orelse {
                    child.* += base;
                    continue;
                };
                const number = tree.order[leaf.first];
                const id = job.ids[number];
                const instance = &self.instances.items[id];
                const same = instance.place == .loose and instance.moved == job.moved[number];
                child.* = if (same) trace_bvh.leaf_bit | id else trace_bvh.no_child;
                if (!same) continue;
                instance.place = .still;
                instance.child = @intCast(index * trace_bvh.width + slot);
                self.still.count += 1;
            }
        }
        self.pool.write(self.still.at.?, @ptrCast(self.still.nodes));
        self.emptied = .{ 0, 0 };
        self.still_version += 1;
    }

    /// Lead rays to what is loose. What fails is tried again at the next `commit`.
    fn placeMoving(self: *TraceScene) Allocator.Error!void {
        self.moving.count = 0;
        if (self.loose.items.len == 0) {
            self.moving_stale = false;
            return;
        }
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
        const nodes = try self.allocator.dupe(trace_bvh.Node, tree.nodes);
        defer self.allocator.free(nodes);
        const chances = self.pool.chances;
        if (!self.makeRoom(&self.moving, nodes.len)) {
            if (chances == self.pool.chances) self.sayFull();
            return;
        }
        const base = self.moving.at.? / trace_mesh.node_words;
        for (nodes) |*node| {
            for (&node.children) |*child| {
                if (child.* == trace_bvh.no_child) continue;
                child.* = if (trace_bvh.Leaf.of(child.*)) |leaf| trace_bvh.leaf_bit | self.loose.items[tree.order[leaf.first]] else child.* + base;
            }
        }
        self.pool.write(self.moving.at.?, @ptrCast(nodes));
        self.moving.count = @intCast(tree.order.len);
        self.moving_stale = false;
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

    /// Room in the pool for `nodes` of a tree. False when there is none, and then the
    /// tree has the room it had.
    fn makeRoom(self: *TraceScene, tree: *TopTree, nodes: usize) bool {
        if (tree.at != null and nodes <= tree.room) return true;
        const room: u32 = @intCast(nodes + nodes / 2 + 16);
        const at = self.pool.take(self.allocator, room * trace_mesh.node_words, self.pool.most) catch null orelse return false;
        if (tree.at) |old| self.pool.release(self.allocator, .{ .at = old, .len = tree.room * trace_mesh.node_words });
        tree.at = at;
        tree.room = room;
        return true;
    }

    /// Free the meshes nobody has asked for or used in the last `keep` commits, but
    /// for those that are being built.
    fn dropUnused(self: *TraceScene, keep: u64) void {
        while (true) {
            var stale: [32]*Mesh = undefined;
            var count: usize = 0;
            var meshes = self.meshes.valueIterator();
            while (meshes.next()) |entry| {
                const mesh = entry.*;
                if (mesh.users > 0 or mesh.sent or mesh.seen + keep >= self.commits) continue;
                stale[count] = mesh;
                count += 1;
                if (count == stale.len) break;
            }
            for (stale[0..count]) |mesh| self.dropMesh(mesh);
            if (count < stale.len) return;
        }
    }

    fn upload(self: *TraceScene) void {
        self.sendEmptied();
        const instances: u32 = @intCast(@min(self.records.items.len, self.options.most));
        const lights: u32 = @intCast(self.lights.items.len);
        self.listGlows();
        const glows: u32 = @intCast(self.glow_entries.items.len);
        if (self.world_buffer == null or instances > self.world_room or lights > self.light_room or glows > self.glow_room) {
            dropBuffer(self.world_buffer);
            self.world_room = roomFor(instances, 256, most_instances);
            self.light_room = roomFor(lights, 16, most_lights);
            self.glow_room = roomFor(glows, 16, most_instances);
            self.world_buffer = wgpu.wgpuDeviceCreateBuffer(self.device, &.{
                .nextInChain = null,
                .label = text("trace_world"),
                .usage = wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst,
                .size = (self.glowsAt() + @as(u64, self.glow_room) * glow_words) * trace_pool.word_bytes,
                .mappedAtCreation = 0,
            });
            self.world_generation +%= 1;
            self.writeRecords(0, instances);
        } else {
            self.uploadDirty();
        }
        for (self.dirty.items) |id| self.instances.items[id].unsent = false;
        self.dirty.clearRetainingCapacity();
        if (lights > 0) {
            const bytes = std.mem.sliceAsBytes(self.lights.items);
            wgpu.wgpuQueueWriteBuffer(self.queue, self.world_buffer.?, self.lightsAt() * trace_pool.word_bytes, bytes.ptr, bytes.len);
        }
        if (glows > 0) {
            const bytes = std.mem.sliceAsBytes(self.glow_entries.items);
            wgpu.wgpuQueueWriteBuffer(self.queue, self.world_buffer.?, self.glowsAt() * trace_pool.word_bytes, bytes.ptr, bytes.len);
        }
        self.tiles.bake();
        const frame: Frame = .{
            .still_root = self.still.root(),
            .moving_root = self.moving.root(),
            .lights_at = @intCast(self.lightsAt()),
            .light_count = lights,
            .tile_size = self.tiles.size,
            .tiles_across = self.tiles.across(),
            .sun_count = self.sun_count,
            .glows_at = @intCast(self.glowsAt()),
            .glow_count = glows,
        };
        if (!self.frame_known or !std.meta.eql(frame, self.frame)) {
            wgpu.wgpuQueueWriteBuffer(self.queue, self.frame_buffer, 0, std.mem.asBytes(&frame), @sizeOf(Frame));
            self.frame = frame;
            self.frame_known = true;
        }
    }

    /// Room for half as many more, so that it isn't made anew for each that comes.
    pub fn roomFor(count: u32, least: u32, most: u32) u32 {
        return @min(@max(count + count / 2, least), most);
    }

    fn lightsAt(self: *const TraceScene) u64 {
        return @as(u64, self.world_room) * instance_words;
    }

    fn glowsAt(self: *const TraceScene) u64 {
        return self.lightsAt() + @as(u64, self.light_room) * light_words;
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
            const at = (try self.pool.take(self.allocator, trace_mesh.node_words, self.pool.most)).?;
            self.pool.release(self.allocator, .{ .at = at, .len = trace_mesh.node_words });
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

/// Where `matrix` puts what is at the middle of a mesh's own axes.
fn placeOf(matrix: Mat) [3]f32 {
    const at: [4]f32 = matrix[3];
    return at[0..3].*;
}

fn shiftPlace(place: *[3]f32, by: [3]f64) void {
    for (place, by) |*lane, metres| lane.* = @floatCast(@as(f64, lane.*) + metres);
}

/// Whether both are the same place, give or take `slack` metres, turned the same way.
fn standsAs(first: Mat, second: Mat, slack: f32) bool {
    if (!std.mem.eql(u8, std.mem.asBytes(first[0..3]), std.mem.asBytes(second[0..3]))) return false;
    const apart: [4]f32 = @abs(first[3] - second[3]);
    return apart[0] <= slack and apart[1] <= slack and apart[2] <= slack;
}

/// Words of the pool a mesh takes, rounded up so that a node can begin after it.
fn lengthOf(built: *const trace_mesh.TraceMesh) u32 {
    return @intCast(std.mem.alignForward(usize, built.words.len, trace_mesh.node_words));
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
    if (surface.ball) flags |= flag_ball;
    if (mesh.closed) flags |= flag_closed;
    if (instance.moves) flags |= flag_moves;
    // What is no body is no wall either until it stands: a door that swings around its hinge.
    if (instance.moves and (instance.goes or !instance.isBody())) flags |= flag_goes;
    const sides = @as(@Vector(3, f32), instance.box.max) - @as(@Vector(3, f32), instance.box.min);
    if (instance.brightness() > 0 and @reduce(.Max, sides) <= most_glass) flags |= flag_small_glow;
    // What an unlit surface shows is its colour, so that is its glow as well.
    const shows: @Vector(3, f32) = @splat(if (surface.unlit) instance.throws else 1);
    const base: [3]f32 = @as(@Vector(3, f32), surface.base) * shows;
    const glow: [3]f32 = @as(@Vector(3, f32), surface.glow) * @as(@Vector(3, f32), @splat(instance.throws));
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
        .{ @bitCast(base[0]), @bitCast(base[1]), @bitCast(base[2]), halves(surface.metallic, surface.roughness) },
        .{ @bitCast(glow[0]), @bitCast(glow[1]), @bitCast(glow[2]), halves(surface.alpha, surface.cutoff) },
        @bitCast(uv),
        .{ surface.base_tile | surface.glow_tile << 16, surface.numbers_tile | surface.normal_tile << 16, @bitCast(surface.normal_scale), 0 },
    };
}

test {
    _ = @import("trace_scene_tests.zig");
}
