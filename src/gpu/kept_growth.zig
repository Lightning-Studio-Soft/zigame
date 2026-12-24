//! **What grows on the ground, kept on the GPU** (docs/RENDERING.md → "What
//! grows on the ground"): a cell's instances are composed once and written
//! there, and from then on a frame says which of them it draws, four bytes
//! each. The gather pass (`gpu/kept_gather.zig`) puts those side by side where
//! every pass reads them, and what a hill hides is left out on the way
//! (`gpu/kept_hide.zig`). A forest that stands still costs a frame its cells and
//! not its trees.
//!
//! They are the instances `gpu/height_scatter.zig` composes for one frame alone,
//! in the same order, so the picture is the same bytes. It goes on doing that
//! where nothing is kept: in a frame that is not drawn from the kept draws
//! (`gpu/world_kept.zig`), for a few hundred things, for a rule that looks
//! another way every frame, and for what there is no room for.
const std = @import("std");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const scatter = @import("../terrain/scatter.zig");
const RowRanges = @import("../util/row_ranges.zig").RowRanges;
const culling = @import("culling.zig");
const gpu_types = @import("gpu_types.zig");
const kept_draws = @import("kept_draws.zig");
const kept_gather = @import("kept_gather.zig");
const kept_hide = @import("kept_hide.zig");
const plant_wind = @import("../environment/plant_wind.zig");
const PreviousModel = @import("velocity_pass.zig").PreviousModel;
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;

const Allocator = std.mem.Allocator;
const Mat = math.Mat;
const InstanceData = gpu_types.InstanceData;

/// The fewest rows worth a buffer.
const least_rows = 1 << 14;
/// Frames a rule nobody draws is remembered for.
const kept_frames = 600;

/// How a rule's things become instances: the terrain's place in the world, and
/// what they wear.
pub const Making = struct {
    model: Mat,
    /// Metres a mesh stands over its own origin, before it is scaled.
    lift: f32,
    params: InstanceData.Material,
    flags: InstanceData.Flags,
    /// How much of the wind they give way to (`plant_wind.shareOf`); 0 in a
    /// scene without weather.
    share: f32 = 0,

    pub fn matrixOf(self: *const Making, place: *const scatter.Placed) Mat {
        const local = Mat{
            math.vec4(place.axis_x[0], place.axis_x[1], place.axis_x[2], 0),
            math.vec4(place.axis_y[0], place.axis_y[1], place.axis_y[2], 0),
            math.vec4(place.axis_z[0], place.axis_z[1], place.axis_z[2], 0),
            math.vec4(place.position[0] + place.axis_y[0] * self.lift, place.position[1] + place.axis_y[1] * self.lift, place.position[2] + place.axis_y[2] * self.lift, 1),
        };
        return math.mul(local, self.model);
    }

    /// `matrix` leant by `air` about its foot, half its height under its middle.
    fn leant(self: *const Making, matrix: Mat, air: *const plant_wind.Air) Mat {
        if (self.share == 0) return matrix;
        const axis: [4]f32 = matrix[1];
        const middle: [4]f32 = matrix[3];
        const foot = [3]f32{ middle[0] - axis[0] * 0.5, middle[1] - axis[1] * 0.5, middle[2] - axis[2] * 0.5 };
        const now = air.lean(axis[0..3].*, foot, self.share);
        var out = matrix;
        out[1] = math.vec4(now[0], now[1], now[2], 0);
        out[3] = math.vec4(foot[0] + now[0] * 0.5, foot[1] + now[1] * 0.5, foot[2] + now[2] * 0.5, middle[3]);
        return out;
    }

    /// What is kept of `place`: upright, with its share of the wind where a
    /// matrix's first column has its 0. The gather leans it and puts the 0 back.
    fn keptOf(self: *const Making, place: *const scatter.Placed) InstanceData {
        var out = self.instanceOf(self.matrixOf(place));
        if (self.share != 0) out.model_c0[3] = self.share;
        return out;
    }

    fn instanceOf(self: *const Making, matrix: Mat) InstanceData {
        return .fromMatrixWithFlags(matrix, self.params, self.flags);
    }

    /// How rough each of them is for the reflections.
    pub fn smoothness(self: *const Making) f32 {
        return kept_draws.smoothOf(&self.instanceOf(self.model));
    }

    /// `placed` as instances of this frame alone.
    pub fn compose(self: *const Making, renderer: *WorldRenderer, placed: []const scatter.Placed) Allocator.Error!void {
        const allocator = renderer.allocator;
        try renderer.instances.ensureUnusedCapacity(allocator, placed.len);
        if (renderer.velocity_frame) try renderer.instance_previous.ensureUnusedCapacity(allocator, placed.len);
        const air = &renderer.height_scatter.air;
        for (placed) |*place| {
            const matrix = self.matrixOf(place);
            renderer.instances.appendAssumeCapacity(self.instanceOf(self.leant(matrix, &air[0])));
            if (renderer.velocity_frame) renderer.instance_previous.appendAssumeCapacity(PreviousModel.of(self.leant(matrix, &air[1])));
        }
    }

    /// Another number when any place would be another instance.
    fn look(self: *const Making) u64 {
        var hasher = std.hash.Wyhash.init(0x6047);
        const worn = self.instanceOf(zm.identity());
        hasher.update(std.mem.asBytes(&worn));
        hasher.update(std.mem.asBytes(&self.model));
        hasher.update(std.mem.asBytes(&self.lift));
        hasher.update(std.mem.asBytes(&self.share));
        return hasher.final();
    }
};

/// Where a cell's instances are among the rows, once they are.
pub const Rows = struct {
    first: ?u32 = null,
    /// `Making.look` of what stands there.
    look: u64 = 0,
    /// The last frame that drew any of them.
    drawn: u64 = 0,
};

/// A cell with something in it, as `Growth.draw` needs it.
pub const Patch = struct {
    rows: *Rows,
    placed: []const scatter.Placed,
    /// How many of `placed` are drawn, from the first on.
    count: usize,
};

/// One rule's draw this frame.
const Lot = struct {
    /// Its place in `WorldRenderer.draws`.
    draw: u32,
    first: u32,
    count: u32,
    bounds: ?culling.Box,
    /// The wind leans it.
    leans: bool,
};

const Look = struct {
    entity: Entity,
    rule: u32,
    look: u64,
    /// The last frame that drew it found another look than the one before.
    changed: bool = false,
    seen: u64,
};

pub const Growth = struct {
    gather: ?kept_gather.Gather = null,
    ranges: RowRanges = .{},
    /// Rows there may be, and picks in one frame.
    most_rows: u32 = kept_gather.max_instances,
    most_picks: usize = kept_gather.max_instances,
    /// A cell found no room among them since the last `begin`.
    full: bool = false,
    frame: u64 = 0,
    looks: std.ArrayList(Look) = .empty,
    /// Instances written among the rows, ever: what a test asserts stands still.
    written: u64 = 0,
    /// How often a GPU error lost what was there: every look is another then.
    lost: u64 = 0,

    // ── This frame ──
    /// What is drawn, by row, or by place among the frame's own instances with
    /// `kept_draws.fresh_bit`.
    picks: std.ArrayList(u32) = .empty,
    lots: std.ArrayList(Lot) = .empty,
    runs: std.ArrayList(kept_hide.Run) = .empty,
    /// Whether the wind leans what was picked since the last lot, and any lot;
    /// and whether some of the picks are the frame's own instances.
    leaning: bool = false,
    leans: bool = false,
    has_fresh: bool = false,
    /// One cell's instances on their way.
    scratch: std.ArrayList(InstanceData) = .empty,

    /// The rows go too: no cell may still name one.
    pub fn deinit(self: *Growth, allocator: Allocator) void {
        if (self.gather) |*gather| gather.deinit(allocator);
        self.ranges.deinit(allocator);
        inline for (.{ &self.looks, &self.picks, &self.lots, &self.runs, &self.scratch }) |list| list.deinit(allocator);
        self.* = .{ .most_rows = self.most_rows, .most_picks = self.most_picks };
    }

    /// Before a frame's terrains are collected. True when there was no room for
    /// all of the last one: whose rows it did not draw should give them back
    /// (`letGoOfOld`).
    pub fn begin(self: *Growth, frame: u64) bool {
        self.frame = frame;
        self.picks.clearRetainingCapacity();
        self.lots.clearRetainingCapacity();
        self.runs.clearRetainingCapacity();
        self.leaning = false;
        self.leans = false;
        self.has_fresh = false;
        if (frame % 64 == 0) {
            var index = self.looks.items.len;
            while (index > 0) {
                index -= 1;
                if (self.looks.items[index].seen + kept_frames < frame) _ = self.looks.swapRemove(index);
            }
        }
        defer self.full = false;
        return self.full;
    }

    /// What `rule` of `entity` looks like, for `draw`; null for one that looked
    /// another way in each of the last frames that drew it, which is not worth
    /// writing down.
    pub fn lookOf(self: *Growth, allocator: Allocator, entity: Entity, rule: u32, making: *const Making) Allocator.Error!?u64 {
        const look = making.look() +% self.lost;
        for (self.looks.items) |*known| if (known.entity == entity and known.rule == rule) {
            const changes = known.look != look;
            const restless = changes and known.changed;
            known.* = .{ .entity = entity, .rule = rule, .look = look, .changed = changes, .seen = self.frame };
            return if (restless) null else look;
        };
        try self.looks.append(allocator, .{ .entity = entity, .rule = rule, .look = look, .seen = self.frame });
        return look;
    }

    /// Whether one gather can draw `count` more, wherever they come from.
    pub fn holds(self: *const Growth, renderer: *const WorldRenderer, count: usize) bool {
        return self.picks.items.len + count <= self.most_picks and renderer.instances.items.len + count <= kept_gather.max_instances;
    }

    /// Draw `patch` from its rows, or from this frame's own instances when there
    /// is no room for it among them. The gather `holds` it.
    pub fn draw(self: *Growth, renderer: *WorldRenderer, patch: Patch, making: *const Making, look: u64) !void {
        const first = try self.rowsOf(renderer, patch, making, look) orelse fresh: {
            const next: u32 = @intCast(renderer.instances.items.len);
            try making.compose(renderer, patch.placed[0..patch.count]);
            self.has_fresh = true;
            break :fresh kept_draws.fresh_bit | next;
        };
        if (making.share != 0) self.leaning = true;
        for (try self.picks.addManyAsSlice(renderer.allocator, patch.count), 0..) |*pick, index| pick.* = first + @as(u32, @intCast(index));
    }

    /// The first of the rows `patch` has, written now when they are not what it
    /// looks like; null when there is no room for them.
    fn rowsOf(self: *Growth, renderer: *WorldRenderer, patch: Patch, making: *const Making, look: u64) !?u32 {
        const rows = patch.rows;
        rows.drawn = self.frame;
        if (rows.first) |first| if (rows.look == look) return first;
        const first = rows.first orelse try self.room(renderer, @intCast(patch.placed.len)) orelse return null;
        rows.first = first;
        self.scratch.clearRetainingCapacity();
        try self.scratch.ensureTotalCapacity(renderer.allocator, patch.placed.len);
        for (patch.placed) |*place| self.scratch.appendAssumeCapacity(making.keptOf(place));
        self.gather.?.writeRows(first, self.scratch.items);
        rows.look = look;
        self.written += patch.placed.len;
        return first;
    }

    fn room(self: *Growth, renderer: *WorldRenderer, count: u32) !?u32 {
        const allocator = renderer.allocator;
        if (try self.ranges.take(allocator, count)) |first| return first;
        const wanted = @max(std.math.ceilPowerOfTwoAssert(usize, @as(usize, self.ranges.size) + count), least_rows);
        const size: u32 = @intCast(@min(wanted, self.most_rows));
        if (size > self.ranges.size) {
            if (self.gather == null) self.gather = .init(renderer.device, renderer.queue);
            if (!self.gather.?.growRows(self.ranges.size, size)) self.lost += 1;
            try self.ranges.grow(allocator, size);
            if (try self.ranges.take(allocator, count)) |first| return first;
        }
        self.full = true;
        return null;
    }

    /// The rows of a cell with `count` places are free again.
    pub fn letGo(self: *Growth, rows: *Rows, count: usize) void {
        if (rows.first) |first| self.ranges.give(first, @intCast(count));
        rows.* = .{};
    }

    /// The same, when the last frame drew none of them.
    pub fn letGoOfOld(self: *Growth, rows: *Rows, count: usize) void {
        if (rows.drawn + 1 < self.frame) self.letGo(rows, count);
    }

    /// The renderer's next draw is of the picks from `first` on, all of one mesh
    /// whose box is `bounds`.
    pub fn note(self: *Growth, renderer: *const WorldRenderer, first: usize, bounds: ?culling.Box) Allocator.Error!void {
        try self.lots.append(renderer.allocator, .{
            .draw = @intCast(renderer.draws.items.len),
            .first = @intCast(first),
            .count = @intCast(self.picks.items.len - first),
            .bounds = bounds,
            .leans = self.leaning,
        });
        self.leans = self.leans or self.leaning;
        self.leaning = false;
    }

    /// Whether the GPU also says where what the wind leans was on the last frame,
    /// for the motion vectors of what moved (`velocity_pass.zig`): nothing on the
    /// CPU knows where any of it is.
    fn followsLeaning(self: *const Growth, renderer: *const WorldRenderer) bool {
        const air = &renderer.height_scatter.air;
        return renderer.velocity_frame and renderer.follows_all and self.leans and !std.meta.eql(air[0], air[1]);
    }

    /// Tell this frame's draws where their instances will be, once it is known
    /// whether any are hidden (`Hiding.testing`).
    pub fn settle(self: *Growth, renderer: *WorldRenderer) !void {
        if (self.picks.items.len == 0) return;
        if (self.gather == null) self.gather = .init(renderer.device, renderer.queue);
        const gather = &self.gather.?;
        const all = renderer.drawsAllMotion();
        const target = gather.target(self.picks.items.len, all or self.followsLeaning(renderer));
        const testing = renderer.hiding.testing;
        const arguments = if (testing) (try gather.hiding(renderer.allocator)).target(self.lots.items.len) else null;
        for (self.lots.items, 0..) |*lot, index| {
            const command = &renderer.draws.items[lot.draw];
            command.instance_buffer = target.instances;
            command.previous_buffer = if (all or lot.leans) target.before else null;
            command.instance_offset = lot.first;
            if (!testing) continue;
            const run = kept_hide.Run.of(command, lot.bounds, lot.first, lot.count);
            try self.runs.append(renderer.allocator, run);
            if (!run.flags.tested) continue;
            command.seen_args = arguments;
            command.seen_at = kept_hide.Hider.argumentsAt(index);
        }
    }

    /// Put this frame's picks where its draws look for them, what `pyramid`
    /// hides after the rest. The frame's own instances are uploaded.
    pub fn encode(self: *Growth, renderer: *WorldRenderer, encoder: wgpu.WGPUCommandEncoder, pyramid: ?wgpu.WGPUBindGroup) !void {
        try self.gather.?.encode(renderer.allocator, encoder, .{
            .name = "kept_growth",
            .rows = null,
            .picks = self.picks.items,
            .fresh = renderer.instance_buffer,
            .fresh_capacity = renderer.instance_capacity,
            .fresh_before = if (renderer.drawsAllMotion()) renderer.mesh_velocity.?.previous else null,
            .fresh_models = if (!self.followsLeaning(renderer)) null else if (self.has_fresh) renderer.instance_previous.items else &.{},
            .air = renderer.height_scatter.air,
            .hide = if (pyramid) |group| .{ .pyramid = group, .runs = self.runs.items } else null,
        });
    }
};

test {
    _ = @import("kept_growth_render_tests.zig");
}
