//! **The draws kept from one frame to the next** (docs/RENDERING.md → "Kept
//! draws"): every plain draw of a `MeshRenderer` as one row of flat arrays —
//! its instance as the GPU reads it, its box, its batch. A row is made by the
//! code that collects a draw (`gpu/world_kept.zig` runs it and records what it
//! would have drawn) and made again when something it was made from changed.
//! A frame then
//!
//! 1. looks at every box, eight at a time, on the job pool when there are many
//!    (`look`): in view, wanted for its shadow alone, or neither, and how far
//!    from the camera;
//! 2. picks what is seen, in the world's order (`pick`), together with what the
//!    frame collected anew (`pickFresh`): a skinned mesh has rows of its own
//!    elsewhere, but a mesh that flashes, a terrain or a particle's cube is
//!    batched with these;
//! 3. puts the picks in the order they are drawn in (`arrange`): the batch with
//!    the nearest member first, near to far inside it, and at one depth the
//!    world's order.
//!
//! The answer is the one `world_instances.flushOpaque` gives for the same
//! world, batch for batch and instance for instance, so a frame drawn from it
//! is the same picture (`kept_draws_render_tests.zig` flies a camera through
//! both).
//!
//! No GPU here: a row's buffers and groups are handles it carries along.
const std = @import("std");
const builtin = @import("builtin");
const math = @import("../math/vec.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const caster_changes = @import("caster_changes.zig");
const air_moves = @import("air_moves.zig");
const shadow_casters = @import("shadow_casters.zig");
const culling = @import("culling.zig");
const occlusion = @import("occlusion.zig");
const forward = @import("forward_pipeline.zig");
const gpu_types = @import("gpu_types.zig");
const layered_pipeline = @import("layered_pipeline.zig");
const surface_pipeline = @import("surface_pipeline.zig");
const world_surface = @import("world_surface.zig");
const world_textures = @import("world_textures.zig");
const texture_mod = @import("../assets/texture.zig");
const AssetCache = @import("../assets/cache.zig").AssetCache;
const decal_cover = @import("decal_cover.zig");
const detail_choice = @import("detail_choice.zig");
const crowd_draw = @import("crowd_draw.zig");
const depth_pyramid = @import("depth_pyramid.zig");
const lod_mod = @import("../components/lod.zig");
const jobs = @import("../util/jobs.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Allocator = std.mem.Allocator;
const Mat = math.Mat;
const DrawCommand = forward.DrawCommand;
const InstanceData = gpu_types.InstanceData;
const StyleParams = gpu_types.StyleParams;
const LayerParams = layered_pipeline.LayerParams;
const SurfaceParams = surface_pipeline.SurfaceParams;
const WearParams = surface_pipeline.WearParams;
const Vec4 = @Vector(4, f32);

/// The index of no row, no batch and no draw.
pub const none: u32 = std.math.maxInt(u32);
/// Set on a pick that is one of the frame's own draws (`pickFresh`) and not a row.
pub const fresh_bit: u32 = 1 << 31;
/// Set on a pick that others may hide behind (`Seen.large`), until
/// `gpu/world_hiding.zig` has chosen among them.
pub const large_bit: u32 = 1 << 30;

/// Boxes looked at at once.
const lane_count = 8;
const Lanes = @Vector(lane_count, f32);
const Mask = @Vector(lane_count, bool);
/// Rows one partition of the job pool looks at, and from how many rows on the
/// pool is worth waking: below, one thread is done before the others are up.
const rows_per_job = 4096;
const rows_for_pool = 16384;

/// Everything two draws must share to be one instanced call, as plain words
/// (`world_instances.PendingOpaque.batchKey` makes them).
pub const BatchKey = [11]usize;

pub const Flags = packed struct(u16) {
    /// A draw is in this row.
    used: bool = false,
    /// The shadow passes draw it.
    casts: bool = false,
    /// It has a box: it can be out of view.
    bounded: bool = false,
    /// Drawn after the opaque meshes, sorted with their like every frame.
    blended: bool = false,
    toon: bool = false,
    /// It may leave pixels of its triangles undrawn.
    holes: bool = false,
    /// It is glass: the frame needs the picture behind it.
    glass: bool = false,
    /// It has detail levels (`Levelled`).
    levelled: bool = false,
    /// Two of its levels are drawn this frame, one fading into the other.
    fading: bool = false,
    /// What it wears depends on how large it stands: moved, it is made again.
    by_scale: bool = false,
    /// What it wears depends on where it stands, however little it moves.
    by_place: bool = false,
    /// It was written since the last frame with motion vectors, and may have moved.
    moved: bool = false,
    /// The GPU's copy of its instance is older than this one.
    stale: bool = false,
    /// Whatever is behind its triangles is hidden (`depth_pyramid.isOccluder`).
    solid: bool = false,
    /// It was hidden itself when the GPU was last asked: nothing to hide behind.
    behind: bool = false,
    /// It was in the picture when it last said which levels of its textures it
    /// needs (`world_textures.askRow`).
    sighted: bool = false,
};

/// What `look` says of a row.
pub const Seen = packed struct(u8) {
    /// In the picture.
    drawn: bool = false,
    /// Out of it, but its shadow can land in it.
    shadow: bool = false,
    /// In the view, behind an `Occluder`.
    hidden: bool = false,
    /// In the picture, solid, and large enough there to hide something.
    large: bool = false,
    /// Inside `View.near`.
    near: bool = false,
    /// In the picture, where `View.cover` is.
    under: bool = false,
    _: u2 = 0,
};

/// What the depth of a mesh's far side is made of: the world matrix by column
/// (each axis's part of it, then the origin's) and the mesh's own box.
pub const Far = struct {
    columns: [3]Vec4,
    min: Vec4,
    max: Vec4,

    fn of(bounds: ?culling.Box, model: Mat) Far {
        const box = bounds orelse culling.Box{ .min = .{ 0, 0, 0 }, .max = .{ 0, 0, 0 } };
        const rows = [4][4]f32{ model[0], model[1], model[2], model[3] };
        var out: Far = undefined;
        for (&out.columns, 0..) |*column, axis| column.* = .{ rows[0][axis], rows[1][axis], rows[2][axis], rows[3][axis] };
        out.min = .{ box.min[0], box.min[1], box.min[2], 0 };
        out.max = .{ box.max[0], box.max[1], box.max[2], 0 };
        return out;
    }

    /// `world_instances.farDepth`, its sums in the same order: the same number,
    /// bit for bit.
    fn depth(self: *const Far, row: [4]f32, bounded: bool) f32 {
        const along = self.columns[0] * @as(Vec4, @splat(row[0])) + self.columns[1] * @as(Vec4, @splat(row[1])) + self.columns[2] * @as(Vec4, @splat(row[2]));
        var out = along[3] + row[3];
        if (bounded) {
            const reach = @max(along * self.min, along * self.max);
            out += reach[0];
            out += reach[1];
            out += reach[2];
        }
        return out;
    }
};

/// What a draw's instance names by number: a style, or the numbers of its
/// layers, or those of its surface's parts and of what lies on it.
pub const Wears = union(enum) {
    plain,
    style: StyleParams,
    layers: LayerParams,
    surface: world_surface.Numbers,
};

/// The entry a row holds of the table it names.
const Surface = union(enum) {
    plain,
    /// An entry of `styles`.
    style: u32,
    /// An entry of `layers`.
    layers: u32,
    surface: Parts,

    /// An entry of `surfaces`, and the one of `wears` that names, or `none`.
    const Parts = struct { params: u32, wear: u32 };
};

/// What only making or moving a row reads.
const Making = struct {
    /// The mesh's box in its own frame.
    bounds: ?culling.Box,
    /// The glTF node's transform between the mesh and the entity; the loaded
    /// model's own, so good until the assets change.
    local: ?*const Mat,
    surface: Surface,
    /// Which primitive of the entity's model.
    primitive: u32,
    receives: bool,
    /// It takes no decal, and that or its depth is a decal's to know.
    refuses: bool,
    choosy: bool,
    second_uv: u4,
    need: world_textures.Need,
    turned_away: u7,
};

const Row = struct {
    min_x: f32,
    min_y: f32,
    min_z: f32,
    max_x: f32,
    max_y: f32,
    max_z: f32,
    far: Far,
    /// The lowest point a shadow can land on (`lowestOf`).
    lowest: f32,
    /// How rough it is (`smoothOf`).
    smooth: f32,
    flags: Flags,
    batch: u32,
    triangles: u32,
    /// The entity's next row, or `none`.
    next: u32,
    entity: Entity,
    seen: Seen,
    /// It has said since its turn how much it covers (`world_textures.askUnsaid`).
    spoke: bool,
    step: u8,
    instance: InstanceData,
    making: Making,
};
const Rows = std.MultiArrayList(Row);

/// One draw as `gpu/world_kept.zig` records it.
pub const Recorded = struct {
    draw: DrawCommand,
    /// `flags.w` is set here, from `wears`.
    instance: InstanceData,
    /// Where it stands: `local` after the entity's own matrix.
    model: Mat,
    local: ?*const Mat = null,
    bounds: ?culling.Box,
    triangles: u32,
    wears: Wears = .plain,
    by_scale: bool = false,
    by_place: bool = false,
    receives: bool = true,
    refuses: bool = false,
    second_uv: u4 = 0,
    turned_away: u7 = 0,
    primitive: u32 = 0,
    /// Its detail levels, finest first, when the distance chooses among them.
    levels: []const forward.MeshLevel = &.{},
    pictures: Pictures = .{},
    need: world_textures.Need = .{},
};

/// The pictures of a batch: to ask for the levels it shows, and to find the
/// group they are in again once one of them has others (`renewPictures`).
pub const Pictures = struct {
    maps: texture_mod.MaterialMaps = .{},
    filter: texture_mod.Filter = .linear,
    /// Where what lies on it is painted.
    mask: ?*const texture_mod.Texture = null,
    /// What a mesh that can leave its own box is asked in.
    box: ?culling.Box = null,
    /// Some of them have levels that come and go.
    streamed: bool = false,
    /// `changes` as the batch's draw has them, and whether that is so since the
    /// last `renewPictures`.
    known: u32 = 0,
    renewed: bool = false,

    /// How often one of them was replaced by one of other levels.
    fn changes(self: *const Pictures) u32 {
        var sum: u32 = 0;
        for (self.maps.slots() ++ .{self.mask}) |slot| {
            const picture = slot orelse continue;
            if (picture.stream) |stream| sum +%= stream.changed;
        }
        return sum;
    }
};

/// What the table knows of an entity.
pub const State = struct {
    first: u32 = none,
    /// Its place in `watches`, or `none`.
    watch: u32 = none,
    kind: enum(u8) {
        /// No `MeshRenderer`, or never looked at.
        absent,
        /// `first` and the rows after it are all it draws.
        kept,
        /// Collected anew every frame: something about it changes by itself.
        loose,
    } = .absent,
    /// It was flashing when it was last looked at.
    flashing: bool = false,
    /// How far up its lamp was then (`world_lighting.nightLevel`).
    glow: f32 = 1,
    /// It had an animator, layers or a bent limb then.
    animated: bool = false,
    /// Styles it could need this frame (`style_room`).
    styles: u8 = 0,
    /// The camera's fade was on it: the frame drew it itself.
    faded: bool = false,
    /// It may draw a shader of a person's own.
    custom: bool = false,
    /// Its `MeshRenderer` says it is to be seen.
    visible: bool = false,
    /// Waiting in `touched`: what to do with it.
    touched: Touch = .no,

    const Touch = enum(u8) { no, move, make };
};

const Batch = struct {
    draw: DrawCommand,
    /// The reflection probe its rows stand in.
    probe: ?Entity,
    rows: u32,
    key: BatchKey,
    /// Holds the mesh of every row there was, in its own frame.
    bounds: ?culling.Box,
    pictures: Pictures,
    /// Another number for every batch there ever was: its place is handed out again.
    serial: u32,
};

/// A `Lod`'s distances, looked at every frame.
const Watch = struct {
    entity: Entity,
    origin: math.Vec,
    steps: lod_mod.Steps,
    level: lod_mod.Level,
};

/// A row with detail levels, looked at every frame (`gpu/world_detail.zig`).
const Levelled = struct {
    row: u32,
    key: detail_choice.Key,
    errors: [forward.most_levels]f32,
    /// The full mesh's batch and triangles, then each level's.
    batches: [forward.most_levels + 1]u32,
    triangles: [forward.most_levels + 1]u32,
    count: u8,
    place: Place,
    state: detail_choice.State,
    /// What this frame draws.
    shown: detail_choice.Shown,

    /// What a level's error is judged by (`world_detail.partsOf`).
    pub const Place = struct { center: [3]f32, radius: f32, scale: f32 };

    fn errorsOf(self: *const Levelled) []const f32 {
        return self.errors[0..self.count];
    }
};

/// One draw of this frame's picture, in the order it is to appear in.
pub const Pick = extern struct {
    /// A row, or with `fresh_bit` one of the frame's own draws.
    id: u32,
    /// Its place in `shown` and its depth step, `shown << 8 | step`.
    key: u32,
};

/// One instanced draw of this frame.
pub const Shown = struct {
    draw: DrawCommand,
    /// The depth step of its nearest member.
    nearest: u8 = std.math.maxInt(u8),
    /// The least rough of its lit members (`forward.DrawCommand.smoothest`).
    smoothest: f32 = std.math.inf(f32),
    /// Holds the mesh of every member, in its own frame; null when one has no
    /// box, and may be anywhere.
    bounds: ?culling.Box,
};

/// The frame's picks in drawing order, and where each instanced draw's are.
pub const Arranged = struct {
    ids: []u32,
    runs: []const Run,

    pub const Run = struct { shown: u32, count: u32 };
};

/// What the frame is seen through.
pub const View = struct {
    /// Null: nothing is culled.
    frustum: ?culling.Frustum,
    reach: culling.ShadowReach = .{},
    /// `WorldRenderer.view_depth`.
    depth: [4]f32,
    /// The frame's `Occluder`s, when it has any.
    occluders: ?*const occlusion.Buffer = null,
    /// How many metres a mesh must reach from its middle, one metre away, to be
    /// large in the picture (`Seen.large`); null asks of none.
    large: ?f32 = null,
    /// Say which rows reach into it (`Seen.near`).
    near: ?culling.Sphere = null,
    /// Say which rows are where it covers the picture (`Seen.under`), and what
    /// takes the world there.
    cover: ?*const decal_cover.Cover = null,
    to_clip: Mat = undefined,
};

/// The distinct values the rows name by number, each with how many rows name
/// it. A value keeps its number while a row does.
fn Held(comptime T: type) type {
    return struct {
        const Self = @This();
        const Bytes = [@sizeOf(T)]u8;

        /// With the values nobody names any more still in their places.
        items: std.ArrayList(T) = .empty,
        rows: std.ArrayList(u32) = .empty,
        places: std.AutoHashMapUnmanaged(Bytes, u32) = .empty,
        free: std.ArrayList(u32) = .empty,

        fn deinit(self: *Self, allocator: Allocator) void {
            self.items.deinit(allocator);
            self.rows.deinit(allocator);
            self.places.deinit(allocator);
            self.free.deinit(allocator);
        }

        fn clear(self: *Self) void {
            self.items.clearRetainingCapacity();
            self.rows.clearRetainingCapacity();
            self.places.clearRetainingCapacity();
            self.free.clearRetainingCapacity();
        }

        pub fn hold(self: *Self, allocator: Allocator, value: T) Allocator.Error!u32 {
            const slot = try self.places.getOrPut(allocator, std.mem.toBytes(value));
            if (slot.found_existing) {
                self.rows.items[slot.value_ptr.*] += 1;
                return slot.value_ptr.*;
            }
            errdefer _ = self.places.remove(std.mem.toBytes(value));
            const place = self.free.pop() orelse blk: {
                try self.free.ensureTotalCapacity(allocator, self.items.items.len + 1);
                try self.rows.ensureUnusedCapacity(allocator, 1);
                _ = try self.items.addOne(allocator);
                self.rows.appendAssumeCapacity(0);
                break :blk @as(u32, @intCast(self.items.items.len - 1));
            };
            self.items.items[place] = value;
            self.rows.items[place] = 1;
            slot.value_ptr.* = place;
            return place;
        }

        fn drop(self: *Self, place: u32) void {
            self.rows.items[place] -= 1;
            if (self.rows.items[place] > 0) return;
            _ = self.places.remove(std.mem.toBytes(self.items.items[place]));
            self.free.appendAssumeCapacity(place);
        }
    };
}

/// How rough a surface is for the reflections: infinitely when it is not lit.
pub fn smoothOf(instance: *const InstanceData) f32 {
    return if (instance.flags[1] > 0.5) std.math.inf(f32) else instance.normal_c1[3];
}

/// The lowest point of a mesh a shadow can land on (`WorldRenderer.noteReceiver`):
/// its world box's lowest y, or no floor at all where that is not known.
pub fn lowestOf(local_bounds: ?culling.Box, model: Mat) f32 {
    const bounds = local_bounds orelse return -crowd_draw.unbounded;
    // `culling.transformBox`'s y row alone.
    const center = bounds.center();
    var lowest = center[0] * model[0][1] + center[1] * model[1][1] + center[2] * model[2][1] + model[3][1];
    for (0..3) |axis| lowest -= (bounds.max[axis] - bounds.min[axis]) * 0.5 * @abs(model[axis][1]);
    return if (std.math.isNan(lowest)) -crowd_draw.unbounded else lowest;
}

pub const Kept = struct {
    rows: Rows = .empty,
    free: std.ArrayList(u32) = .empty,
    /// By entity id.
    states: std.ArrayList(State) = .empty,
    batches: std.ArrayList(Batch) = .empty,
    free_batches: std.ArrayList(u32) = .empty,
    batches_made: u32 = 0,
    batch_places: std.AutoHashMapUnmanaged(BatchKey, u32) = .empty,
    /// What the rows' instances name by number. The frame's own table begins
    /// with these, one place up: 0 is the plain surface's.
    styles: Held(StyleParams) = .{},
    layers: Held(LayerParams) = .{},
    surfaces: Held(SurfaceParams) = .{},
    /// What lies on `surfaces`, which name these by number, from 0 on.
    wears: Held(WearParams) = .{},
    watches: std.ArrayList(Watch) = .empty,
    levelled: std.ArrayList(Levelled) = .empty,
    /// A levelled row's place in `levelled`.
    levelled_places: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// Entities a change was heard of, each once (`State.touched`).
    touched: std.ArrayList(Entity) = .empty,
    /// Entities a `Lod` hides.
    out_of_range: u32 = 0,
    /// Styles every entity together could need, those the frame collects anew
    /// included: what the style buffer must have room for.
    style_room: u32 = 0,
    /// How many may draw a shader of a person's own, kept or not.
    custom: u32 = 0,
    /// Rows that any decal has to know (`Making.choosy`).
    choosy: u32 = 0,
    /// Rows whose instance the GPU has not been given (`Flags.stale`).
    stale: std.ArrayList(u32) = .empty,
    /// The rows with `Flags.moved`.
    moved: std.ArrayList(u32) = .empty,
    /// Where a row that throws a shadow came, went, moved or changed its mesh.
    casters: caster_changes.Log = .{},
    /// The same rows, by whether they stand still: what the kept shadow maps
    /// are drawn from (docs/RENDERING.md → "Kept shadow maps").
    throwers: shadow_casters.Casters = .{},
    /// The threads that look, made when there is enough to look at.
    pool: ?jobs.Pool = null,

    // ── This frame ──
    picks: std.ArrayList(Pick) = .empty,
    shown: std.ArrayList(Shown) = .empty,
    /// By batch, twice: in the picture, and for its shadow alone.
    batch_shown: std.ArrayList(u32) = .empty,
    /// The entries of `batch_shown` that are set.
    batches_seen: std.ArrayList(u32) = .empty,
    /// Draws by `BatchKey`, while a batch and a fresh draw could be one call.
    by_key: std.AutoHashMapUnmanaged(BatchKey, u32) = .empty,
    keyed: bool = false,
    /// The picks others may hide behind are marked (`large_bit`).
    marking: bool = false,

    pub fn deinit(self: *Kept, allocator: Allocator) void {
        self.rows.deinit(allocator);
        inline for (.{ &self.styles, &self.layers, &self.surfaces, &self.wears }) |held| held.deinit(allocator);
        self.batch_places.deinit(allocator);
        self.levelled_places.deinit(allocator);
        self.by_key.deinit(allocator);
        inline for (.{ &self.free, &self.states, &self.batches, &self.free_batches, &self.watches, &self.levelled, &self.touched, &self.stale, &self.moved, &self.picks, &self.shown, &self.batch_shown, &self.batches_seen }) |list| list.deinit(allocator);
        if (self.pool) |*pool| pool.deinit();
        self.casters.deinit(allocator);
        self.throwers.deinit(allocator);
        self.* = undefined;
    }

    /// Forget every row. The detail levels shown go back to `choices`, so what
    /// is made next goes on from them.
    pub fn clear(self: *Kept, allocator: Allocator, choices: *detail_choice.Choices) void {
        for (self.levelled.items) |*entry| choices.states.put(allocator, entry.key, entry.state) catch {};
        // While the rows still say whose they are.
        self.throwers.clear(self);
        self.rows.clearRetainingCapacity();
        inline for (.{ &self.styles, &self.layers, &self.surfaces, &self.wears }) |held| held.clear();
        self.batch_places.clearRetainingCapacity();
        self.levelled_places.clearRetainingCapacity();
        @memset(self.states.items, .{});
        inline for (.{ &self.free, &self.batches, &self.free_batches, &self.watches, &self.levelled, &self.touched, &self.stale, &self.moved }) |list| list.clearRetainingCapacity();
        self.out_of_range = 0;
        self.style_room = 0;
        self.custom = 0;
        self.choosy = 0;
        self.casters.lose();
        self.beginFrame(false);
        self.batch_shown.clearRetainingCapacity();
    }

    // ─── What changed ───────────────────────────────────────────────────

    /// Room for every id under `limit`.
    pub fn reach(self: *Kept, allocator: Allocator, limit: usize) Allocator.Error!void {
        if (self.states.items.len >= limit) return;
        try self.states.appendNTimes(allocator, .{}, limit - self.states.items.len);
    }

    pub fn stateOf(self: *const Kept, entity: Entity) State {
        const index: usize = entity;
        return if (index < self.states.items.len) self.states.items[index] else .{};
    }

    /// `entity` moved: its rows are to be placed again. One nobody keeps needs nothing.
    pub fn touchMoved(self: *Kept, allocator: Allocator, entity: Entity) Allocator.Error!void {
        const index: usize = entity;
        if (index >= self.states.items.len) return;
        const state = &self.states.items[index];
        if (state.touched != .no or state.kind != .kept or (state.first == none and state.watch == none)) return;
        try self.touched.append(allocator, entity);
        state.touched = .move;
    }

    /// How many styles `entity` could need this frame.
    pub fn setStyles(self: *Kept, entity: Entity, count: u8) void {
        const state = &self.states.items[entity];
        self.style_room = self.style_room - state.styles + count;
        state.styles = count;
    }

    pub fn setCustom(self: *Kept, entity: Entity, custom: bool) void {
        const state = &self.states.items[entity];
        self.custom = self.custom - @intFromBool(state.custom) + @intFromBool(custom);
        state.custom = custom;
    }

    /// The styles a frame could make, the plain surface's and those the rows
    /// name included.
    pub fn styleBound(self: *const Kept) u32 {
        return 1 + @as(u32, @intCast(self.styles.items.items.len)) + self.style_room;
    }

    /// The GPU has every row as it is now.
    pub fn forgetStale(self: *Kept) void {
        const flags = self.rows.items(.flags);
        for (self.stale.items) |row| flags[row].stale = false;
        self.stale.clearRetainingCapacity();
    }

    /// Every row is where the last frame a viewer saw had it.
    pub fn forgetMoved(self: *Kept) void {
        const flags = self.rows.items(.flags);
        for (self.moved.items) |row| flags[row].moved = false;
        self.moved.clearRetainingCapacity();
    }

    /// `entity` may stand elsewhere than on the frame this one is measured from,
    /// though no row of it was written since the last frame there was.
    pub fn noteMoved(self: *Kept, allocator: Allocator, entity: Entity) Allocator.Error!void {
        const rows = self.rows.slice();
        var row = self.stateOf(entity).first;
        while (row != none) : (row = rows.items(.next)[row]) {
            const flags = &rows.items(.flags)[row];
            if (flags.moved) continue;
            try self.moved.append(allocator, row);
            flags.moved = true;
        }
    }

    /// Something `entity`'s rows are made from changed: they are to be made again.
    pub fn touchMade(self: *Kept, allocator: Allocator, entity: Entity) Allocator.Error!void {
        const index: usize = entity;
        if (index >= self.states.items.len) try self.reach(allocator, index + 1);
        const state = &self.states.items[index];
        if (state.touched == .no) try self.touched.append(allocator, entity);
        state.touched = .make;
    }

    // ─── Rows ───────────────────────────────────────────────────────────

    /// What `entity` draws from now on: `recorded`, in this order, standing in
    /// `probe`. Its rows stay where they were as far as they go.
    pub fn put(self: *Kept, allocator: Allocator, choices: *detail_choice.Choices, entity: Entity, recorded: []const Recorded, probe: ?Entity) Allocator.Error!void {
        const state = &self.states.items[entity];
        var last: u32 = none;
        var row = state.first;
        for (recorded) |*record| {
            const reused = row != none;
            if (!reused) {
                row = try self.takeRow(allocator);
                if (last == none) state.first = row else self.rows.items(.next)[last] = row;
            }
            try self.write(allocator, choices, row, entity, record, probe, reused);
            last = row;
            row = self.rows.items(.next)[row];
        }
        if (last == none) state.first = none else self.rows.items(.next)[last] = none;
        while (row != none) {
            const next = self.rows.items(.next)[row];
            self.noteCaster(allocator, row);
            self.empty(allocator, choices, row);
            self.free.appendAssumeCapacity(row);
            row = next;
        }
        state.kind = .kept;
    }

    /// `entity` draws nothing from here: it is gone, or the frame collects it anew.
    pub fn release(self: *Kept, allocator: Allocator, choices: *detail_choice.Choices, entity: Entity, kind: @FieldType(State, "kind")) void {
        const state = &self.states.items[entity];
        var row = state.first;
        while (row != none) {
            const next = self.rows.items(.next)[row];
            self.noteCaster(allocator, row);
            self.empty(allocator, choices, row);
            self.free.appendAssumeCapacity(row);
            row = next;
        }
        state.first = none;
        state.kind = kind;
    }

    pub fn ownerOf(self: *const Kept, row: u32) air_moves.Owner {
        const entity = self.rows.items(.entity)[row];
        var part: u32 = 0;
        var other = self.stateOf(entity).first;
        while (other != row and other != none) : (other = self.rows.items(.next)[other]) part += 1;
        return .{ .entity = entity, .part = part };
    }

    pub fn rowOf(self: *const Kept, owner: air_moves.Owner) ?u32 {
        var row = self.stateOf(owner.entity).first;
        for (0..owner.part) |_| {
            if (row == none) return null;
            row = self.rows.items(.next)[row];
        }
        return if (row == none) null else row;
    }

    /// `entity` is another than the one that drew its rows.
    pub fn handOver(self: *Kept, allocator: Allocator, entity: Entity) void {
        var row = self.stateOf(entity).first;
        while (row != none) : (row = self.rows.items(.next)[row]) self.throwers.handOver(allocator, row);
    }

    fn takeRow(self: *Kept, allocator: Allocator) Allocator.Error!u32 {
        if (self.free.pop()) |row| {
            // It names the row that came after it when it was let go.
            self.rows.items(.next)[row] = none;
            return row;
        }
        const first = self.rows.len;
        const count = @max(64, first / 2) / lane_count * lane_count;
        // Room to give every row back without asking for memory.
        try self.free.ensureTotalCapacity(allocator, first + count);
        try self.rows.resize(allocator, first + count);
        const rows = self.rows.slice();
        @memset(rows.items(.flags)[first..], .{});
        @memset(rows.items(.seen)[first..], .{});
        @memset(rows.items(.next)[first..], none);
        // The lowest is taken first: rows made together lie together.
        for (0..count) |back| self.free.appendAssumeCapacity(@intCast(first + count - 1 - back));
        return self.free.pop().?;
    }

    fn write(self: *Kept, allocator: Allocator, choices: *detail_choice.Choices, row: u32, entity: Entity, record: *const Recorded, probe: ?Entity, reused: bool) Allocator.Error!void {
        const batch = try self.holdBatch(allocator, record.draw, probe, record.bounds, &record.pictures);
        var instance = record.instance;
        const surface: Surface = switch (record.wears) {
            .plain => .plain,
            .style => |style| .{ .style = try self.styles.hold(allocator, style) },
            .layers => |numbers| .{ .layers = try self.layers.hold(allocator, numbers) },
            .surface => |*numbers| .{ .surface = try self.holdSurface(allocator, numbers) },
        };
        switch (surface) {
            .plain => {},
            .style, .layers => |place| instance.flags[3] = @floatFromInt(place + 1),
            .surface => |held| instance.flags[3] = @floatFromInt(held.params + 1),
        }
        // After the new ones are held: most rows keep what they had.
        const shadow = if (reused) self.shadowOf(row) else null;
        const asked = reused and self.rows.items(.flags)[row].sighted and self.rows.items(.batch)[row] == batch;
        if (reused) self.empty(allocator, choices, row);
        const rows = self.rows.slice();
        const draw = &record.draw;
        rows.items(.flags)[row] = .{
            .used = true,
            .casts = draw.cast_shadows,
            .bounded = record.bounds != null,
            .blended = draw.translucent,
            .toon = draw.toon,
            .holes = draw.holes,
            .glass = draw.seesThrough(),
            .by_scale = record.by_scale,
            .by_place = record.by_place,
            .solid = record.bounds != null and depth_pyramid.isOccluder(draw) and !draw.holes,
            .stale = rows.items(.flags)[row].stale,
            .moved = rows.items(.flags)[row].moved,
            .sighted = asked,
        };
        // Whoever had the row before may have.
        if (!reused) {
            rows.items(.spoke)[row] = false;
            self.throwers.handOver(allocator, row);
        }
        rows.items(.batch)[row] = batch;
        rows.items(.triangles)[row] = record.triangles;
        rows.items(.entity)[row] = entity;
        rows.items(.instance)[row] = instance;
        rows.items(.smooth)[row] = smoothOf(&instance);
        rows.items(.making)[row] = .{
            .bounds = record.bounds,
            .local = record.local,
            .surface = surface,
            .primitive = record.primitive,
            .receives = record.receives,
            .refuses = record.refuses,
            .choosy = record.refuses or draw.surface.contains(.depth),
            .second_uv = record.second_uv,
            .need = record.need,
            .turned_away = record.turned_away,
        };
        self.choosy += @intFromBool(rows.items(.making)[row].choosy);
        if (record.levels.len > 0) try self.addLevels(allocator, choices, row, entity, record, probe, batch);
        self.stand(row, record.model);
        try self.noteWritten(allocator, row);
        const now = self.shadowOf(row);
        if (shadow != null and now != null and shadow.?.isThatOf(&now.?)) return;
        self.throwers.touch(allocator, row);
        for ([_]?Shadow{ shadow, now }) |thrown| if (thrown) |known| self.casters.note(allocator, known.box);
    }

    fn holdSurface(self: *Kept, allocator: Allocator, numbers: *const world_surface.Numbers) Allocator.Error!Surface.Parts {
        var params = numbers.surface;
        const wear = if (numbers.wear) |lies| try self.wears.hold(allocator, lies) else none;
        if (wear != none) params.range[3] = @floatFromInt(wear);
        return .{ .params = try self.surfaces.hold(allocator, params), .wear = wear };
    }

    /// What a row's shadow is made of.
    const Shadow = struct {
        batch: u32,
        model: [16]f32,
        box: culling.Box,
        /// Its material says which of its pixels throw it.
        by_material: bool,

        fn isThatOf(self: *const Shadow, other: *const Shadow) bool {
            if (self.by_material or other.by_material or self.batch != other.batch) return false;
            return std.mem.eql(f32, &self.model, &other.model);
        }
    };

    /// Null when the row throws none.
    fn shadowOf(self: *const Kept, row: u32) ?Shadow {
        const rows = self.rows.slice();
        if (!rows.items(.flags)[row].used or !rows.items(.flags)[row].casts) return null;
        const batch = rows.items(.batch)[row];
        const instance = &rows.items(.instance)[row];
        return .{
            .batch = batch,
            .model = instance.model_c0 ++ instance.model_c1 ++ instance.model_c2 ++ instance.model_c3,
            .box = self.standsIn(row),
            .by_material = rows.items(.flags)[row].holes or self.batches.items[batch].draw.alpha_cutoff > 0,
        };
    }

    /// The row's box in the world.
    pub fn standsIn(self: *const Kept, row: u32) culling.Box {
        const rows = self.rows.slice();
        return .{
            .min = .{ rows.items(.min_x)[row], rows.items(.min_y)[row], rows.items(.min_z)[row] },
            .max = .{ rows.items(.max_x)[row], rows.items(.max_y)[row], rows.items(.max_z)[row] },
        };
    }

    /// A shadow is thrown from where `row` is.
    fn noteCaster(self: *Kept, allocator: Allocator, row: u32) void {
        const shadow = self.shadowOf(row) orelse return;
        self.casters.note(allocator, shadow.box);
        self.throwers.touch(allocator, row);
    }

    /// The shadow of `row` that comes from this table: null when it throws none,
    /// or when the frame draws the mesh itself while it fades.
    pub fn shadowThrown(self: *const Kept, row: u32) ?shadow_casters.Thrown {
        if (row >= self.rows.len) return null;
        const flags = self.rows.items(.flags)[row];
        if (flags.blended or flags.fading) return null;
        const shadow = self.shadowOf(row) orelse return null;
        if (self.stateOf(self.rows.items(.entity)[row]).faded) return null;
        return .{ .box = shadow.box, .batch = self.batches.items[shadow.batch].serial, .model = shadow.model, .by_material = shadow.by_material, .lets_light = self.batches.items[shadow.batch].draw.lets_light };
    }

    /// The world box of `row`, null when it has none.
    pub fn whereRowIs(self: *const Kept, row: u32) ?culling.Box {
        if (!self.rows.items(.flags)[row].bounded) return null;
        return self.standsIn(row);
    }

    /// `entity` goes from the kept draws to what the frame draws itself, or comes
    /// back: its shadow does too.
    pub fn noteFade(self: *Kept, allocator: Allocator, entity: Entity, faded: bool) void {
        if (entity >= self.states.items.len) return;
        const state = &self.states.items[entity];
        if (state.faded == faded) return;
        state.faded = faded;
        var row = state.first;
        while (row != none) : (row = self.rows.items(.next)[row]) self.noteCaster(allocator, row);
    }

    /// Let go of what a row holds; the row itself may be written again.
    fn empty(self: *Kept, allocator: Allocator, choices: *detail_choice.Choices, row: u32) void {
        const rows = self.rows.slice();
        const flags = rows.items(.flags)[row];
        if (!flags.used) return;
        self.choosy -= @intFromBool(rows.items(.making)[row].choosy);
        if (flags.levelled) self.removeLevels(allocator, choices, row) else self.dropBatch(rows.items(.batch)[row]);
        switch (rows.items(.making)[row].surface) {
            .plain => {},
            .style => |place| self.styles.drop(place),
            .layers => |place| self.layers.drop(place),
            .surface => |held| {
                self.surfaces.drop(held.params);
                if (held.wear != none) self.wears.drop(held.wear);
            },
        }
        // Still in `stale` and `moved` if it was.
        rows.items(.flags)[row] = .{ .stale = flags.stale, .moved = flags.moved };
        rows.items(.seen)[row] = .{};
    }

    /// Everything about a row that where it stands says, but its instance.
    fn stand(self: *Kept, row: u32, model: Mat) void {
        const rows = self.rows.slice();
        const bounds = rows.items(.making)[row].bounds;
        const box = if (bounds) |local| culling.transformBox(local, model) else culling.Box{
            .min = @splat(-std.math.inf(f32)),
            .max = @splat(std.math.inf(f32)),
        };
        rows.items(.min_x)[row] = box.min[0];
        rows.items(.min_y)[row] = box.min[1];
        rows.items(.min_z)[row] = box.min[2];
        rows.items(.max_x)[row] = box.max[0];
        rows.items(.max_y)[row] = box.max[1];
        rows.items(.max_z)[row] = box.max[2];
        rows.items(.far)[row] = .of(bounds, model);
        rows.items(.lowest)[row] = lowestOf(bounds, model);
        if (rows.items(.flags)[row].levelled) self.levelled.items[self.levelled_places.get(row).?].place = placeOf(box, model);
    }

    fn noteWritten(self: *Kept, allocator: Allocator, row: u32) Allocator.Error!void {
        const flags = &self.rows.items(.flags)[row];
        if (!flags.stale) {
            try self.stale.append(allocator, row);
            flags.stale = true;
        }
        if (!flags.moved) {
            try self.moved.append(allocator, row);
            flags.moved = true;
        }
    }

    /// Every row of `entity` stands where `model`, the entity's world matrix,
    /// puts it now, in `probe`. False when one has to be made again instead.
    pub fn move(self: *Kept, allocator: Allocator, entity: Entity, model: Mat, probe: ?Entity) Allocator.Error!bool {
        const rows = self.rows.slice();
        var row = self.states.items[entity].first;
        while (row != none) : (row = rows.items(.next)[row]) {
            if (rows.items(.flags)[row].by_place) return false;
            const placed = if (rows.items(.making)[row].local) |local| math.mul(local.*, model) else model;
            const instance = &rows.items(.instance)[row];
            const fresh = InstanceData.fromMatrix(placed, .{});
            if (rows.items(.flags)[row].by_scale and !isAsLarge(instance, &fresh)) return false;
            if (self.batches.items[rows.items(.batch)[row]].probe != probe) try self.changeProbe(allocator, row, probe);
            instance.model_c0 = fresh.model_c0;
            instance.model_c1 = fresh.model_c1;
            instance.model_c2 = fresh.model_c2;
            instance.model_c3 = fresh.model_c3;
            inline for (.{ "normal_c0", "normal_c1", "normal_c2" }) |name| {
                const number = @field(instance, name)[3];
                @field(instance, name) = @field(fresh, name);
                @field(instance, name)[3] = number;
            }
            self.noteCaster(allocator, row);
            self.stand(row, placed);
            self.noteCaster(allocator, row);
            try self.noteWritten(allocator, row);
        }
        return true;
    }

    /// Whether two instances are turned and stretched the same: only slid.
    fn isAsLarge(left: *const InstanceData, right: *const InstanceData) bool {
        inline for (.{ "model_c0", "model_c1", "model_c2" }) |name| {
            if (!std.mem.eql(u8, std.mem.asBytes(&@field(left, name)), std.mem.asBytes(&@field(right, name)))) return false;
        }
        return true;
    }

    // ─── Batches ────────────────────────────────────────────────────────

    fn holdBatch(self: *Kept, allocator: Allocator, draw: DrawCommand, probe: ?Entity, bounds: ?culling.Box, pictures: *const Pictures) Allocator.Error!u32 {
        const key = keptKey(draw, probe);
        const slot = try self.batch_places.getOrPut(allocator, key);
        if (slot.found_existing) {
            const known = &self.batches.items[slot.value_ptr.*];
            known.rows += 1;
            known.bounds = both(known.bounds, bounds);
            return slot.value_ptr.*;
        }
        errdefer _ = self.batch_places.remove(key);
        const place = self.free_batches.pop() orelse blk: {
            const count = self.batches.items.len + 1;
            try self.free_batches.ensureTotalCapacity(allocator, count);
            try self.batch_shown.ensureTotalCapacity(allocator, count * 2);
            try self.batches.ensureTotalCapacity(allocator, count);
            _ = self.batches.addOneAssumeCapacity();
            self.batch_shown.appendNTimesAssumeCapacity(none, count * 2 - self.batch_shown.items.len);
            break :blk @as(u32, @intCast(count - 1));
        };
        // What its rows differ in is each row's own.
        var kept = draw;
        kept.scene_bind_group = null;
        kept.shadow_only = false;
        kept.toon = false;
        kept.holes = false;
        self.batches_made +%= 1;
        self.batches.items[place] = .{ .draw = kept, .probe = probe, .rows = 1, .key = key, .bounds = bounds, .pictures = pictures.*, .serial = self.batches_made };
        self.batches.items[place].pictures.known = pictures.changes();
        slot.value_ptr.* = place;
        return place;
    }

    /// Textures have other levels than when the batches were last looked at:
    /// each that shows one gets the group it is in now. What such a one cuts out
    /// throws another shadow. The list of them is in `arena`.
    pub fn renewPictures(self: *Kept, allocator: Allocator, arena: Allocator, assets: *AssetCache) Allocator.Error!void {
        var renewed: std.ArrayList(u32) = .empty;
        var cut = false;
        for (self.batches.items, 0..) |*batch, place| {
            const pictures = &batch.pictures;
            pictures.renewed = false;
            if (batch.rows == 0 or !pictures.streamed) continue;
            const changes = pictures.changes();
            if (changes == pictures.known) continue;
            pictures.known = changes;
            pictures.renewed = true;
            cut = cut or batch.draw.alpha_cutoff > 0;
            try renewed.append(arena, @intCast(place));
            // All of the old keys go before a new one comes, which may be one.
            _ = self.batch_places.remove(batch.key);
            batch.draw.material_bind_group = assets.nearGroup(pictures.maps, pictures.filter);
            if (batch.draw.wear.mask != null) batch.draw.wear.mask = pictures.mask.?.view;
            batch.key = keptKey(batch.draw, batch.probe);
        }
        for (renewed.items) |place| try self.batch_places.put(allocator, self.batches.items[place].key, place);
        if (!cut) return;
        // The kept shadow maps are drawn from a list of their own, which binds
        // the old pictures (`shadow_cull.Drawer.lots`): they are gone soon.
        self.throwers.members += 1;
        const rows = self.rows.slice();
        for (rows.items(.flags), rows.items(.batch), 0..) |flags, place, row| {
            if (!flags.used or !flags.casts) continue;
            const batch = &self.batches.items[place];
            if (batch.pictures.renewed and batch.draw.alpha_cutoff > 0) self.noteCaster(allocator, @intCast(row));
        }
    }

    fn dropBatch(self: *Kept, place: u32) void {
        const batch = &self.batches.items[place];
        batch.rows -= 1;
        if (batch.rows > 0) return;
        _ = self.batch_places.remove(batch.key);
        self.free_batches.appendAssumeCapacity(place);
    }

    /// `row` stands in another probe's box now.
    fn changeProbe(self: *Kept, allocator: Allocator, row: u32, probe: ?Entity) Allocator.Error!void {
        const batch = &self.rows.items(.batch)[row];
        if (!self.rows.items(.flags)[row].levelled) {
            const now = try self.holdLike(allocator, batch.*, probe);
            self.dropBatch(batch.*);
            batch.* = now;
            return;
        }
        const entry = &self.levelled.items[self.levelled_places.get(row).?];
        for (entry.batches[0 .. entry.count + 1]) |*level| {
            const now = try self.holdLike(allocator, level.*, probe);
            self.dropBatch(level.*);
            level.* = now;
        }
        batch.* = entry.batches[entry.shown.level];
    }

    /// The batch of what the one at `place` draws, in `probe`.
    fn holdLike(self: *Kept, allocator: Allocator, place: u32, probe: ?Entity) Allocator.Error!u32 {
        const like = self.batches.items[place];
        return self.holdBatch(allocator, like.draw, probe, like.bounds, &like.pictures);
    }

    /// The probe `entity`'s rows were last found in; null also when it has none.
    pub fn probeOf(self: *const Kept, entity: Entity) ?Entity {
        const row = self.stateOf(entity).first;
        return if (row == none) null else self.batches.items[self.rows.items(.batch)[row]].probe;
    }

    /// Another probe is the smallest around `entity`.
    pub fn setProbe(self: *Kept, allocator: Allocator, entity: Entity, probe: ?Entity) Allocator.Error!void {
        var row = self.stateOf(entity).first;
        while (row != none) : (row = self.rows.items(.next)[row]) try self.changeProbe(allocator, row, probe);
    }

    // ─── Levels ─────────────────────────────────────────────────────────

    fn addLevels(self: *Kept, allocator: Allocator, choices: *detail_choice.Choices, row: u32, entity: Entity, record: *const Recorded, probe: ?Entity, batch: u32) Allocator.Error!void {
        const count = @min(record.levels.len, forward.most_levels);
        try self.levelled.ensureUnusedCapacity(allocator, 1);
        try self.levelled_places.put(allocator, row, @intCast(self.levelled.items.len));
        const key = detail_choice.Key{ .entity = entity, .primitive = record.primitive };
        const entry = self.levelled.addOneAssumeCapacity();
        entry.* = .{
            .row = row,
            .key = key,
            .errors = undefined,
            .batches = undefined,
            .triangles = undefined,
            .count = @intCast(count),
            .place = undefined,
            .state = if (choices.states.fetchRemove(key)) |known| known.value else .unseen,
            .shown = .{ .level = 0 },
        };
        entry.batches[0] = batch;
        entry.triangles[0] = record.triangles;
        for (record.levels[0..count], entry.errors[0..count], entry.batches[1 .. count + 1], entry.triangles[1 .. count + 1]) |level, *err, *held, *triangles| {
            var draw = record.draw;
            draw.index_buffer = level.index_buffer;
            draw.index_count = level.index_count;
            err.* = level.err;
            held.* = try self.holdBatch(allocator, draw, probe, record.bounds, &record.pictures);
            triangles.* = level.index_count / 3;
        }
        self.rows.items(.flags)[row].levelled = true;
    }

    fn removeLevels(self: *Kept, allocator: Allocator, choices: *detail_choice.Choices, row: u32) void {
        const place = self.levelled_places.fetchRemove(row).?.value;
        const entry = self.levelled.items[place];
        choices.states.put(allocator, entry.key, entry.state) catch {};
        for (entry.batches[0 .. entry.count + 1]) |batch| self.dropBatch(batch);
        _ = self.levelled.swapRemove(place);
        if (place < self.levelled.items.len) self.levelled_places.putAssumeCapacity(self.levelled.items[place].row, place);
    }

    /// The detail levels of a row that has them.
    pub fn levelsOf(self: *const Kept, row: u32) *const Levelled {
        return &self.levelled.items[self.levelled_places.get(row).?];
    }

    fn placeOf(box: culling.Box, model: Mat) Levelled.Place {
        var radius: f32 = 0;
        for (box.min, box.max) |low, high| radius += (high - low) * (high - low) * 0.25;
        var scale: f32 = 0;
        for (0..3) |axis| scale = @max(scale, math.length3(model[axis])[0]);
        const middle = box.center();
        return .{ .center = .{ middle[0], middle[1], middle[2] }, .radius = @sqrt(radius), .scale = scale };
    }

    /// Choose this frame's detail level of every row that has them; without a
    /// `view`, the full mesh of each and no choice remembered.
    pub fn chooseLevels(self: *Kept, allocator: Allocator, view: ?detail_choice.View, frame: u32, pixels: f32) void {
        const rows = self.rows.slice();
        for (self.levelled.items) |*entry| {
            const shown: detail_choice.Shown = if (view) |seen_from|
                entry.state.step(entry.errorsOf(), seen_from.allowed(entry.place.center, entry.place.radius, entry.place.scale, pixels), frame)
            else
                .{ .level = 0 };
            const fading = shown.leaving != null;
            if (shown.level != entry.shown.level) {
                rows.items(.batch)[entry.row] = entry.batches[shown.level];
                rows.items(.triangles)[entry.row] = entry.triangles[shown.level];
                self.noteCaster(allocator, entry.row);
            }
            if (fading != (entry.shown.leaving != null)) {
                rows.items(.flags)[entry.row].fading = fading;
                // As in `noteFade`.
                self.noteCaster(allocator, entry.row);
            }
            entry.shown = shown;
        }
    }

    /// The level this frame shows of a primitive that is kept, for an entity
    /// the frame draws anew all the same (`world_detail.partsOf`).
    pub fn shownLevel(self: *const Kept, entity: Entity, primitive: u32) ?detail_choice.Shown {
        const rows = self.rows.slice();
        var row = self.stateOf(entity).first;
        while (row != none) : (row = rows.items(.next)[row]) {
            if (!rows.items(.flags)[row].levelled or rows.items(.making)[row].primitive != primitive) continue;
            return self.levelled.items[self.levelled_places.get(row).?].shown;
        }
        return null;
    }

    // ─── Lod ────────────────────────────────────────────────────────────

    /// `entity`'s `Lod` chose `level`; the frame looks whether it still would.
    pub fn watch(self: *Kept, allocator: Allocator, entity: Entity, origin: math.Vec, steps: lod_mod.Steps, level: lod_mod.Level) Allocator.Error!void {
        const state = &self.states.items[entity];
        if (state.watch == none) {
            try self.watches.append(allocator, undefined);
            state.watch = @intCast(self.watches.items.len - 1);
        } else if (self.watches.items[state.watch].level == .hidden) self.out_of_range -= 1;
        if (level == .hidden) self.out_of_range += 1;
        self.watches.items[state.watch] = .{ .entity = entity, .origin = origin, .steps = steps, .level = level };
    }

    /// `entity` stands at `origin` now. False when its `Lod` would choose
    /// another mesh there, seen from `eye`.
    pub fn moveWatch(self: *Kept, entity: Entity, origin: math.Vec, eye: math.Vec) bool {
        const place = self.states.items[entity].watch;
        if (place == none) return true;
        const entry = &self.watches.items[place];
        entry.origin = origin;
        return entry.steps.at(math.length3(origin - eye)[0]) == entry.level;
    }

    pub fn unwatch(self: *Kept, entity: Entity) void {
        const state = &self.states.items[entity];
        if (state.watch == none) return;
        const gone = self.watches.swapRemove(state.watch);
        if (gone.level == .hidden) self.out_of_range -= 1;
        if (state.watch < self.watches.items.len) self.states.items[self.watches.items[state.watch].entity].watch = state.watch;
        state.watch = none;
    }

    /// Touch every entity whose `Lod` would choose another mesh from `eye`.
    pub fn lookAtDistances(self: *Kept, allocator: Allocator, eye: math.Vec) Allocator.Error!void {
        for (self.watches.items) |*entry| {
            const distance = math.length3(entry.origin - eye)[0];
            if (entry.steps.at(distance) != entry.level) try self.touchMade(allocator, entry.entity);
        }
    }

    // ─── Looking ────────────────────────────────────────────────────────

    /// Say of every row where it goes this frame (`Seen`) and how far its far
    /// side is (`Row.step`): `WorldRenderer.visibilityOf`, for all of them.
    pub fn look(self: *Kept, allocator: Allocator, view: *const View) void {
        self.marking = view.large != null;
        const total = self.rows.len / lane_count;
        if (total == 0) return;
        var job = LookJob{ .rows = self.rows.slice(), .view = view };
        if (self.rows.len >= rows_for_pool) {
            if (self.pool == null) self.pool = jobs.Pool.init(allocator, blocking_io.io(), jobs.defaultThreadCount()) catch null;
            if (self.pool) |*pool| return pool.run(total, jobs.partitionsFor(total, rows_per_job / lane_count), &job, LookJob.run);
        }
        job.run(0, 0, total);
    }

    /// Eight boxes, a corner's axis at a time. Plain numbers and no `Lanes`: a
    /// vector wider than 128 bits is only ever a local (on arm64 the pinned Zig
    /// and LLVM do not agree on how one lies in a struct).
    const Boxes = struct { min: [3][lane_count]f32, max: [3][lane_count]f32 };

    const LookJob = struct {
        rows: Rows.Slice,
        view: *const View,

        /// The rows of the blocks `[start, end)`: nobody else's.
        fn run(self: *const LookJob, _: u32, start: usize, end: usize) void {
            const flags = self.rows.items(.flags);
            const seen = self.rows.items(.seen);
            const used: @Vector(lane_count, u16) = @splat(@as(u16, @bitCast(Flags{ .used = true })));
            for (start..end) |block| {
                const first = block * lane_count;
                const bits: @Vector(lane_count, u16) = @bitCast(flags[first..][0..lane_count].*);
                if (@reduce(.Or, bits & used) == 0) continue;
                self.lookAt(first, flags[first..][0..lane_count], seen[first..][0..lane_count]);
            }
        }

        fn lookAt(self: *const LookJob, first: usize, flags: *const [lane_count]Flags, seen: *[lane_count]Seen) void {
            const rows = &self.rows;
            const view = self.view;
            const boxes = Boxes{
                .min = .{ rows.items(.min_x)[first..][0..lane_count].*, rows.items(.min_y)[first..][0..lane_count].*, rows.items(.min_z)[first..][0..lane_count].* },
                .max = .{ rows.items(.max_x)[first..][0..lane_count].*, rows.items(.max_y)[first..][0..lane_count].*, rows.items(.max_z)[first..][0..lane_count].* },
            };
            const outside: [lane_count]bool = if (view.frustum) |*frustum| outsideOf(&frustum.planes, &boxes) else @splat(false);
            const near: [lane_count]bool = if (view.near) |*ball| touchedBy(ball, &boxes) else @splat(false);
            const under: [lane_count]bool = if (view.cover != null and !@reduce(.And, @as(Mask, outside))) view.cover.?.meetsEach(&boxes.min, &boxes.max, &view.to_clip) else @splat(false);
            // Asked at most once for the eight of them.
            var reached: ?[lane_count]bool = null;
            for (flags, outside, seen, 0..) |row, out, *slot, lane| {
                if (!row.used) continue;
                var answer = Seen{ .drawn = !out, .near = near[lane] };
                if (view.frustum != null and row.bounded) {
                    if (!out) if (view.occluders) |buffer| {
                        answer.hidden = buffer.occluded(boxOf(&boxes, lane));
                        answer.drawn = !answer.hidden;
                    };
                    if (!answer.drawn and row.casts) {
                        if (reached == null) reached = reachedBy(&view.reach, &boxes);
                        answer.shadow = reached.?[lane];
                    }
                }
                if ((answer.drawn or answer.shadow) and !row.blended) {
                    const depth = rows.items(.far)[first + lane].depth(view.depth, row.bounded);
                    rows.items(.step)[first + lane] = depthStep(depth);
                    if (answer.drawn and row.solid) if (view.large) |least| {
                        answer.large = isLarge(boxOf(&boxes, lane), depth * least);
                    };
                }
                answer.under = answer.drawn and under[lane];
                slot.* = answer;
            }
        }
    };

    /// Whether `box` reaches `least` metres from its middle.
    fn isLarge(box: culling.Box, least: f32) bool {
        var squared: f32 = 0;
        for (box.min, box.max) |low, high| squared += (high - low) * (high - low);
        return squared >= 4 * least * least;
    }

    fn boxOf(boxes: *const Boxes, lane: usize) culling.Box {
        return .{
            .min = .{ boxes.min[0][lane], boxes.min[1][lane], boxes.min[2][lane] },
            .max = .{ boxes.max[0][lane], boxes.max[1][lane], boxes.max[2][lane] },
        };
    }

    /// `!Frustum.intersects` (and `Volume`'s), eight boxes at once: the same sums.
    fn outsideOf(planes: []const [4]f32, boxes: *const Boxes) Mask {
        var out: Mask = @splat(false);
        for (planes) |plane| {
            var distance: Lanes = @splat(plane[3]);
            for (0..3) |axis| {
                const corner: Lanes = if (plane[axis] >= 0) boxes.max[axis] else boxes.min[axis];
                distance += @as(Lanes, @splat(plane[axis])) * corner;
            }
            out = out | (distance < @as(Lanes, @splat(0)));
        }
        return out;
    }

    /// `ShadowReach.reaches`, eight boxes at once.
    fn reachedBy(reach_of: *const culling.ShadowReach, boxes: *const Boxes) Mask {
        var out: Mask = @splat(false);
        for (reach_of.lights) |*light| {
            const seen = ~outsideOf(light.seen.planes[0..light.seen.count], boxes);
            if (!@reduce(.Or, seen)) continue;
            switch (light.holds) {
                .boxes => |volumes| for (volumes) |*volume| {
                    out = out | (seen & ~outsideOf(&volume.planes, boxes));
                },
                .ball => |*sphere| out = out | (seen & touchedBy(sphere, boxes)),
            }
        }
        return out;
    }

    /// Whether any of a box is inside `sphere`, eight boxes at once.
    fn touchedBy(sphere: *const culling.Sphere, boxes: *const Boxes) Mask {
        var squared: Lanes = @splat(0);
        for (0..3) |axis| {
            const center: Lanes = @splat(sphere.center[axis]);
            const low: Lanes = boxes.min[axis];
            const high: Lanes = boxes.max[axis];
            const delta = center - @max(low, @min(center, high));
            squared += delta * delta;
        }
        return ~(squared > @as(Lanes, @splat(sphere.radius * sphere.radius)));
    }

    // ─── Picking ────────────────────────────────────────────────────────

    /// A new frame's picks. `one_light`: every mesh is drawn under the scene's
    /// own light, so the batches of two probes may be one call.
    pub fn beginFrame(self: *Kept, one_light: bool) void {
        for (self.batches_seen.items) |place| self.batch_shown.items[place] = none;
        self.batches_seen.clearRetainingCapacity();
        self.picks.clearRetainingCapacity();
        self.shown.clearRetainingCapacity();
        self.by_key.clearRetainingCapacity();
        self.keyed = one_light;
    }

    /// The frame's instanced draw of `batch`, which it had none of yet; `group`
    /// is its probe's group 0.
    pub fn showBatch(self: *Kept, allocator: Allocator, batch: u32, shadow_only: bool, group: @FieldType(DrawCommand, "scene_bind_group")) Allocator.Error!u32 {
        const place = batch * 2 + @intFromBool(shadow_only);
        try self.batches_seen.append(allocator, place);
        var draw = self.batches.items[batch].draw;
        draw.shadow_only = shadow_only;
        draw.scene_bind_group = group;
        const index = try self.show(allocator, draw, self.batches.items[batch].bounds);
        self.batch_shown.items[place] = index;
        return index;
    }

    fn show(self: *Kept, allocator: Allocator, draw: DrawCommand, bounds: ?culling.Box) Allocator.Error!u32 {
        const index: u32 = @intCast(self.shown.items.len);
        if (self.keyed) {
            const slot = try self.by_key.getOrPut(allocator, batchKey(draw));
            if (slot.found_existing) {
                const known = &self.shown.items[slot.value_ptr.*];
                known.bounds = both(known.bounds, bounds);
                return slot.value_ptr.*;
            }
            slot.value_ptr.* = index;
        }
        try self.shown.append(allocator, .{ .draw = draw, .bounds = bounds });
        return index;
    }

    /// One of the frame's own opaque draws, the `index`th, at `step`. `bounds`
    /// is its mesh's own box, or null: it may be anywhere.
    pub fn pickFresh(self: *Kept, allocator: Allocator, index: u32, draw: DrawCommand, step: u8, smooth: f32, bounds: ?culling.Box) Allocator.Error!void {
        if (!self.keyed) {
            self.keyed = true;
            for (self.shown.items, 0..) |*known, place| try self.by_key.put(allocator, batchKey(known.draw), @intCast(place));
        }
        const solid = self.marking and bounds != null and depth_pyramid.isOccluder(&draw) and !draw.holes;
        try self.pick(allocator, fresh_bit | index | (if (solid) large_bit else 0), try self.show(allocator, draw, bounds), step, draw.toon, draw.holes, smooth);
    }

    /// Draw `id` with the frame's `place`th draw, at `step`.
    pub fn pick(self: *Kept, allocator: Allocator, id: u32, place: u32, step: u8, toon: bool, holes: bool, smooth: f32) Allocator.Error!void {
        const known = &self.shown.items[place];
        known.nearest = @min(known.nearest, step);
        known.smoothest = @min(known.smoothest, smooth);
        // One toon member makes the draw toon, and one that fades gives it holes.
        known.draw.toon = known.draw.toon or toon;
        known.draw.holes = known.draw.holes or holes;
        try self.picks.append(allocator, .{ .id = id, .key = place << 8 | step });
    }

    /// The picks in drawing order. In `arena`.
    pub fn arrange(self: *const Kept, arena: Allocator) Allocator.Error!Arranged {
        const picks = self.picks.items;
        const order = try arena.alloc(u32, self.shown.items.len);
        for (order, 0..) |*slot, index| slot.* = @intCast(index);
        std.mem.sort(u32, order, self, nearestFirst);
        const ranks = try arena.alloc(u32, order.len);
        const runs = try arena.alloc(Arranged.Run, order.len);
        for (order, runs, 0..) |place, *run, rank| {
            ranks[place] = @intCast(rank);
            run.* = .{ .shown = place, .count = 0 };
        }
        // By depth and then by batch, each pass keeping what is equal in the
        // order it came in: a batch and a step are both small numbers.
        const by_depth = try arena.alloc(Pick, picks.len);
        var depth_start: [257]u32 = @splat(0);
        for (picks) |item| depth_start[@as(usize, item.key & 0xff) + 1] += 1;
        for (1..depth_start.len) |index| depth_start[index] += depth_start[index - 1];
        for (picks) |item| {
            const slot = &depth_start[item.key & 0xff];
            by_depth[slot.*] = item;
            slot.* += 1;
            runs[ranks[item.key >> 8]].count += 1;
        }
        const starts = try arena.alloc(u32, order.len);
        var at: u32 = 0;
        for (runs, starts) |run, *start| {
            start.* = at;
            at += run.count;
        }
        const ids = try arena.alloc(u32, picks.len);
        for (by_depth) |item| {
            const start = &starts[ranks[item.key >> 8]];
            ids[start.*] = item.id;
            start.* += 1;
        }
        return .{ .ids = ids, .runs = runs };
    }

    fn nearestFirst(self: *const Kept, left: u32, right: u32) bool {
        const near = self.shown.items[left].nearest;
        const other = self.shown.items[right].nearest;
        if (near != other) return near < other;
        return left < right;
    }
};

/// The smallest box around two; none when either is not known.
fn both(left: ?culling.Box, right: ?culling.Box) ?culling.Box {
    const one = left orelse return null;
    const other = right orelse return null;
    var out: culling.Box = undefined;
    for (&out.min, one.min, other.min) |*slot, low, also| slot.* = @min(low, also);
    for (&out.max, one.max, other.max) |*slot, high, also| slot.* = @max(high, also);
    return out;
}

/// Two draws with this in common are one instanced call.
pub fn batchKey(draw: DrawCommand) BatchKey {
    return @import("world_instances.zig").PendingOpaque.batchKey(draw);
}

/// The same for the rows: by the probe a draw stands in, whose group 0 is
/// another handle whenever something is rebuilt, and a blended draw is none
/// of an opaque one's.
fn keptKey(draw: DrawCommand, probe: ?Entity) BatchKey {
    var key = batchKey(draw);
    key[0] = if (probe) |entity| @as(usize, entity) + 1 else 0;
    if (draw.translucent) key[7] |= 1 << 30;
    return key;
}

/// `world_instances.depthStep`.
fn depthStep(depth: f32) u8 {
    return @import("world_instances.zig").depthStep(depth);
}

test {
    _ = @import("kept_draws_tests.zig");
    _ = @import("caster_changes.zig");
    _ = @import("shadow_casters.zig");
}
