//! **An effect's particles on the graphics card** (docs/EFFECTS.md -> "How it
//! runs"): one buffer of particles for every effect a renderer shows, and the
//! passes that bring them up to where each effect is.
//!
//! It keeps no clock. An `Instance` carries the record of its last steps; what
//! was drawn before goes on from its own last step, and what is new, comes
//! late or was laid out anew starts from as far back as anything alive now can
//! have started. So a window that opens in the middle, a picture taken by
//! another renderer and a game that ran on without one all show the same.
//!
//! Work is handed out in blocks of 64 places. An emitter's blocks where
//! nothing can be alive (`Instance.stretchOf`) are not looked at, so room for
//! a burst costs nothing between the bursts.
const std = @import("std");
const wgpu = @import("wgpu");
const buffers = @import("effects_buffers.zig");
const pipeline_share = @import("pipeline_share.zig");
const submit = @import("submit.zig");
const definition_mod = @import("../effects/definition.zig");
const params = @import("../effects/params.zig");
const system_mod = @import("../effects/system.zig");
const instance_mod = @import("../effects/instance.zig");
const compile_mod = @import("../effects/compile.zig");
const curve_mod = @import("../effects/curve.zig");

const log = @import("../util/log.zig").scoped(.effects);

const Allocator = std.mem.Allocator;
const Growing = buffers.Growing;
const Ranges = buffers.Ranges;
const System = system_mod.System;
const Instance = instance_mod.Instance;

pub const shader_source = @embedFile("../shaders/effects_common.wgsl") ++ @embedFile("../shaders/effects_sim.wgsl");

/// Places the buffer holds at most: what a draw sorts by has 18 bits for them.
pub const max_places: u32 = 1 << 18;
const max_blocks = max_places / params.block_size;

/// Steps brought up one by one; what lies before them is run in longer ones.
const steps_one_by_one = 48;
const longer_steps = 16;
/// Frames an effect that is not shown keeps its places, unless one that is
/// shown needs them.
const frames_kept = 20;
/// A dynamic offset's step.
const run_stride = 256;

/// What the camera sees, for `collide: screen`.
pub const View = extern struct {
    view_proj: [16]f32,
    inverse: [16]f32,
    /// Where the camera is; 1 when the depth can be asked.
    eye: [4]f32,
    forward: [4]f32,
    /// Width and height of the depth, in pixels.
    size: [4]f32,

    /// No camera: `collide: screen` falls on the ground alone.
    pub const none: View = .{ .view_proj = @splat(0), .inverse = @splat(0), .eye = @splat(0), .forward = @splat(0), .size = .{ 1, 1, 0, 0 } };
};

const Block = extern struct { emitter: u32, first_step: u32, number: u32, pad: u32 = 0 };
const Run = extern struct { first_block: u32, nth_step: u32, pad: [2]u32 = .{ 0, 0 } };

comptime {
    std.debug.assert(@sizeOf(View) == 176);
    std.debug.assert(@sizeOf(Block) == 16);
}

/// An effect to be drawn.
pub const Guest = struct { system: u32, instance: *Instance };

const Key = struct { system: u32, effect: u64 };

/// Where one emitter of one effect lies.
pub const Slot = struct {
    /// Its record in the emitters' buffer; `none` when there is nothing to
    /// draw of it here.
    emitter: u32 = none,
    first_block: u32 = 0,
    blocks: u32 = 0,

    pub const none = std.math.maxInt(u32);

    pub fn firstPlace(self: *const Slot) u32 {
        return self.first_block * params.block_size;
    }
};

/// What is kept for one effect.
pub const Held = struct {
    variant: u64,
    layout: u32,
    slots: [definition_mod.max_parts]Slot = @splat(.{}),
    /// Some of it starts from a model's skin, as it lay at `models_version`;
    /// or that model is still being read, and nothing is run or drawn yet.
    on_models: bool = false,
    awaits: bool = false,
    models_version: u32 = 0,
    /// The step the particles are at.
    step: u32 = 0,
    /// Its places hold what another left there.
    stale: bool = true,
    seen: u64 = 0,
};

/// Whoever keeps the models that `shape: mesh` starts from
/// (`effects_surfaces.zig`).
pub const Models = struct {
    ctx: *anyopaque,
    /// The skin emitter `index` of `instance` starts from; its `first` counts
    /// from the start of `all`.
    surface: *const fn (ctx: *anyopaque, instance: *const Instance, index: usize) system_mod.Surface,
    /// Every place of every skin; it grows as they are asked for.
    all: *const fn (ctx: *anyopaque) []const params.SurfacePoint,
    /// Moves when what `surface` answered no longer holds.
    version: u32,
};

/// The curves of one file with its settings in, shared by all that play it.
const Tables = struct { first_row: u32, rows: u32, users: u32 };

/// One emitter's work this frame.
const Work = struct {
    generation: u8,
    pending: u32,
    emitter: u32,
    first_step: u32,
    first_block: u32,
    blocks: u32,
    stretch: instance_mod.Stretch,
    places: u32,

    fn before(_: void, left: Work, right: Work) bool {
        if (left.generation != right.generation) return left.generation < right.generation;
        if (left.pending != right.pending) return left.pending > right.pending;
        return left.emitter < right.emitter;
    }
};

const Pipelines = struct {
    layout: wgpu.WGPUBindGroupLayout,
    step: wgpu.WGPUComputePipeline,
    empty: wgpu.WGPUComputePipeline,

    fn init(device: wgpu.WGPUDevice) Pipelines {
        const stage = wgpu.WGPUShaderStage_Compute;
        const layout = buffers.layoutOf(device, "effects simulation", &.{
            buffers.binding(0, stage, .write),
            buffers.binding(1, stage, .read),
            buffers.binding(2, stage, .read),
            buffers.binding(3, stage, .read),
            buffers.binding(4, stage, .read),
            buffers.binding(5, stage, .read),
            buffers.binding(6, stage, .uniform),
            buffers.binding(7, stage, .depth),
            buffers.binding(8, stage, .moving_uniform),
        });
        const made = buffers.computePipelines(device, "effects simulation", shader_source, &.{layout}, &.{ "cs_step", "cs_empty" });
        return .{ .layout = layout, .step = made[0], .empty = made[1] };
    }

    fn deinit(self: *Pipelines) void {
        pipeline_share.releaseComputePipeline(self.step);
        pipeline_share.releaseComputePipeline(self.empty);
        pipeline_share.releaseBindGroupLayout(self.layout);
    }
};

/// What the last run did, for the overlay and the tests.
pub const Counts = struct {
    effects: u32 = 0,
    emitters: u32 = 0,
    /// Places looked at, and the ones the effects shown have.
    places_run: u32 = 0,
    places: u32 = 0,
    passes: u32 = 0,
    /// Effects there was no room for.
    refused: u32 = 0,
};

/// What the opaque pass left, and how often that texture has been made anew
/// (`ForwardPipeline.depth_generation`): the new one may lie where the old one
/// was, and who goes by its address alone reads one that is gone.
pub const Depth = struct {
    view: wgpu.WGPUTextureView,
    generation: u64 = 0,
};

pub const Simulation = struct {
    allocator: Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,

    pipelines: ?Pipelines = null,
    group: wgpu.WGPUBindGroup = null,
    group_depth: Depth = .{ .view = null },
    /// How often that was made.
    groups_made: u32 = 0,
    /// Stands in for the depth where nobody has one.
    no_depth: wgpu.WGPUTexture = null,
    no_depth_view: wgpu.WGPUTextureView = null,

    particles: Growing = .{ .label = "effects particles", .least = 1 << 18 },
    emitters: Growing = .{ .label = "effects emitters", .least = 16 * @sizeOf(params.Emitter) },
    steps: Growing = .{ .label = "effects steps" },
    blocks: Growing = .{ .label = "effects blocks" },
    tables: Growing = .{ .label = "effects curves", .least = 1 << 15 },
    points: Growing = .{ .label = "effects surface points" },
    /// How many places of skins `points` holds, and which.
    points_written: usize = 0,
    points_version: u32 = 0,
    /// Where `shape: mesh` finds its models; none starts from one point.
    models: ?Models = null,
    view: Growing = .{ .label = "effects view", .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .least = @sizeOf(View) },
    runs: Growing = .{ .label = "effects runs", .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .least = 16 * run_stride },

    places_taken: Ranges = .{},
    emitters_taken: Ranges = .{},
    rows_taken: Ranges = .{},
    held: std.AutoHashMapUnmanaged(Key, *Held) = .empty,
    /// Names, hashed, of the effects a log already says there was no room for.
    told: std.AutoHashMapUnmanaged(u64, void) = .empty,
    shared: std.AutoHashMapUnmanaged(u64, Tables) = .empty,

    /// What the buffers of the same names hold, to write them again when they
    /// grow; rewritten where `dirty` says so.
    emitter_data: std.ArrayList(params.Emitter) = .empty,
    row_data: std.ArrayList([curve_mod.table_size][4]f32) = .empty,
    emitters_dirty: Span = .{},
    rows_dirty: Span = .{},

    // This frame's lists.
    work: std.ArrayList(Work) = .empty,
    step_list: std.ArrayList(params.Step) = .empty,
    block_list: std.ArrayList(Block) = .empty,
    run_bytes: std.ArrayList(u8) = .empty,

    frame: u64 = 0,
    counts: Counts = .{},

    /// A stretch of an array that has to be sent.
    const Span = struct {
        first: usize = std.math.maxInt(usize),
        end: usize = 0,

        fn add(self: *Span, first: usize, count: usize) void {
            self.first = @min(self.first, first);
            self.end = @max(self.end, first + count);
        }
    };

    /// Nothing is made on the device before the first effect plays.
    pub fn init(allocator: Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Simulation {
        return .{ .allocator = allocator, .device = device, .queue = queue };
    }

    pub fn deinit(self: *Simulation) void {
        self.letGo();
        self.held.deinit(self.allocator);
        self.told.deinit(self.allocator);
        self.shared.deinit(self.allocator);
        self.places_taken.deinit(self.allocator);
        self.emitters_taken.deinit(self.allocator);
        self.rows_taken.deinit(self.allocator);
        self.emitter_data.deinit(self.allocator);
        self.row_data.deinit(self.allocator);
        self.work.deinit(self.allocator);
        self.step_list.deinit(self.allocator);
        self.block_list.deinit(self.allocator);
        self.run_bytes.deinit(self.allocator);
        if (self.no_depth_view) |view| wgpu.wgpuTextureViewRelease(view);
        if (self.no_depth) |texture| wgpu.wgpuTextureRelease(texture);
        if (self.pipelines) |*pipelines| pipelines.deinit();
        self.* = undefined;
    }

    /// Give back all its room on the card: whatever is drawn after this starts
    /// there from its record.
    pub fn letGo(self: *Simulation) void {
        var all = self.held.valueIterator();
        while (all.next()) |held| {
            self.leave(held.*);
            self.allocator.destroy(held.*);
        }
        self.held.clearRetainingCapacity();
        inline for (.{ "particles", "emitters", "steps", "blocks", "tables", "points", "view", "runs" }) |name| @field(self, name).deinit();
        if (self.group) |group| wgpu.wgpuBindGroupRelease(group);
        self.group = null;
    }

    /// Where the emitters of `guest` lie; null when it has no room here.
    pub fn find(self: *const Simulation, guest: Guest) ?*const Held {
        const held = self.held.get(keyOf(guest)) orelse return null;
        return if (held.awaits) null else held;
    }

    /// Whether there are effects that still hold places here.
    pub fn idle(self: *const Simulation) bool {
        return self.held.count() == 0;
    }

    /// Build what it runs with, before anything has to be run.
    pub fn prepare(self: *Simulation) void {
        if (self.pipelines == null) self.pipelines = Pipelines.init(self.device);
    }

    /// Bring the particles of `guests` up to where each is. The ones first in
    /// the list get their places first. `depth` is what the opaque pass left,
    /// for `collide: screen`.
    pub fn run(self: *Simulation, encoder: wgpu.WGPUCommandEncoder, guests: []const Guest, view: *const View, depth: ?Depth) error{OutOfMemory}!void {
        self.frame += 1;
        self.counts = .{};
        self.work.clearRetainingCapacity();
        self.step_list.clearRetainingCapacity();
        self.block_list.clearRetainingCapacity();
        self.run_bytes.clearRetainingCapacity();
        // What nobody drew for a while makes room first.
        _ = self.sweep(frames_kept);
        if (guests.len == 0) return;
        self.prepare();
        // Who is drawn now keeps its places, whoever else needs room.
        for (guests) |guest| if (self.held.get(keyOf(guest))) |held| {
            held.seen = self.frame;
        };

        for (guests) |guest| {
            const held = try self.seat(guest) orelse {
                self.counts.refused += 1;
                try self.tell(guest.instance);
                continue;
            };
            if (!held.awaits) try self.plan(guest.instance, held);
        }
        const empty_blocks = try self.planEmptying(guests);
        const most = try self.upload(guests, view);
        if (self.block_list.items.len == 0) return;
        self.dispatch(encoder, empty_blocks, most, depth);
    }

    // ─── Places ──────────────────────────────────────────────────────────────

    /// The places of `guest`, taken now when it has none; null when there is
    /// no room for it.
    fn seat(self: *Simulation, guest: Guest) error{OutOfMemory}!?*Held {
        const instance = guest.instance;
        const key = keyOf(guest);
        if (self.held.get(key)) |held| {
            const version = if (self.models) |*models| models.version else 0;
            const same_models = !held.on_models or !held.awaits and held.models_version == version;
            if (held.variant == instance.variant.id and held.layout == instance.layout and same_models) return held;
            // Another layout starts again from the record. A setting that only
            // changed a number keeps every particle where it is.
            const again = held.layout != instance.layout or !self.fits(held, instance);
            if (again) {
                self.leave(held);
                if (!try self.makeRoom(held, instance)) {
                    _ = self.held.remove(key);
                    self.allocator.destroy(held);
                    return null;
                }
            } else {
                self.releaseTables(held.variant);
                try self.describe(held, instance);
            }
            return held;
        }
        const held = try self.allocator.create(Held);
        errdefer self.allocator.destroy(held);
        held.* = .{ .variant = 0, .layout = 0, .seen = self.frame };
        try self.held.ensureUnusedCapacity(self.allocator, 1);
        if (!try self.makeRoom(held, instance)) {
            self.allocator.destroy(held);
            return null;
        }
        self.held.putAssumeCapacity(key, held);
        return held;
    }

    fn keyOf(guest: Guest) Key {
        return .{ .system = guest.system, .effect = guest.instance.seen_as };
    }

    /// `settle`, and where there are not enough places, once more without
    /// those of what is not drawn now.
    fn makeRoom(self: *Simulation, held: *Held, instance: *const Instance) error{OutOfMemory}!bool {
        if (try self.settle(held, instance)) return true;
        return self.sweep(0) and try self.settle(held, instance);
    }

    /// Say of each effect once that there was no room for it.
    fn tell(self: *Simulation, instance: *const Instance) error{OutOfMemory}!void {
        const name = instance.variant.name();
        const told = try self.told.getOrPut(self.allocator, std.hash.Wyhash.hash(0, name));
        if (told.found_existing) return;
        const wanted = instance.variant.compiled.roomFor(instance.definition());
        log.warn("{s} is not drawn: it wants room for {d} particles at once, and all effects of a picture together have {d}; lower a rate, a burst or a life, or give `most`", .{ name, wanted, max_places });
    }

    fn blocksFor(places: u32) u32 {
        return std.math.divCeil(u32, places, params.block_size) catch unreachable;
    }

    /// Whether what `instance` asks for now is what `held` has.
    fn fits(self: *const Simulation, held: *const Held, instance: *const Instance) bool {
        _ = self;
        const emitters = instance.variant.compiled.emitters;
        for (&held.slots, 0..) |*slot, index| {
            const wanted = if (index < emitters.len and onCard(instance, index)) blocksFor(instance.emitters[index].places) else 0;
            if (slot.blocks != wanted) return false;
        }
        return true;
    }

    /// Whether emitter `index` has places here: the card runs it, or it draws
    /// what the processor ran.
    fn onCard(instance: *const Instance, index: usize) bool {
        if (instance.emitters[index].places == 0) return false;
        if (!instance.variant.compiled.emitters[index].on_processor) return true;
        return instance.definition().emitters[index].draw == .sprite;
    }

    /// Take places for every emitter of `instance`. False, and nothing taken,
    /// when there are not enough.
    fn settle(self: *Simulation, held: *Held, instance: *const Instance) error{OutOfMemory}!bool {
        held.* = .{ .variant = 0, .layout = instance.layout, .seen = self.frame };
        const count = instance.variant.compiled.emitters.len;
        var wanted: u32 = 0;
        for (0..count) |index| {
            if (onCard(instance, index)) wanted += blocksFor(instance.emitters[index].places);
        }
        if (self.places_taken.taken + wanted > max_blocks) return false;
        errdefer self.leave(held);
        for (0..count) |index| {
            if (!onCard(instance, index)) continue;
            const blocks = blocksFor(instance.emitters[index].places);
            const first = try self.places_taken.take(self.allocator, blocks);
            held.slots[index] = .{ .first_block = first, .blocks = blocks };
            // Free room can lie in pieces that are each too small.
            if (first + blocks > max_blocks) {
                self.leave(held);
                return false;
            }
            held.slots[index].emitter = try self.emitters_taken.take(self.allocator, 1);
        }
        try self.describe(held, instance);
        return true;
    }

    /// Give back what `held` has.
    fn leave(self: *Simulation, held: *Held) void {
        for (&held.slots) |*slot| {
            if (slot.blocks > 0) self.places_taken.give(slot.first_block, slot.blocks);
            if (slot.emitter != Slot.none) self.emitters_taken.give(slot.emitter, 1);
            slot.* = .{};
        }
        self.releaseTables(held.variant);
        held.variant = 0;
    }

    fn releaseTables(self: *Simulation, variant: u64) void {
        const tables = self.shared.getPtr(variant) orelse return;
        tables.users -= 1;
        if (tables.users > 0) return;
        self.rows_taken.give(tables.first_row, tables.rows);
        _ = self.shared.remove(variant);
    }

    /// The first row of the curves of `instance`'s file, one more user of it.
    fn takeTables(self: *Simulation, instance: *const Instance) error{OutOfMemory}!u32 {
        const id = instance.variant.id;
        if (self.shared.getPtr(id)) |tables| {
            tables.users += 1;
            return tables.first_row;
        }
        const emitters = instance.variant.compiled.emitters;
        const rows: u32 = @intCast(@max(emitters.len, 1) * params.table_rows);
        try self.shared.ensureUnusedCapacity(self.allocator, 1);
        const first = try self.rows_taken.take(self.allocator, rows);
        errdefer self.rows_taken.give(first, rows);
        if (self.row_data.items.len < first + rows) try self.row_data.resize(self.allocator, first + rows);
        for (emitters, 0..) |*emitter, index| self.row_data.items[first + index * params.table_rows ..][0..params.table_rows].* = emitter.table;
        self.rows_dirty.add(first, rows);
        self.shared.putAssumeCapacity(id, .{ .first_row = first, .rows = rows, .users = 1 });
        return first;
    }

    /// Write the numbers of every emitter `held` has places for.
    fn describe(self: *Simulation, held: *Held, instance: *const Instance) error{OutOfMemory}!void {
        held.variant = 0;
        const first_row = try self.takeTables(instance);
        held.variant = instance.variant.id;
        held.layout = instance.layout;
        held.on_models = false;
        held.awaits = false;
        for (instance.variant.compiled.emitters, 0..) |*compiled, index| {
            const slot = &held.slots[index];
            if (slot.emitter == Slot.none) continue;
            var out = instance.emitterOf(index);
            out.places[0] = slot.firstPlace();
            out.refer[0] = first_row + @as(u32, @intCast(index)) * params.table_rows;
            if (compiled.parent) |above| out.parent[0] = held.slots[above].firstPlace();
            if (instance.definition().emitters[index].shape.kind == .mesh) if (self.models) |*models| {
                held.on_models = true;
                held.models_version = models.version;
                switch (models.surface(models.ctx, instance, index)) {
                    .pending => held.awaits = true,
                    .points => |skin| {
                        out.kinds[3] = skin.first;
                        out.contact[2] = @floatFromInt(skin.list.len);
                        for (out.extent[0..3], skin.scale) |*lane, scale| lane.* *= scale;
                    },
                }
            };
            if (self.emitter_data.items.len <= slot.emitter) try self.emitter_data.resize(self.allocator, slot.emitter + 1);
            self.emitter_data.items[slot.emitter] = out;
            self.emitters_dirty.add(slot.emitter, 1);
        }
    }

    /// Forget what was not drawn for more than `kept` pictures. False when
    /// there is no such thing.
    fn sweep(self: *Simulation, kept: u64) bool {
        var gone: [64]Key = undefined;
        var any = false;
        while (true) {
            var count: usize = 0;
            var all = self.held.iterator();
            while (all.next()) |entry| {
                if (entry.value_ptr.*.seen + kept >= self.frame) continue;
                gone[count] = entry.key_ptr.*;
                count += 1;
                if (count == gone.len) break;
            }
            for (gone[0..count]) |key| {
                const held = self.held.fetchRemove(key).?.value;
                self.leave(held);
                self.allocator.destroy(held);
            }
            any = any or count > 0;
            if (count < gone.len) return any;
        }
    }

    // ─── What has to be run ──────────────────────────────────────────────────

    /// Put what `instance` has not run yet on the list.
    fn plan(self: *Simulation, instance: *const Instance, held: *Held) error{OutOfMemory}!void {
        const compiled = instance.variant.compiled;
        self.counts.effects += 1;
        for (held.slots[0..compiled.emitters.len]) |*slot| self.counts.places += slot.blocks * params.block_size;
        const oldest = @max(instance.oldestStep(), instance.steps -| compiled.hold);
        if (held.step > instance.steps) held.stale = true;
        var from = held.step;
        if (held.stale or from < instance.oldestStep()) {
            held.stale = true;
            from = oldest;
        }
        held.step = instance.steps;
        const pending = instance.steps - from;
        if (pending == 0) return;
        // Far behind: the steps before the last ones in longer ones.
        const early = pending -| steps_one_by_one;
        const each = if (early > 0) std.math.divCeil(u32, early, longer_steps) catch unreachable else 0;
        const long = if (early > 0) std.math.divCeil(u32, early, each) catch unreachable else 0;
        const passes = long + (pending - early);
        for (compiled.emitters, 0..) |*emitter, index| {
            const slot = &held.slots[index];
            if (emitter.on_processor or slot.emitter == Slot.none) continue;
            const stretch = instance.stretchOf(index, from, instance.steps);
            if (stretch.count == 0) continue;
            const first_step: u32 = @intCast(self.step_list.items.len);
            try self.step_list.ensureUnusedCapacity(self.allocator, passes);
            var step = from;
            for (0..long) |_| {
                const count = @min(each, from + early - step);
                self.step_list.appendAssumeCapacity(instance.stepsOf(index, step, count));
                step += count;
            }
            while (step < instance.steps) : (step += 1) self.step_list.appendAssumeCapacity(instance.stepOf(index, step));
            try self.work.append(self.allocator, .{
                .generation = emitter.generation,
                .pending = passes,
                .emitter = slot.emitter,
                .first_step = first_step,
                .first_block = slot.first_block,
                .blocks = slot.blocks,
                .stretch = stretch,
                .places = instance.emitters[index].places,
            });
        }
    }

    /// The blocks that hold what somebody else left, first in the list; how
    /// many.
    fn planEmptying(self: *Simulation, guests: []const Guest) error{OutOfMemory}!u32 {
        for (guests) |guest| {
            const held = self.held.get(keyOf(guest)) orelse continue;
            if (!held.stale or held.awaits) continue;
            held.stale = false;
            for (held.slots[0..guest.instance.variant.compiled.emitters.len], guest.instance.variant.compiled.emitters) |*slot, *emitter| {
                if (slot.emitter == Slot.none or emitter.on_processor) continue;
                try self.block_list.ensureUnusedCapacity(self.allocator, slot.blocks);
                for (0..slot.blocks) |number| self.block_list.appendAssumeCapacity(.{ .emitter = slot.emitter, .first_step = 0, .number = @intCast(number) });
            }
        }
        return @intCast(self.block_list.items.len);
    }

    /// The blocks a stretch of a ring touches: one run of them, or two when it
    /// goes round the end.
    fn addBlocks(self: *Simulation, work: *const Work, first_step: u32) error{OutOfMemory}!void {
        const count = work.stretch.blockCount(work.places);
        try self.block_list.ensureUnusedCapacity(self.allocator, count);
        for (work.stretch.blocks(work.places)) |run_of| {
            for (run_of[0]..run_of[1]) |number| self.block_list.appendAssumeCapacity(.{ .emitter = work.emitter, .first_step = first_step, .number = @intCast(number) });
        }
        self.counts.places_run += count * params.block_size;
    }

    // ─── On to the card ──────────────────────────────────────────────────────

    /// Everything the run reads; how many steps the one with the most to run
    /// has. That is one of the card's own: what the processor runs may be
    /// further behind, and nothing here waits for it.
    fn upload(self: *Simulation, guests: []const Guest, view: *const View) error{OutOfMemory}!u32 {
        const queue = self.queue;
        var moved = self.particles.ensure(self.device, @as(u64, self.places_taken.end) * params.block_size * @sizeOf(params.Particle), queue);
        if (self.emitters.ensure(self.device, self.emitter_data.items.len * @sizeOf(params.Emitter), null)) {
            moved = true;
            self.emitters_dirty = .{ .first = 0, .end = self.emitter_data.items.len };
        }
        if (self.tables.ensure(self.device, self.row_data.items.len * @sizeOf([curve_mod.table_size][4]f32), null)) {
            moved = true;
            self.rows_dirty = .{ .first = 0, .end = self.row_data.items.len };
        }
        if (self.emitters_dirty.end > self.emitters_dirty.first) {
            const span = self.emitters_dirty;
            self.emitters.write(queue, span.first * @sizeOf(params.Emitter), std.mem.sliceAsBytes(self.emitter_data.items[span.first..span.end]));
            self.emitters_dirty = .{};
        }
        if (self.rows_dirty.end > self.rows_dirty.first) {
            const span = self.rows_dirty;
            self.tables.write(queue, span.first * @sizeOf([curve_mod.table_size][4]f32), std.mem.sliceAsBytes(self.row_data.items[span.first..span.end]));
            self.rows_dirty = .{};
        }
        const skins: []const params.SurfacePoint = if (self.models) |*models| models.all(models.ctx) else &.{};
        const skins_moved = self.points.ensure(self.device, skins.len * @sizeOf(params.SurfacePoint), null);
        const skins_version = if (self.models) |*models| models.version else 0;
        if (skins.len > 0 and (skins_moved or skins.len != self.points_written or skins_version != self.points_version)) {
            self.points.write(queue, 0, std.mem.sliceAsBytes(skins));
            self.points_written = skins.len;
            self.points_version = skins_version;
        }
        moved = skins_moved or moved;
        moved = self.view.ensure(self.device, @sizeOf(View), null) or moved;

        // The steps of one emitter end together with everybody's: those with
        // more to run begin earlier.
        std.mem.sortUnstable(Work, self.work.items, {}, Work.before);
        var most: u32 = 0;
        for (self.work.items) |*work| most = @max(most, work.pending);
        for (self.work.items) |*work| try self.addBlocks(work, work.first_step -% (most - work.pending));
        self.counts.emitters = @intCast(self.work.items.len);
        moved = self.steps.ensure(self.device, self.step_list.items.len * @sizeOf(params.Step), null) or moved;
        moved = self.blocks.ensure(self.device, self.block_list.items.len * @sizeOf(Block), null) or moved;
        self.steps.write(queue, 0, std.mem.sliceAsBytes(self.step_list.items));
        self.blocks.write(queue, 0, std.mem.sliceAsBytes(self.block_list.items));
        self.view.write(queue, 0, std.mem.asBytes(view));
        // One dispatch for each generation of each step, and one that empties.
        moved = self.runs.ensure(self.device, (@as(u64, most) * definition_mod.max_parts + 1) * run_stride, null) or moved;
        if (moved) if (self.group) |group| {
            wgpu.wgpuBindGroupRelease(group);
            self.group = null;
        };
        // What the processor ran is only drawn here.
        for (guests) |guest| {
            const held = self.held.get(keyOf(guest)) orelse continue;
            for (guest.instance.variant.compiled.emitters, 0..) |*emitter, index| {
                const slot = &held.slots[index];
                if (!emitter.on_processor or slot.emitter == Slot.none) continue;
                const particles = guest.instance.emitters[index].particles;
                self.particles.write(queue, @as(u64, slot.firstPlace()) * @sizeOf(params.Particle), std.mem.sliceAsBytes(particles[0..@min(particles.len, slot.blocks * params.block_size)]));
            }
        }
        return most;
    }

    fn bindings(self: *Simulation, depth: Depth) wgpu.WGPUBindGroup {
        if (self.group != null and std.meta.eql(self.group_depth, depth)) return self.group;
        if (self.group) |group| wgpu.wgpuBindGroupRelease(group);
        self.group_depth = depth;
        self.groups_made += 1;
        self.group = buffers.groupOf(self.device, "effects simulation", self.pipelines.?.layout, &.{
            .{ .buffer = &self.particles },
            .{ .buffer = &self.emitters },
            .{ .buffer = &self.steps },
            .{ .buffer = &self.blocks },
            .{ .buffer = &self.tables },
            .{ .buffer = &self.points },
            .{ .buffer = &self.view },
            .{ .texture = depth.view },
            .{ .part = .{ .handle = self.runs.handle, .size = @sizeOf(Run) } },
        }, null);
        return self.group;
    }

    fn depthOr(self: *Simulation, depth: ?Depth) Depth {
        if (depth) |one| return one;
        if (self.no_depth_view == null) {
            self.no_depth = wgpu.wgpuDeviceCreateTexture(self.device, &.{
                .nextInChain = null,
                .label = buffers.view("effects no depth"),
                .usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_RenderAttachment,
                .dimension = wgpu.WGPUTextureDimension_2D,
                .size = .{ .width = 1, .height = 1, .depthOrArrayLayers = 1 },
                .format = wgpu.WGPUTextureFormat_Depth32Float,
                .mipLevelCount = 1,
                .sampleCount = 1,
                .viewFormatCount = 0,
                .viewFormats = null,
            });
            self.no_depth_view = wgpu.wgpuTextureCreateView(self.no_depth, null);
        }
        return .{ .view = self.no_depth_view };
    }

    fn dispatch(self: *Simulation, encoder: wgpu.WGPUCommandEncoder, empty_blocks: u32, most: u32, depth: ?Depth) void {
        const Turn = struct { run: Run, blocks: u32, empties: bool };
        var turns: std.ArrayList(Turn) = .empty;
        defer turns.deinit(self.allocator);
        // Room for them was made in `upload`; a list that cannot grow runs
        // less this frame.
        turns.ensureTotalCapacity(self.allocator, most * definition_mod.max_parts + 1) catch return;
        if (empty_blocks > 0) turns.appendAssumeCapacity(.{ .run = .{ .first_block = 0, .nth_step = 0 }, .blocks = empty_blocks, .empties = true });
        for (0..most) |pass| {
            // Within a generation the ones with the most to run come first, so
            // those that take part are always a run of blocks from its start.
            var index: usize = 0;
            var first_block = empty_blocks;
            while (index < self.work.items.len) {
                const generation = self.work.items[index].generation;
                var blocks: u32 = 0;
                var all: u32 = 0;
                while (index < self.work.items.len and self.work.items[index].generation == generation) : (index += 1) {
                    const work = &self.work.items[index];
                    const count = work.stretch.blockCount(work.places);
                    all += count;
                    if (work.pending >= most - pass) blocks += count;
                }
                if (blocks > 0) turns.appendAssumeCapacity(.{ .run = .{ .first_block = first_block, .nth_step = @intCast(pass) }, .blocks = blocks, .empties = false });
                first_block += all;
            }
        }
        self.run_bytes.resize(self.allocator, turns.items.len * run_stride) catch return;
        for (turns.items, 0..) |*turn, index| @memcpy(self.run_bytes.items[index * run_stride ..][0..@sizeOf(Run)], std.mem.asBytes(&turn.run));
        self.runs.write(self.queue, 0, self.run_bytes.items);

        const group = self.bindings(self.depthOr(depth));
        const pass = buffers.beginCompute(encoder, "effects simulation");
        defer buffers.endCompute(pass);
        var empties: ?bool = null;
        for (turns.items, 0..) |*turn, index| {
            if (empties != turn.empties) {
                wgpu.wgpuComputePassEncoderSetPipeline(pass, if (turn.empties) self.pipelines.?.empty else self.pipelines.?.step);
                empties = turn.empties;
            }
            const offset: u32 = @intCast(index * run_stride);
            wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 1, &offset);
            wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, turn.blocks, 1, 1);
        }
        self.counts.passes = @intCast(turns.items.len);
    }
};

test {
    _ = @import("effects_sim_tests.zig");
}
