//! **What hides what** (docs/RENDERING.md → "What hides what"), with nothing to
//! mark: a frame first draws the few meshes that cover the most of its picture,
//! depth only, and whatever is behind them is not drawn at all. Everything is
//! worked out within the frame, so nothing is late and nothing pops in, and the
//! picture is the one with nothing hidden. Methods of `WorldRenderer`,
//! re-declared there:
//!
//! - `beginHiding`, once the camera is known and before anything is collected:
//!   whether this frame hides, and what the last frames did;
//! - `chooseAmongPicks` (or `chooseAmongPending`, for a frame collected anew),
//!   once the opaque draws are in order: what to hide behind;
//! - `layOutOnGpu`, before the first pass: the occluders' depth and its pyramid
//!   (`gpu/depth_pyramid.zig`), the kept draws tested and gathered
//!   (`gpu/kept_gather.zig`) and what grows on the ground (`gpu/kept_growth.zig`),
//!   then the crowds (`gpu/crowd_draw.zig`).
//!
//! The main pass starts from that depth, so what is behind an occluder is not
//! shaded either. It is never drawn for that alone: the draws go nearest first,
//! and little is shaded twice.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const culling = @import("culling.zig");
const depth_pyramid = @import("depth_pyramid.zig");
const forward = @import("forward_pipeline.zig");
const gpu_types = @import("gpu_types.zig");
const kept_draws = @import("kept_draws.zig");
const kept_gather = @import("kept_gather.zig");
const kept_hide = @import("kept_hide.zig");
const occluder_choice = @import("occluder_choice.zig");
const submit = @import("submit.zig");
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;

const Allocator = std.mem.Allocator;
const Mat = math.Mat;
const InstanceData = gpu_types.InstanceData;

/// A mesh is asked whether it hides something when it reaches this share of the
/// picture's height from its middle.
const least_reach = 1.0 / 32.0;
/// And when it covers this share of the picture.
const least_cover = 1.0 / 2000.0;
/// The occluders may have this many triangles, or this share of what they could
/// hide, up to the last number.
const least_budget = 65_536;
const budget_share = 8;
const most_budget = 1 << 20;

pub const Mode = enum {
    /// Where it pays (`Judge`).
    auto,
    always,
    never,
};

/// Whether hiding pays in this view: it is tried, kept up while it does, and
/// after it did not, tried again now and then. Only time depends on the answer.
pub const Judge = struct {
    /// Frames left before the next try.
    resting: u32 = 0,

    /// How long a view that hid too little is left alone.
    pub const rest = 30;

    /// How many triangles hiding has to save in a picture of `pixels`; one with
    /// fewer in all is drawn as it is. What hiding costs goes by the picture:
    /// about 0.10 ms and 0.03 ms more for each million pixels, from 960 × 540 to
    /// 3840 × 2160. What it saves goes by the triangle: half a millisecond for
    /// each million that are not drawn (docs/RENDERING.md → "What hides what").
    pub fn least(pixels: f32) u64 {
        return 200_000 + @as(u64, @intFromFloat(pixels / 16));
    }

    pub fn tries(self: *Judge) bool {
        if (self.resting == 0) return true;
        self.resting -= 1;
        return false;
    }

    /// What a frame that tried it hid, in a picture of `pixels`.
    pub fn heard(self: *Judge, hidden: kept_hide.Hidden, pixels: f32) void {
        self.resting = if (hidden.triangles < least(pixels)) rest else 0;
    }
};

/// What `WorldRenderer` keeps for hiding, and what this frame made of it.
pub const Hiding = struct {
    pyramid: depth_pyramid.DepthPyramid,
    mode: Mode = .auto,
    judge: Judge = .{},

    /// How many pixels the picture has.
    pixels: f32 = 0,
    /// What the last frame that answered hid: `shares` together, the kept
    /// draws' and what grows on the ground's.
    hidden: kept_hide.Hidden = .{},
    shares: [2]kept_hide.Hidden = @splat(.{}),

    // ── This frame ──
    /// What the main pass draws through; null when nothing is hidden.
    view: ?occluder_choice.View = null,
    /// What 1.0's motion vectors are drawn through where that is not the same:
    /// without TAA's shift. Those that follow everything use the main pass's own.
    steady: ?Mat = null,
    /// A crowd may be tested, and the kept draws may.
    crowds: bool = false,
    draws: bool = false,
    /// The fog spares its cells behind the occluders (`air_seen.zig`).
    fog: bool = false,
    /// The kept draws are.
    testing: bool = false,

    occluders: []const depth_pyramid.Occluder = &.{},
    places: []const depth_pyramid.Place = &.{},
    runs: []const kept_hide.Run = &.{},
    asked: []const kept_hide.Asked = &.{},

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Hiding {
        return .{ .pyramid = .init(device, queue) };
    }

    pub fn deinit(self: *Hiding) void {
        self.pyramid.deinit();
        self.* = undefined;
    }

    /// `kept_draws.View.large` for this frame.
    pub fn large(self: *const Hiding) ?f32 {
        const view = self.view orelse return null;
        // The clip-space y of a metre upwards, one metre away.
        const up = [3]f32{ view.view_proj[0][1], view.view_proj[1][1], view.view_proj[2][1] };
        const length = @sqrt(up[0] * up[0] + up[1] * up[1] + up[2] * up[2]);
        return if (length > 0) 2 * least_reach / length else null;
    }
};

/// Whether this frame hides anything, seen through `view_proj` (the main pass's
/// own matrix) on `width` by `height` pixels, the size of that pass's depth;
/// `steady` is the camera without the frame's shift.
pub fn beginHiding(self: *WorldRenderer, world: *const World, view_proj: Mat, steady: Mat, width: u32, height: u32) void {
    const hiding = &self.hiding;
    hiding.view = null;
    hiding.steady = null;
    hiding.crowds = false;
    hiding.draws = false;
    hiding.fog = false;
    hiding.testing = false;
    hiding.occluders = &.{};
    hiding.places = &.{};
    hiding.runs = &.{};
    hiding.asked = &.{};
    if (self.capturing or self.cull_view == null or width == 0 or height == 0) return;
    hiding.pixels = @as(f32, @floatFromInt(width)) * @as(f32, @floatFromInt(height));
    hearHidden(self, false);
    hiding.crowds = self.crowd_hiz and self.crowd_gpu_driven and world.entitiesWith(components.Crowd).len > 0;
    hiding.draws = self.keep_draws and switch (hiding.mode) {
        .always => true,
        .never => false,
        .auto => hiding.judge.tries(),
    };
    if (self.air) |*state| hiding.fog = hiding.mode != .never and state.air.asksForHiders();
    if (!hiding.crowds and !hiding.draws and !hiding.fog) return;
    hiding.view = .{ .view_proj = view_proj, .width = @floatFromInt(width), .height = @floatFromInt(height) };
    if (self.drawsAllMotion() and !std.mem.eql(u8, std.mem.asBytes(&view_proj), std.mem.asBytes(&steady))) hiding.steady = steady;
}

/// Take in what the GPU has answered of the frames before; `wait` for it.
pub fn hearHidden(self: *WorldRenderer, wait: bool) void {
    const hiding = &self.hiding;
    const hiders = hidersOf(self);
    // A frame's answers come together: all of them first, then what they say.
    for (hiders) |hider| if (hider) |known| known.poll(wait);
    var heard = false;
    for (hiders, &hiding.shares) |hider, *share| {
        const known = hider orelse continue;
        share.* = known.hear(&self.kept.table, noteBehind) orelse continue;
        heard = true;
    }
    if (!heard) return;
    hiding.hidden = hiding.shares[0].plus(hiding.shares[1]);
    hiding.judge.heard(hiding.hidden, hiding.pixels);
}

/// Whose answers `Hiding.shares` are.
fn hidersOf(self: *WorldRenderer) [2]?*kept_hide.Hider {
    var hiders: [2]?*kept_hide.Hider = @splat(null);
    for ([_]*?kept_gather.Gather{ &self.kept.gather, &self.height_scatter.growth.gather }, &hiders) |gather, *hider| {
        const known = if (gather.*) |*one| one else continue;
        hider.* = if (known.hider) |*one| one else null;
    }
    return hiders;
}

/// This frame tests none of what `Hiding.shares[share]` is of: all of it is
/// seen, whatever earlier frames are still to say.
fn hideNone(self: *WorldRenderer, share: usize) void {
    const hiding = &self.hiding;
    hiding.shares[share] = .{};
    hiding.hidden = hiding.shares[0].plus(hiding.shares[1]);
    if (hidersOf(self)[share]) |hider| hider.forget();
}

fn noteBehind(table: *kept_draws.Kept, row: u32, hidden: bool) void {
    if (row >= table.rows.len) return;
    const flags = &table.rows.items(.flags)[row];
    if (flags.used) flags.behind = hidden;
}

// ─── What to hide behind ────────────────────────────────────────────────────

const Choosing = struct {
    const Source = struct { draw: *const forward.DrawCommand, instance: *const InstanceData };

    arena: Allocator,
    view: *const occluder_choice.View,
    candidates: std.ArrayList(occluder_choice.Candidate) = .empty,
    /// By `Candidate.id`.
    sources: std.ArrayList(Source) = .empty,

    fn consider(self: *Choosing, draw: *const forward.DrawCommand, instance: *const InstanceData, bounds: culling.Box) Allocator.Error!void {
        const pixels = self.view.pixels(&placed(bounds, instance));
        if (!(pixels >= self.view.area() * least_cover)) return;
        try self.candidates.append(self.arena, .{ .pixels = pixels, .triangles = trianglesOf(draw), .id = @intCast(self.sources.items.len) });
        try self.sources.append(self.arena, .{ .draw = draw, .instance = instance });
    }

    /// The chosen ones, those of one mesh side by side.
    fn settle(self: *Choosing, hiding: *Hiding, could_hide: u64) Allocator.Error!void {
        const chosen = occluder_choice.choose(self.candidates.items, self.view, .{
            .triangles = @intCast(std.math.clamp(could_hide / budget_share, least_budget, most_budget)),
        });
        const Mesh = struct { vertices: wgpu.WGPUBuffer, indices: ?wgpu.WGPUBuffer, both_sides: bool };
        var meshes: std.AutoArrayHashMapUnmanaged(Mesh, u32) = .empty;
        const mesh_of = try self.arena.alloc(u32, chosen.len);
        for (chosen, mesh_of) |candidate, *mesh| {
            const draw = self.sources.items[candidate.id].draw;
            const slot = try meshes.getOrPut(self.arena, .{ .vertices = draw.vertex_buffer, .indices = draw.index_buffer, .both_sides = draw.double_sided });
            if (!slot.found_existing) slot.value_ptr.* = 0;
            slot.value_ptr.* += 1;
            mesh.* = @intCast(slot.index);
        }
        const occluders = try self.arena.alloc(depth_pyramid.Occluder, meshes.count());
        var first: u32 = 0;
        for (occluders, meshes.values()) |*occluder, count| {
            occluder.first = first;
            occluder.count = 0;
            first += count;
        }
        const places = try self.arena.alloc(depth_pyramid.Place, chosen.len);
        for (chosen, mesh_of) |candidate, mesh| {
            const source = self.sources.items[candidate.id];
            const occluder = &occluders[mesh];
            const draw = source.draw;
            occluder.* = .{
                .vertex_buffer = draw.vertex_buffer,
                .vertex_count = draw.vertex_count,
                .index_buffer = draw.index_buffer,
                .index_count = draw.index_count,
                .double_sided = draw.double_sided,
                .first = occluder.first,
                .count = occluder.count + 1,
            };
            places[occluder.first + occluder.count - 1] = source.instance.model_c0 ++ source.instance.model_c1 ++ source.instance.model_c2 ++ source.instance.model_c3;
        }
        hiding.occluders = occluders;
        hiding.places = places;
    }
};

fn trianglesOf(draw: *const forward.DrawCommand) u32 {
    return kept_hide.cornersOf(draw) / 3;
}

/// A mesh's box where its instance stands.
fn placed(bounds: culling.Box, instance: *const InstanceData) occluder_choice.Box {
    const columns = [3][4]f32{ instance.model_c0, instance.model_c1, instance.model_c2 };
    var out = occluder_choice.Box{ .center = instance.model_c3[0..3].*, .axes = undefined };
    for (columns, &out.axes, bounds.min, bounds.max) |column, *axis, low, high| {
        for (0..3) |part| {
            out.center[part] += column[part] * (low + high) * 0.5;
            axis[part] = column[part] * (high - low) * 0.5;
        }
    }
    return out;
}

/// Choose among the picks marked as large (`kept_draws.large_bit`), whose marks
/// go, and settle whether the picks are tested. `triangles` are the picture's.
pub fn chooseAmongPicks(self: *WorldRenderer, arena: Allocator, ids: []u32, triangles: u64) Allocator.Error!void {
    const table = &self.kept.table;
    if (!table.marking) return;
    const hiding = &self.hiding;
    const crowds = trianglesOfCrowds(self);
    const enough = hiding.mode == .always or triangles >= Judge.least(hiding.pixels);
    const testing = hiding.draws and enough;
    const wanted = testing or hiding.fog or (hiding.crowds and self.crowd_draw.waiting());
    var choosing = Choosing{ .arena = arena, .view = if (hiding.view) |*view| view else return };
    var asked: std.ArrayList(kept_hide.Asked) = .empty;
    var behind: usize = 0;
    const rows = table.rows.slice();
    const flags = rows.items(.flags);
    for (ids, 0..) |*id, place| {
        if (id.* & kept_draws.large_bit == 0) continue;
        id.* &= ~kept_draws.large_bit;
        if (!wanted) continue;
        if (id.* & kept_draws.fresh_bit != 0) {
            const item = &self.opaque_pending.items[id.* & ~kept_draws.fresh_bit];
            try choosing.consider(&item.draw, &item.instance, item.bounds.?);
            continue;
        }
        const row = id.*;
        if (testing) {
            try asked.append(arena, .{ .place = @intCast(place), .name = row });
            // Behind another it hides nothing the other does not.
            if (flags[row].behind) {
                behind += 1;
                continue;
            }
        }
        const batch = &table.batches.items[rows.items(.batch)[row]];
        try choosing.consider(&batch.draw, &rows.items(.instance)[row], rows.items(.making)[row].bounds.?);
    }
    if (!wanted) return;
    try choosing.settle(hiding, (if (testing) triangles else 0) + crowds);
    hiding.testing = testing and hiding.occluders.len > 0;

    hiding.asked = asked.items;
    if (!testing or hiding.testing) return;
    // Nothing to hide behind. What the ones that are gone hid may be, in the
    // next frame; with none of those either there is nothing to try.
    for (asked.items) |item| flags[item.name].behind = false;
    if (behind == 0) hiding.judge.heard(.{}, hiding.pixels);
}

/// The same for a frame whose opaque draws were all collected anew: only a
/// crowd is tested then, and the fog's cells.
pub fn chooseAmongPending(self: *WorldRenderer, arena: Allocator) Allocator.Error!void {
    const hiding = &self.hiding;
    if (!hiding.fog and (!hiding.crowds or !self.crowd_draw.waiting())) return;
    var choosing = Choosing{ .arena = arena, .view = if (hiding.view) |*view| view else return };
    for (self.opaque_pending.items) |*item| {
        if (item.draw.holes or !depth_pyramid.isOccluder(&item.draw)) continue;
        try choosing.consider(&item.draw, &item.instance, item.bounds orelse continue);
    }
    try choosing.settle(hiding, trianglesOfCrowds(self));
}

/// The triangles of the crowds, as many as the last frames counted.
fn trianglesOfCrowds(self: *const WorldRenderer) u64 {
    var sum: u64 = 0;
    for (self.draws.items) |*draw| {
        if (draw.indirect != null) sum += @as(u64, draw.instance_count) * trianglesOf(draw);
    }
    return sum;
}

// ─── On the GPU ─────────────────────────────────────────────────────────────

/// Everything the GPU works out before the first pass draws, recorded for the
/// frame's passes to follow (`ForwardPipeline.begun`); `laidOut` once they are
/// submitted. The frame's own instances are uploaded.
pub fn layOutOnGpu(self: *WorldRenderer) !void {
    const hiding = &self.hiding;
    const growth = &self.height_scatter.growth;
    const grown = growth.picks.items.len > 0;
    if (!self.capturing) {
        if (!hiding.testing) hideNone(self, 0);
        if (!hiding.testing or !grown) hideNone(self, 1);
    }
    const crowds = self.crowd_draw.waiting();
    const laid = self.kept.gathering != null;
    const hides = hiding.occluders.len > 0 and (hiding.testing or (crowds and hiding.crowds and self.crowd_cull.enabled));
    const before_fog = hiding.occluders.len > 0 and hiding.fog;
    self.pipeline.depth_begun = false;
    var behind: ?wgpu.WGPUBindGroup = null;
    if (laid or grown or hides or before_fog) {
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .nextInChain = null, .label = label("lay_out") });
        errdefer {
            wgpu.wgpuCommandEncoderRelease(encoder);
            laidOut(self, false);
        }
        if (hides or before_fog) {
            const input = depth_pyramid.Input{
                .view_proj = hiding.view.?.view_proj,
                .occluders = hiding.occluders,
                .places = hiding.places,
                .depth_view = self.pipeline.depth_view,
                .depth_generation = self.pipeline.depth_generation,
                .width = self.pipeline.width,
                .height = self.pipeline.height,
                .beside = if (hiding.testing) self.lookBeside() else null,
            };
            if (hides) behind = hiding.pyramid.record(encoder, input) else hiding.pyramid.recordDepth(encoder, input);
            self.pipeline.depth_begun = true;
        }
        try self.gatherKept(encoder, if (hiding.testing) .{ .pyramid = behind.?, .runs = hiding.runs, .asked = hiding.asked } else null);
        if (grown) try growth.encode(self, encoder, if (hiding.testing) behind.? else null);
        if (!crowds) {
            self.pipeline.begun = encoder;
            return;
        }
        // The crowds are tested against the pyramid in a submission of their
        // own, which comes before the frame's.
        const arrived = submit.submitEncoderChecked(self.queue, encoder, "lay_out");
        if (!arrived) self.pipeline.depth_begun = false;
        laidOut(self, arrived);
    }
    if (!crowds) return;
    const crowds_began = self.work.begin(true);
    defer self.work.end(.drawn_crowds, crowds_began);
    self.crowd_draw.dispatch(if (hiding.crowds and self.crowd_cull.enabled) (behind orelse hiding.pyramid.noneGroup()) else hiding.pyramid.noneGroup());
}

/// What `layOutOnGpu` recorded was submitted, or else a GPU error dropped it
/// (docs/RENDERING.md → "GPU errors").
pub fn laidOut(self: *WorldRenderer, arrived: bool) void {
    if (self.kept.gather) |*gather| gather.sent(arrived);
    if (self.height_scatter.growth.gather) |*gather| gather.sent(arrived);
}

/// The look 1.0's motion vectors have, into the depth they are drawn over after.
pub fn lookBeside(self: *WorldRenderer) ?depth_pyramid.Beside {
    const steady = self.hiding.steady orelse return null;
    const velocity = self.meshVelocity();
    velocity.ensureSize(self.pipeline.width, self.pipeline.height);
    return .{ .view_proj = steady, .depth_view = velocity.depth_view.?, .depth_generation = velocity.generation };
}

fn label(text: []const u8) wgpu.WGPUStringView {
    return .{ .data = text.ptr, .length = text.len };
}

test {
    _ = @import("world_hiding_tests.zig");
}
