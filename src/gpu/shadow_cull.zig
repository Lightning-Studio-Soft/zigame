//! **The kept shadow maps on the GPU** (docs/RENDERING.md → "Kept shadow
//! maps"): draws the passes `gpu/world_shadows.zig` planned. Every part of a map
//! that is drawn again is a view of its own: a compute pass tests the kept draws
//! against it (`shaders/shadow_cull.wgsl`) and writes down, draw by draw, the
//! rows that throw a shadow there, and the pass then draws those and no others,
//! from where every kept row's instance is anyway (`gpu/kept_gather.zig`). Where a
//! frame has few to look at, the CPU does that in less time than the pass takes to
//! begin (`most_few`).
//!
//! A pass fills its part first: with the far end, or, where moving casters were
//! over ones that stand still, from the map's back.
const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const compute = @import("compute.zig");
const constants = @import("constants.zig");
const culling = @import("culling.zig");
const downfall = @import("downfall.zig");
const forward = @import("forward_pipeline.zig");
const kept_draws = @import("kept_draws.zig");
const kept_gather = @import("kept_gather.zig");
const passes = @import("passes.zig");
const pipeline_share = @import("pipeline_share.zig");
const shadow_casters = @import("shadow_casters.zig");
const shadow_keep = @import("shadow_keep.zig");
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;

const Allocator = std.mem.Allocator;
const Mat = math.Mat;
const DrawCommand = forward.DrawCommand;
const Growing = kept_gather.Growing;
const InstanceData = @import("gpu_types.zig").InstanceData;
const Rect = shadow_keep.Rect;
const label = kept_gather.label;

const cull_source = @embedFile("../shaders/shadow_cull.wgsl");
const kept_source = @embedFile("../shaders/shadow_kept.wgsl");
const restore_source = @embedFile("../shaders/shadow_restore.wgsl");

/// `@workgroup_size` in the shader.
const group_size = 64;
const argument_words = 5;
/// One uniform of a view or a light, at the offset alignment every device has.
const slot_stride = 256;
/// Words of lists one frame may fill: a storage buffer binding on any device.
const most_listed = (128 << 20) / 4;
/// So many looks at a caster, one for each view it may be in, the CPU takes in a
/// frame in less time than it takes to record the GPU's pass and the draws counted by it.
const most_few = 1024;

/// `Run` in the shader, field for field: one kept draw's casters.
const Run = extern struct {
    first: u32,
    bounded: u32,
    _: [2]u32 = @splat(0),
    middle: [4]f32 = @splat(0),
    size: [4]f32 = @splat(0),
};

/// `View` in the shader.
const View = extern struct {
    planes: [6][4]f32,
    first: u32,
    count: u32,
    listed: u32,
    arguments: u32,
};

/// The casters of one layer: which of `casters` they are, and their draws.
const Section = struct {
    first: u32 = 0,
    count: u32 = 0,
    first_run: u32 = 0,
    run_count: u32 = 0,
};

/// One draw of a section.
const Lot = struct {
    draw: DrawCommand,
    /// Its rows in a view's list: where they begin, and how many at most.
    first: u32,
    count: u32,
    /// Its mesh has a box, so each of its rows has one in the world.
    bounded: bool,
};

/// Casters that lie next to each other in the list, looked at together before
/// the GPU looks at each: a map's part mostly holds few of a world's.
const group_casters = 256;

/// Casters of a section, one after another.
const Range = struct { first: u32, count: u32 };

/// Whose shadow a pass draws: the sun's, or a light's by its place in the
/// frame's list. Its time is told under that light (`gpu/passes.zig`, `ofLight`).
pub const Whose = union(enum) { nobody, sun, light: u32 };

/// Which map a pass draws, and which picture of it.
pub const Target = struct {
    view: wgpu.WGPUTextureView,
    /// The back to fill it from (`Fill.restore`), as one layer.
    back: wgpu.WGPUTextureView = null,
    name: []const u8,
    whose: Whose = .nobody,
    /// The list of a GPU-driven draw's casters (`forward.indirect_shadow_lists`).
    list: u32,
    depth: forward.MapDepth = .whole,
};

pub const Fill = enum { nothing, far, restore };

/// One part of a map, drawn with one matrix.
pub const Piece = struct {
    matrix: Mat,
    rect: Rect,
    /// The map it is part of: how many texels wide, and where in its target.
    side: u32,
    at: [2]u32 = .{ 0, 0 },
    fill: Fill,
    /// What is drawn there.
    /// `things`: what moves, without the coats (the sun's map as the hair asks it).
    /// `undercoats`: nothing but those.
    layer: enum { none, still, moving, things, undercoats },
};

pub const Pass = struct {
    target: Target,
    /// Nothing of the map stays: the whole of it is cleared first.
    clear: bool,
    first: u32,
    count: u32,
    /// The lists of one round are filled and drawn before those of the next,
    /// which takes their place (`Drawer.prepare`).
    round: u32 = 0,
    /// The rain's map (`gpu/world_downfall.zig`), which no light looks into: of
    /// the frame's own casters neither the skinned ones nor the crowds.
    from_above: bool = false,
};

/// Whether a buffer that only grows has been too large for long.
pub const Slack = struct {
    /// The most that was needed since it was last looked at.
    peak: usize = 0,
    age: u32 = 0,

    /// `needed` items were, of the `capacity` there is room for. Once in `rest`
    /// calls it answers with the room to make the buffer anew with, if half of
    /// it was enough all that time: so it does not shrink and grow by turns.
    pub fn note(self: *Slack, needed: usize, capacity: usize, rest: u32) ?usize {
        self.peak = @max(self.peak, needed);
        self.age += 1;
        if (self.age < rest) return null;
        const peak = self.peak;
        self.* = .{};
        if (capacity == 0) return null;
        // No buffer is made smaller than this (`Growing.ensure`).
        const least = if (peak == 0) 0 else @max(peak, 256);
        return if (least * 2 <= capacity) peak else null;
    }
};

/// The planned passes of a frame. All of it in the frame's arena.
pub const Work = struct {
    drawer: *Drawer,
    passes: std.ArrayList(Pass) = .empty,
    pieces: std.ArrayList(Piece) = .empty,
    /// What the frame itself draws and moves: with each, where it is.
    movers: []Mover = &.{},
    /// Where each piece's casters are put (`Drawer.prepare`).
    laid: []Laid = &.{},
    /// How many pieces have any to look for.
    views: u32 = 0,
    /// The CPU looked for them: the lists are written, and no pass has to fill them.
    sorted_here: bool = false,
    /// Every kept row's instance as it is now, on the GPU; there when `views` is.
    rows: ?*const Growing = null,
    /// What of each layer of the sun's map is drawn, in the texels of the light's plane.
    sun: [constants.MAX_SUN_CASCADES]shadow_keep.Region = @splat(.none),
    /// For the fog's blocks, one by one: where in it something changed since the window's frame before, or null, all
    /// of it may be another. That is less than `sun` where a mirror drew over it in between.
    sun_other: [constants.MAX_SUN_CASCADES]?[]const shadow_keep.Rect = @splat(null),
    /// And where something moves.
    sun_moving: [constants.MAX_SUN_CASCADES][]const shadow_keep.Rect = @splat(&.{}),

    pub const Mover = struct {
        /// A gathered scatter batch uses a direct draw too, but belongs to
        /// the still layer until its caster footprint changes.
        still: bool = false,
        draw: DrawCommand,
        box: ?culling.Box,
    };
};

/// Where a piece's casters were put, once its view is laid out.
const Laid = struct {
    slot: u32,
    listed: u32 = 0,
    arguments: u32 = 0,
    /// The casters it may hold, and the first of their views, one for each.
    ranges: []const Range = &.{},
    view: u32 = 0,
    /// How many of each draw's casters are in the list, where the CPU wrote it.
    counts: ?[]const u32 = null,
};

pub const Drawer = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    cull: wgpu.WGPUComputePipeline,
    cull_layout: wgpu.WGPUBindGroupLayout,
    rows_layout: wgpu.WGPUBindGroupLayout,
    back_layout: wgpu.WGPUBindGroupLayout,
    /// The shadow passes' own group 0, the pipeline's.
    light_layout: wgpu.WGPUBindGroupLayout,
    /// The material of a caster with holes.
    material_layout: wgpu.WGPUBindGroupLayout,
    fill: wgpu.WGPURenderPipeline,
    /// For the lights' maps.
    kept: KeptPipelines,
    /// For the maps a hair asks, made with the first of them.
    short_kept: ?KeptPipelines = null,

    casters: Growing = .{},
    runs: Growing = .{},
    listed: Growing = .{},
    listed_slack: Slack = .{},
    /// Frames after which `listed` is made smaller when it can be; fewer in a test.
    rest: u32 = shadow_keep.back_rest,
    arguments: Growing = .{},
    views: Growing = .{},
    lights: Growing = .{},
    lights_group: wgpu.WGPUBindGroup = null,

    /// What `casters` and `runs` were made from (`Casters.members`).
    members: ?u64 = null,
    sections: [2]Section = @splat(.{}),
    lots: std.ArrayList(Lot) = .empty,
    /// Around each `group_casters` of those that stand still.
    groups: std.ArrayList(culling.Box) = .empty,
    /// The triangles of the casters that stand still.
    triangles: u64 = 0,
    /// Words of lists a round may fill; less in a test.
    most_listed: usize = most_listed,
    /// Looks at a caster that are left to the CPU; none in a test of the GPU's.
    few: usize = most_few,
    /// The row of each caster in `casters`.
    known: std.ArrayList(u32) = .empty,
    /// How many views and passes were ever drawn: what a test asserts stands
    /// still when the world does.
    drawn_passes: u64 = 0,
    drawn_views: u64 = 0,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, light_layout: wgpu.WGPUBindGroupLayout, material_layout: wgpu.WGPUBindGroupLayout) Drawer {
        var view_entry = kept_gather.layout(0, wgpu.WGPUBufferBindingType_Uniform);
        view_entry.buffer.hasDynamicOffset = @intFromBool(true);
        view_entry.buffer.minBindingSize = @sizeOf(View);
        const cull_layout = layoutOf(device, "shadow_cull", &.{
            view_entry,
            kept_gather.layout(1, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
            kept_gather.layout(2, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
            kept_gather.layout(3, wgpu.WGPUBufferBindingType_ReadOnlyStorage),
            kept_gather.layout(4, wgpu.WGPUBufferBindingType_Storage),
            kept_gather.layout(5, wgpu.WGPUBufferBindingType_Storage),
        });
        var rows_entry = kept_gather.layout(0, wgpu.WGPUBufferBindingType_ReadOnlyStorage);
        rows_entry.visibility = wgpu.WGPUShaderStage_Vertex;
        const rows_layout = layoutOf(device, "shadow_rows", &.{rows_entry});
        var back_entry = std.mem.zeroes(wgpu.WGPUBindGroupLayoutEntry);
        back_entry.visibility = wgpu.WGPUShaderStage_Fragment;
        back_entry.texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Depth, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) };
        const back_layout = layoutOf(device, "shadow_back", &.{back_entry});

        const cull_module = moduleOf(device, "shadow_cull", cull_source);
        defer pipeline_share.releaseShaderModule(cull_module);
        const cull_pipeline_layout = pipelineLayoutOf(device, "shadow_cull", &.{cull_layout});
        defer pipeline_share.releasePipelineLayout(cull_pipeline_layout);
        const kept_module = moduleOf(device, "shadow_kept", kept_source);
        defer pipeline_share.releaseShaderModule(kept_module);
        return .{
            .device = device,
            .queue = queue,
            .cull_layout = cull_layout,
            .rows_layout = rows_layout,
            .back_layout = back_layout,
            .light_layout = light_layout,
            .material_layout = material_layout,
            .cull = pipeline_share.computePipeline(device, &.{
                .nextInChain = null,
                .label = label("shadow_cull"),
                .layout = cull_pipeline_layout,
                .compute = .{ .nextInChain = null, .module = cull_module, .entryPoint = label("cull"), .constantCount = 0, .constants = null },
            }),
            .fill = depthPipeline(device, "shadow_fill", &.{}, kept_module, "vs_fill", null, false, true, .whole),
            .kept = .of(device, light_layout, rows_layout, back_layout, material_layout, .whole),
        };
    }

    pub fn deinit(self: *Drawer, allocator: Allocator) void {
        if (self.lights_group != null) wgpu.wgpuBindGroupRelease(self.lights_group);
        inline for (.{ &self.casters, &self.runs, &self.listed, &self.arguments, &self.views, &self.lights }) |buffer| buffer.deinit();
        self.lots.deinit(allocator);
        self.known.deinit(allocator);
        self.groups.deinit(allocator);
        pipeline_share.releaseComputePipeline(self.cull);
        pipeline_share.releaseRenderPipeline(self.fill);
        self.kept.release();
        if (self.short_kept) |*kept| kept.release();
        inline for (.{ self.cull_layout, self.rows_layout, self.back_layout }) |layout| pipeline_share.releaseBindGroupLayout(layout);
        self.* = undefined;
    }

    /// Bring the casters up to the table's: written again only when another set
    /// of rows throws a shadow, not when one of them moved.
    pub fn sync(self: *Drawer, allocator: Allocator, arena: Allocator, table: *const kept_draws.Kept) Allocator.Error!void {
        const throwers = &table.throwers;
        if (self.members) |known| if (known == throwers.members) return;
        self.members = null;
        self.lots.clearRetainingCapacity();
        self.triangles = 0;
        const total = throwers.still + throwers.restless.items.len;
        const casters = try arena.alloc([2]u32, total);
        var runs: std.ArrayList(Run) = .empty;
        // Two calls and no loop: in a Debug build on Linux, Zig's own code generator runs the second round of
        // a loop over the two as the first one again.
        const standing = try self.fillSection(.still, allocator, arena, table, casters, &runs, 0);
        _ = try self.fillSection(.restless, allocator, arena, table, casters, &runs, standing);
        _ = self.casters.ensure(self.device, "shadow_casters", wgpu.WGPUBufferUsage_Storage, @sizeOf([2]u32), casters.len);
        self.casters.write(self.queue, std.mem.sliceAsBytes(casters));
        _ = self.runs.ensure(self.device, "shadow_runs", wgpu.WGPUBufferUsage_Storage, @sizeOf(Run), runs.items.len);
        self.runs.write(self.queue, std.mem.sliceAsBytes(runs.items));
        try self.known.resize(allocator, total);
        for (self.known.items, casters) |*row, caster| row.* = caster[0];
        const still = casters[self.sections[0].first..][0..self.sections[0].count];
        const boxes = throwers.rows.items(.box);
        try self.groups.resize(allocator, (still.len + group_casters - 1) / group_casters);
        for (self.groups.items, 0..) |*group, index| {
            group.* = .{ .min = @splat(std.math.inf(f32)), .max = @splat(-std.math.inf(f32)) };
            const first = index * group_casters;
            for (still[first..@min(first + group_casters, still.len)]) |caster| {
                const anywhere = culling.Box{ .min = @splat(-std.math.inf(f32)), .max = @splat(std.math.inf(f32)) };
                const box = if (runs.items[caster[1]].bounded != 0) &boxes[caster[0]] else &anywhere;
                for (0..3) |axis| {
                    // A number that is none counts as anywhere.
                    group.min[axis] = if (box.min[axis] >= group.min[axis]) group.min[axis] else if (std.math.isNan(box.min[axis])) -std.math.inf(f32) else box.min[axis];
                    group.max[axis] = if (box.max[axis] <= group.max[axis]) group.max[axis] else if (std.math.isNan(box.max[axis])) std.math.inf(f32) else box.max[axis];
                }
            }
        }
        self.members = throwers.members;
    }

    /// The casters of one layer, batch after batch, into `casters` from `first` on. Returns how many there are.
    fn fillSection(self: *Drawer, comptime layer: shadow_casters.Layer, allocator: Allocator, arena: Allocator, table: *const kept_draws.Kept, casters: [][2]u32, runs: *std.ArrayList(Run), first: u32) Allocator.Error!u32 {
        const throwers = &table.throwers;
        const batches = table.batches.items;
        const batch_of = table.rows.items(.batch);
        const layers = throwers.rows.items(.layer);
        const first_run: u32 = @intCast(runs.items.len);
        const counts = try arena.alloc(u32, batches.len);
        @memset(counts, 0);
        if (layer == .restless) {
            for (throwers.restless.items) |row| counts[batch_of[row]] += 1;
        } else {
            for (layers, 0..) |is, row| if (is == .still) {
                counts[batch_of[row]] += 1;
            };
        }
        var at: u32 = 0;
        for (batches, counts) |*batch, *count| {
            const held = count.*;
            // From here on: where the batch's next caster goes.
            count.* = at;
            if (held == 0) continue;
            var run = Run{ .first = at, .bounded = @intFromBool(batch.bounds != null) };
            if (batch.bounds) |box| for (0..3) |axis| {
                run.middle[axis] = (box.min[axis] + box.max[axis]) * 0.5;
                run.size[axis] = (box.max[axis] - box.min[axis]) * 0.5;
            };
            try runs.append(arena, run);
            try self.lots.append(allocator, .{ .draw = batch.draw, .first = at, .count = held, .bounded = batch.bounds != null });
            if (layer == .still) self.triangles += @as(u64, held) * (cornersOf(&batch.draw) / 3);
            at += held;
        }
        // The batches in use, numbered as their runs are.
        const run_of = try arena.alloc(u32, batches.len);
        var number: u32 = first_run;
        for (run_of, 0..) |*run, batch| {
            run.* = number;
            const next = if (batch + 1 < counts.len) counts[batch + 1] else at;
            if (next > counts[batch]) number += 1;
        }
        const into = casters[first..][0..at];
        const put = struct {
            fn put(places: []u32, batch: u32, to: [][2]u32, caster: [2]u32) void {
                to[places[batch]] = caster;
                places[batch] += 1;
            }
        }.put;
        if (layer == .restless) {
            for (throwers.restless.items) |row| put(counts, batch_of[row], into, .{ row, run_of[batch_of[row]] });
        } else {
            for (layers, 0..) |is, row| if (is == .still) {
                put(counts, batch_of[row], into, .{ @intCast(row), run_of[batch_of[row]] });
            };
        }
        self.sections[if (layer == .still) 0 else 1] = .{ .first = first, .count = at, .first_run = first_run, .run_count = @as(u32, @intCast(runs.items.len)) - first_run };
        return at;
    }

    /// The casters `piece` may hold.
    fn rangesOf(self: *const Drawer, arena: Allocator, piece: *const Piece) Allocator.Error![]const Range {
        const section = self.sectionOf(piece) orelse return &.{};
        // Those that move are few, and elsewhere every frame.
        if (piece.layer != .still) return arena.dupe(Range, &.{.{ .first = 0, .count = section.count }});
        const planes = shadow_keep.volumeOf(piece.matrix, piece.rect, piece.side);
        var ranges: std.ArrayList(Range) = .empty;
        for (self.groups.items, 0..) |*group, index| {
            if (isOutside(&planes, group)) continue;
            const first: u32 = @intCast(index * group_casters);
            const count = @min(group_casters, section.count - first);
            if (ranges.items.len > 0) {
                const last = &ranges.items[ranges.items.len - 1];
                if (last.first + last.count == first) {
                    last.count += count;
                    continue;
                }
            }
            try ranges.append(arena, .{ .first = first, .count = count });
        }
        return ranges.items;
    }

    fn sectionOf(self: *const Drawer, piece: *const Piece) ?*const Section {
        const section = &self.sections[
            switch (piece.layer) {
                .none, .undercoats => return null,
                .still => 0,
                .moving, .things => 1,
            }
        ];
        return if (section.count > 0) section else null;
    }

    /// Lay `work` out and write what its passes read, before `encode` records
    /// them. What is too much for one buffer of lists goes in rounds. `boxes`: around
    /// each kept row that throws a shadow, in the world.
    pub fn prepare(self: *Drawer, arena: Allocator, work: *Work, boxes: []const culling.Box) Allocator.Error!void {
        const most = self.most_listed;
        const pieces = work.pieces.items;
        const laid = try arena.alloc(Laid, pieces.len);
        var arguments: std.ArrayList(u32) = .empty;
        const lights = try arena.alloc([slot_stride]u8, pieces.len);
        var views: std.ArrayList([slot_stride]u8) = .empty;
        var listed: usize = 0;
        var fullest: usize = 0;
        var looks: usize = 0;
        var round: u32 = 0;
        var rounds: std.ArrayList(Pass) = .empty;
        for (work.passes.items) |*whole| {
            try rounds.append(arena, whole.*);
            rounds.items[rounds.items.len - 1].round = round;
            for (whole.first..whole.first + whole.count) |index| {
                const ranges = try self.rangesOf(arena, &pieces[index]);
                laid[index] = .{ .slot = @intCast(index), .ranges = ranges };
                if (ranges.len == 0) continue;
                const section = self.sectionOf(&pieces[index]).?;
                if (listed > 0 and listed + section.count > most) {
                    listed = 0;
                    round += 1;
                    // The rest of the pass, over what it drew so far.
                    const begun = &rounds.items[rounds.items.len - 1];
                    const done: u32 = @as(u32, @intCast(index)) - begun.first;
                    var rest = begun.*;
                    rest.first += done;
                    rest.count -= done;
                    rest.round = round;
                    if (done == 0) begun.* = rest else {
                        begun.count = done;
                        rest.clear = false;
                        try rounds.append(arena, rest);
                    }
                }
                laid[index].listed = @intCast(listed);
                listed += section.count;
                looks += section.count;
                fullest = @max(fullest, listed);
            }
        }
        work.passes = rounds;
        work.sorted_here = looks <= self.few and round == 0;
        const lists = try arena.alloc(u32, if (work.sorted_here) fullest else 0);
        @memset(lists, 0);
        for (pieces, laid, lights) |*piece, *place, *light| {
            light.* = @splat(0);
            const matrix = math.matToBytes(piece.matrix);
            @memcpy(light[0..matrix.len], &matrix);
            if (place.ranges.len == 0) continue;
            const section = self.sectionOf(piece).?;
            if (work.sorted_here) {
                place.counts = try self.sortHere(arena, piece, section, boxes, lists[place.listed..][0..section.count]);
                work.views += 1;
                continue;
            }
            place.view = @intCast(views.items.len);
            place.arguments = @intCast(arguments.items.len);
            for (place.ranges) |range| {
                var bytes: [slot_stride]u8 = @splat(0);
                const view = View{
                    .planes = shadow_keep.volumeOf(piece.matrix, piece.rect, piece.side),
                    .first = section.first + range.first,
                    .count = range.count,
                    .listed = place.listed,
                    // The runs are numbered through both layers.
                    .arguments = place.arguments -% section.first_run *% argument_words,
                };
                @memcpy(bytes[0..@sizeOf(View)], std.mem.asBytes(&view));
                try views.append(arena, bytes);
            }
            for (self.lots.items[section.first_run..][0..section.run_count]) |*lot| {
                try arguments.appendSlice(arena, &.{ cornersOf(&lot.draw), 0, 0, 0, 0 });
            }
        }
        work.laid = laid;
        if (!work.sorted_here) work.views = @intCast(views.items.len);
        if (self.lights.ensure(self.device, "shadow_lights", wgpu.WGPUBufferUsage_Uniform, slot_stride, @max(lights.len, 1)) or self.lights_group == null) {
            if (self.lights_group != null) wgpu.wgpuBindGroupRelease(self.lights_group);
            const entries = [_]wgpu.WGPUBindGroupEntry{kept_gather.entry(0, self.lights.handle, 64)};
            self.lights_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("shadow_lights"), .layout = self.light_layout, .entryCount = 1, .entries = &entries });
        }
        self.lights.write(self.queue, std.mem.sliceAsBytes(lights));
        self.settleLists(fullest);
        if (work.views == 0) return;
        self.roomForLists(fullest);
        if (work.sorted_here) return self.listed.write(self.queue, std.mem.sliceAsBytes(lists));
        _ = self.arguments.ensure(self.device, "shadow_arguments", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_Indirect, @sizeOf(u32), arguments.items.len);
        self.arguments.write(self.queue, std.mem.sliceAsBytes(arguments.items));
        _ = self.views.ensure(self.device, "shadow_views", wgpu.WGPUBufferUsage_Uniform, slot_stride, views.items.len);
        self.views.write(self.queue, std.mem.sliceAsBytes(views.items));
    }

    /// What the GPU's pass does for a view, here: writes each draw's casters that may be in
    /// `piece` into `list`, and returns how many those are. A box in the world is wider than
    /// the turned one the pass looks at, and a caster drawn for nothing touches no texel.
    fn sortHere(self: *const Drawer, arena: Allocator, piece: *const Piece, section: *const Section, boxes: []const culling.Box, list: []u32) Allocator.Error![]const u32 {
        const planes = shadow_keep.volumeOf(piece.matrix, piece.rect, piece.side);
        const rows = self.known.items[section.first..][0..section.count];
        const counts = try arena.alloc(u32, section.run_count);
        for (self.lots.items[section.first_run..][0..section.run_count], counts) |*lot, *count| {
            count.* = 0;
            for (rows[lot.first..][0..lot.count]) |row| {
                if (lot.bounded and isOutside(&planes, &boxes[row])) continue;
                list[lot.first + count.*] = row;
                count.* += 1;
            }
        }
        return counts;
    }

    fn roomForLists(self: *Drawer, count: usize) void {
        _ = self.listed.ensure(self.device, "shadow_listed", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_Vertex, @sizeOf(u32), count);
    }

    /// A frame filled `needed` words of lists. What a crowded frame once took is
    /// given back when the frames after it do with less than half.
    pub fn settleLists(self: *Drawer, needed: usize) void {
        const room = self.listed_slack.note(needed, self.listed.capacity, self.rest) orelse return;
        self.listed.deinit();
        self.listed = .{};
        if (room > 0) self.roomForLists(room);
    }

    /// Record the passes of `work` into `encoder`. `pipeline` draws what is not kept.
    pub fn encode(self: *Drawer, encoder: wgpu.WGPUCommandEncoder, work: *const Work, pipeline: *const forward.ForwardPipeline) void {
        const pieces = work.pieces.items;
        const laid = work.laid;
        const rows = work.rows;
        var rows_group: wgpu.WGPUBindGroup = null;
        defer if (rows_group != null) wgpu.wgpuBindGroupRelease(rows_group);
        if (work.views > 0) {
            const rows_entries = [_]wgpu.WGPUBindGroupEntry{kept_gather.entry(0, rows.?.handle, rows.?.capacity * @sizeOf(InstanceData))};
            rows_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("shadow_rows"), .layout = self.rows_layout, .entryCount = 1, .entries = &rows_entries });
            self.drawn_views += work.views;
        }
        if (work.views > 0 and !work.sorted_here) {
            const entries = [_]wgpu.WGPUBindGroupEntry{
                kept_gather.entry(0, self.views.handle, @sizeOf(View)),
                kept_gather.entry(1, rows.?.handle, rows.?.capacity * @sizeOf(InstanceData)),
                kept_gather.entry(2, self.casters.handle, wgpu.WGPU_WHOLE_SIZE),
                kept_gather.entry(3, self.runs.handle, wgpu.WGPU_WHOLE_SIZE),
                kept_gather.entry(4, self.listed.handle, wgpu.WGPU_WHOLE_SIZE),
                kept_gather.entry(5, self.arguments.handle, wgpu.WGPU_WHOLE_SIZE),
            };
            const group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("shadow_cull"), .layout = self.cull_layout, .entryCount = entries.len, .entries = &entries });
            defer wgpu.wgpuBindGroupRelease(group);
            var first: usize = 0;
            while (first < work.passes.items.len) {
                const round = work.passes.items[first].round;
                var end = first;
                while (end < work.passes.items.len and work.passes.items[end].round == round) end += 1;
                const drawn = work.passes.items[first..end];
                self.cullFor(encoder, drawn, laid, group);
                for (drawn) |*planned| self.encodePass(encoder, planned, pieces[planned.first..][0..planned.count], laid[planned.first..][0..planned.count], work.movers, rows_group, pipeline);
                first = end;
            }
        } else for (work.passes.items) |*planned| self.encodePass(encoder, planned, pieces[planned.first..][0..planned.count], laid[planned.first..][0..planned.count], work.movers, rows_group, pipeline);
    }

    /// Fill the lists of what `drawn` draws.
    fn cullFor(self: *Drawer, encoder: wgpu.WGPUCommandEncoder, drawn: []const Pass, laid: []const Laid, group: wgpu.WGPUBindGroup) void {
        const pass = passes.beginCompute(encoder, &.{ .nextInChain = null, .label = label("shadow_cull"), .timestampWrites = null });
        wgpu.wgpuComputePassEncoderSetPipeline(pass, self.cull);
        for (drawn) |*planned| for (laid[planned.first..][0..planned.count]) |*place| {
            for (place.ranges, 0..) |range, index| {
                var offset: u32 = @intCast((place.view + index) * slot_stride);
                wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 1, &offset);
                wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, (range.count + group_size - 1) / group_size, 1, 1);
            }
        };
        wgpu.wgpuComputePassEncoderEnd(pass);
        wgpu.wgpuComputePassEncoderRelease(pass);
    }

    fn encodePass(self: *Drawer, encoder: wgpu.WGPUCommandEncoder, planned: *const Pass, pieces: []const Piece, laid: []const Laid, movers: []const Work.Mover, rows_group: wgpu.WGPUBindGroup, pipeline: *const forward.ForwardPipeline) void {
        self.drawn_passes += 1;
        switch (planned.target.whose) {
            .nobody => {},
            .sun => passes.ofSun(),
            .light => |index| passes.ofLight(index),
        }
        defer passes.ofNobody();
        const attachment = wgpu.WGPURenderPassDepthStencilAttachment{
            .view = planned.target.view,
            .depthLoadOp = if (planned.clear) wgpu.WGPULoadOp_Clear else wgpu.WGPULoadOp_Load,
            .depthStoreOp = wgpu.WGPUStoreOp_Store,
            .depthClearValue = 1.0,
            .depthReadOnly = @intFromBool(false),
            .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
            .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
            .stencilClearValue = 0,
            .stencilReadOnly = @intFromBool(true),
        };
        const pass = passes.beginRender(encoder, &.{
            .nextInChain = null,
            .label = label(planned.target.name),
            .colorAttachmentCount = 0,
            .colorAttachments = null,
            .depthStencilAttachment = &attachment,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        });
        defer passes.endRender(pass);
        const kept = self.keptFor(planned.target.depth);
        // Only the sun's own maps are filled with nothing: a pass of a hair's maps clears them whole.
        std.debug.assert(planned.target.depth == .whole or for (pieces) |*piece| {
            if (piece.fill == .far) break false;
        } else true);
        var back_group: wgpu.WGPUBindGroup = null;
        defer if (back_group != null) wgpu.wgpuBindGroupRelease(back_group);
        // Every part is filled before anything is drawn: one's casters may not
        // be wiped out by the next one's filling.
        for (pieces) |*piece| {
            if (piece.fill == .nothing) continue;
            setWindow(pass, piece);
            wgpu.wgpuRenderPassEncoderSetPipeline(pass, if (piece.fill == .far) self.fill else kept.restore);
            if (piece.fill == .restore) {
                if (back_group == null) {
                    var entry = std.mem.zeroes(wgpu.WGPUBindGroupEntry);
                    entry.textureView = planned.target.back;
                    back_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &.{ .nextInChain = null, .label = label("shadow_back"), .layout = self.back_layout, .entryCount = 1, .entries = &entry });
                }
                wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, back_group, 0, null);
            }
            wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        }
        for (pieces, laid) |*piece, *place| {
            if (piece.layer == .none) continue;
            setWindow(pass, piece);
            var offset = place.slot * slot_stride;
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.lights_group, 1, &offset);
            if (place.ranges.len > 0) self.drawSection(pass, self.sectionOf(piece).?, place, rows_group, pipeline, kept, planned.from_above);
            var current: wgpu.WGPURenderPipeline = null;
            for (movers) |*mover| {
                if (mover.still != (piece.layer == .still)) continue;
                if (piece.layer == .things and mover.draw.fur) continue;
                if (if (planned.from_above) !downfall.stopsRain(&mover.draw) else mover.draw.lets_light) continue;
                if (mover.box) |box| if (shadow_keep.rectOf(box, piece.matrix, piece.side, piece.rect) == null) continue;
                if (piece.layer == .undercoats) {
                    if (mover.draw.fur and mover.draw.cast_shadows) pipeline.fur.encodeUndercoat(pipeline, pass, &mover.draw);
                } else pipeline.encodeShadowDraw(pass, &mover.draw, planned.target.list, planned.target.depth, &current);
            }
        }
    }

    /// What draws into maps of that kind.
    pub fn keptFor(self: *Drawer, depth: forward.MapDepth) *const KeptPipelines {
        if (depth == .whole) return &self.kept;
        if (self.short_kept == null) self.short_kept = .of(self.device, self.light_layout, self.rows_layout, self.back_layout, self.material_layout, depth);
        return &self.short_kept.?;
    }

    fn drawSection(self: *Drawer, pass: wgpu.WGPURenderPassEncoder, section: *const Section, place: *const Laid, rows_group: wgpu.WGPUBindGroup, pipeline: *const forward.ForwardPipeline, kept: *const KeptPipelines, from_above: bool) void {
        var current: wgpu.WGPURenderPipeline = null;
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, rows_group, 0, null);
        for (self.lots.items[section.first_run..][0..section.run_count], 0..) |*lot, index| {
            const draw = &lot.draw;
            if (draw.lets_light and !from_above) continue;
            const counted = if (place.counts) |counts| counts[index] else null;
            if (counted == 0) continue;
            const wanted = if (draw.alpha_cutoff > 0) kept.cutout else kept.plain;
            if (wanted != current) wgpu.wgpuRenderPassEncoderSetPipeline(pass, wanted);
            current = wanted;
            if (draw.alpha_cutoff > 0) wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, draw.material_bind_group orelse pipeline.default_material_bind_group, 0, null);
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * @sizeOf(Vertex));
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 1, self.listed.handle, @as(u64, place.listed + lot.first) * @sizeOf(u32), @as(u64, lot.count) * @sizeOf(u32));
            const at = (@as(u64, place.arguments) + index * argument_words) * @sizeOf(u32);
            if (draw.index_buffer) |indices| {
                wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, indices, wgpu.WGPUIndexFormat_Uint32, 0, @as(u64, draw.index_count) * @sizeOf(u32));
                if (counted) |count| wgpu.wgpuRenderPassEncoderDrawIndexed(pass, draw.index_count, count, 0, 0, 0) else wgpu.wgpuRenderPassEncoderDrawIndexedIndirect(pass, self.arguments.handle, at);
            } else if (counted) |count| wgpu.wgpuRenderPassEncoderDraw(pass, draw.vertex_count, count, 0, 0) else wgpu.wgpuRenderPassEncoderDrawIndirect(pass, self.arguments.handle, at);
        }
    }
};

/// Whether `box` is wholly on the outer side of one of `planes`, for sure.
fn isOutside(planes: *const [6][4]f32, box: *const culling.Box) bool {
    for (planes) |plane| {
        var distance = plane[3];
        var size = @abs(plane[3]);
        for (0..3) |axis| {
            if (plane[axis] == 0) continue;
            const along = plane[axis] * (if (plane[axis] > 0) box.max[axis] else box.min[axis]);
            distance += along;
            size += @abs(along);
        }
        if (distance < -(size * 4e-6 + 1e-4)) return true;
    }
    return false;
}

fn setWindow(pass: wgpu.WGPURenderPassEncoder, piece: *const Piece) void {
    const rect = piece.rect;
    const side: f32 = @floatFromInt(piece.side);
    wgpu.wgpuRenderPassEncoderSetViewport(pass, @floatFromInt(piece.at[0]), @floatFromInt(piece.at[1]), side, side, 0, 1);
    wgpu.wgpuRenderPassEncoderSetScissorRect(pass, piece.at[0] + @as(u32, @intCast(rect.x0)), piece.at[1] + @as(u32, @intCast(rect.y0)), @intCast(rect.x1 - rect.x0), @intCast(rect.y1 - rect.y0));
}

fn cornersOf(draw: *const DrawCommand) u32 {
    return if (draw.index_buffer != null) draw.index_count else draw.vertex_count;
}

fn layoutOf(device: wgpu.WGPUDevice, name: []const u8, entries: []const wgpu.WGPUBindGroupLayoutEntry) wgpu.WGPUBindGroupLayout {
    return pipeline_share.bindGroupLayout(device, &.{ .nextInChain = null, .label = label(name), .entryCount = entries.len, .entries = entries.ptr });
}

fn pipelineLayoutOf(device: wgpu.WGPUDevice, name: []const u8, layouts: []const wgpu.WGPUBindGroupLayout) wgpu.WGPUPipelineLayout {
    return pipeline_share.pipelineLayout(device, &.{ .nextInChain = null, .label = label(name), .bindGroupLayoutCount = layouts.len, .bindGroupLayouts = layouts.ptr });
}

fn moduleOf(device: wgpu.WGPUDevice, name: []const u8, source: []const u8) wgpu.WGPUShaderModule {
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = label(source),
    };
    return pipeline_share.shaderModule(device, &.{ .nextInChain = @ptrCast(&wgsl), .label = label(name) });
}

/// What draws the casters that stand still into maps of one kind, and what stands in the back of a map.
const KeptPipelines = struct {
    plain: wgpu.WGPURenderPipeline,
    cutout: wgpu.WGPURenderPipeline,
    restore: wgpu.WGPURenderPipeline,

    fn of(device: wgpu.WGPUDevice, light: wgpu.WGPUBindGroupLayout, rows: wgpu.WGPUBindGroupLayout, back: wgpu.WGPUBindGroupLayout, material: wgpu.WGPUBindGroupLayout, map: forward.MapDepth) KeptPipelines {
        const module = moduleOf(device, "shadow_kept", kept_source);
        defer pipeline_share.releaseShaderModule(module);
        const back_module = moduleOf(device, "shadow_restore", restore_source);
        defer pipeline_share.releaseShaderModule(back_module);
        return .{
            .plain = depthPipeline(device, "shadow_kept", &.{ light, rows }, module, "vs_shadow_kept", null, true, false, map),
            .cutout = depthPipeline(device, "shadow_kept_cutout", &.{ light, rows, material }, module, "vs_shadow_kept", "fs_shadow_cutout", true, false, map),
            .restore = depthPipeline(device, "shadow_restore", &.{back}, back_module, "vs_restore", "fs_restore", false, true, map),
        };
    }

    fn release(self: *const KeptPipelines) void {
        inline for (.{ self.plain, self.cutout, self.restore }) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
    }
};

/// A depth-only pipeline: `meshes` draws a mesh with one row's number an
/// instance, else there are no vertex buffers. `always` writes whatever was there.
fn depthPipeline(device: wgpu.WGPUDevice, name: []const u8, layouts: []const wgpu.WGPUBindGroupLayout, module: wgpu.WGPUShaderModule, vertex: []const u8, fragment: ?[]const u8, meshes: bool, always: bool, map: forward.MapDepth) wgpu.WGPURenderPipeline {
    const layout = pipelineLayoutOf(device, name, layouts);
    defer pipeline_share.releasePipelineLayout(layout);
    const vertex_attributes = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 12, .shaderLocation = 1 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x2, .offset = 24, .shaderLocation = 2 },
    };
    const row_attributes = [_]wgpu.WGPUVertexAttribute{.{ .format = wgpu.WGPUVertexFormat_Uint32, .offset = 0, .shaderLocation = 3 }};
    const buffers = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(Vertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = vertex_attributes.len, .attributes = &vertex_attributes },
        .{ .arrayStride = @sizeOf(u32), .stepMode = wgpu.WGPUVertexStepMode_Instance, .attributeCount = row_attributes.len, .attributes = &row_attributes },
    };
    const face = wgpu.WGPUStencilFaceState{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep };
    const depth = wgpu.WGPUDepthStencilState{
        .nextInChain = null,
        .format = map.format(),
        .depthWriteEnabled = @intFromBool(true),
        .depthCompare = if (always) wgpu.WGPUCompareFunction_Always else wgpu.WGPUCompareFunction_Less,
        .stencilFront = face,
        .stencilBack = face,
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
        // The bias is `pbr.wgsl`'s, as for every shadow pipeline.
        .depthBias = 0,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };
    const stage = wgpu.WGPUFragmentState{ .nextInChain = null, .module = module, .entryPoint = label(fragment orelse ""), .constantCount = 0, .constants = null, .targetCount = 0, .targets = null };
    return pipeline_share.renderPipeline(device, &.{
        .nextInChain = null,
        .label = label(name),
        .layout = layout,
        .vertex = .{ .nextInChain = null, .module = module, .entryPoint = label(vertex), .constantCount = 0, .constants = null, .bufferCount = if (meshes) buffers.len else 0, .buffers = &buffers },
        .primitive = .{ .nextInChain = null, .topology = wgpu.WGPUPrimitiveTopology_TriangleList, .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined, .frontFace = wgpu.WGPUFrontFace_CCW, .cullMode = wgpu.WGPUCullMode_None, .unclippedDepth = @intFromBool(false) },
        .depthStencil = &depth,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = if (fragment == null) null else &stage,
    });
}

test {
    _ = @import("shadow_cull_tests.zig");
}
