//! **The box of air on the graphics card** (docs/EFFECTS.md -> "Smoke and
//! fire"; `effects/flow.zig` says what is in it): six grids of cells, the
//! passes of one step over them, and the way back to the processor for a tool
//! that bakes sheets. `effects_fluid.wgsl` says whose methods they are.
const std = @import("std");
const wgpu = @import("wgpu");
const buffers = @import("effects_buffers.zig");
const compute = @import("compute.zig");
const submit = @import("submit.zig");
const flow_mod = @import("../effects/flow.zig");

const Allocator = std.mem.Allocator;
const Growing = buffers.Growing;
pub const Flow = flow_mod.Flow;

pub const source = @embedFile("../shaders/effects_fluid.wgsl");

/// The most steps one picture asks for: a slow picture falls behind instead
/// of making the next one slower still.
pub const most_steps = 4;

const SourceData = extern struct {
    place: [3]f32,
    radius: f32,
    speed: [3]f32,
    push: f32,
    gives: [4]f32,
    rags: [4]f32,
};

const FluidData = extern struct {
    cells: [4]u32,
    size: [4]f32,
    rise: [4]f32,
    burn: [4]f32,
    fade: [4]f32,
    wind: [4]f32,
    moved: [4]f32,
    turn: [4]f32,
    light: [4]f32,
    sources: [flow_mod.most_sources]SourceData,
};

/// `Level` of the shader.
const LevelData = extern struct {
    cells: [3]u32,
    past: f32,
    place: [4]u32,
    coarse_cells: [4]u32 = @splat(0),
    coarse_place: [4]u32 = @splat(0),
    walls: [4]f32,
};

/// Uniforms are read from places this far apart.
const slot_bytes = 512;
const level_bytes = 256;

comptime {
    std.debug.assert(@sizeOf(SourceData) == 64);
    std.debug.assert(@sizeOf(FluidData) == 400);
    std.debug.assert(@sizeOf(FluidData) <= slot_bytes);
}

const entries = [_][]const u8{ "cs_carry", "cs_sharpen", "cs_spin", "cs_swirl", "cs_crowd", "cs_press_even", "cs_press_odd", "cs_coarser", "cs_finer", "cs_free", "cs_shade", "cs_empty" };

const Pass = enum(u8) { carry, sharpen, spin, swirl, crowd, press_even, press_odd, coarser, finer, free, shade, empty };

/// Which grids a pass reads and writes.
const Turn = enum(u8) { carry, sharpen, spin, swirl, free, shade, empty };

fn turnOf(pass: Pass) Turn {
    return switch (pass) {
        .carry => .carry,
        .sharpen => .sharpen,
        .spin => .spin,
        .swirl => .swirl,
        .crowd, .press_even, .press_odd, .coarser, .finer, .free => .free,
        .shade => .shade,
        .empty => .empty,
    };
}

/// How the box itself went in a step while its air stayed where it was.
pub const Shift = struct {
    /// Metres at the box's own size, in its own directions before the step.
    moved: [3]f32 = .{ 0, 0, 0 },
    /// How far it turned round the line up its middle, in radians.
    turned: f32 = 0,
};

/// The pipelines, shared by every box.
pub const Solver = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    layout: wgpu.WGPUBindGroupLayout = null,
    pipelines: [entries.len]wgpu.WGPUComputePipeline = @splat(null),
    sampler: wgpu.WGPUSampler = null,

    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) Solver {
        return .{ .device = device, .queue = queue };
    }

    pub fn deinit(self: *Solver) void {
        for (self.pipelines) |pipeline| if (pipeline != null) wgpu.wgpuComputePipelineRelease(pipeline);
        if (self.layout != null) wgpu.wgpuBindGroupLayoutRelease(self.layout);
        if (self.sampler != null) wgpu.wgpuSamplerRelease(self.sampler);
        self.* = undefined;
    }

    /// Make its pipelines, if nobody has.
    pub fn prepare(self: *Solver) void {
        if (self.layout != null) return;
        const stage = wgpu.WGPUShaderStage_Compute;
        self.layout = buffers.layoutOf(self.device, "effects fluid", &.{
            buffers.binding(0, stage, .moving_uniform),
            buffers.binding(1, stage, .linear),
            buffers.binding(2, stage, .volume),
            buffers.binding(3, stage, .volume),
            buffers.binding(4, stage, .volume),
            buffers.binding(5, stage, .volume),
            buffers.binding(6, stage, .volume_out),
            buffers.binding(7, stage, .volume_out),
            buffers.binding(8, stage, .write),
            buffers.binding(9, stage, .write),
            buffers.binding(10, stage, .moving_uniform),
        });
        self.pipelines = buffers.computePipelines(self.device, "effects fluid", source, &.{self.layout}, &entries);
        var desc = std.mem.zeroes(wgpu.WGPUSamplerDescriptor);
        desc.label = buffers.view("effects fluid");
        desc.magFilter = wgpu.WGPUFilterMode_Linear;
        desc.minFilter = wgpu.WGPUFilterMode_Linear;
        desc.mipmapFilter = wgpu.WGPUMipmapFilterMode_Nearest;
        desc.addressModeU = wgpu.WGPUAddressMode_ClampToEdge;
        desc.addressModeV = wgpu.WGPUAddressMode_ClampToEdge;
        desc.addressModeW = wgpu.WGPUAddressMode_ClampToEdge;
        desc.lodMaxClamp = 0;
        desc.maxAnisotropy = 1;
        self.sampler = wgpu.wgpuDeviceCreateSampler(self.device, &desc);
    }
};

/// One grid of cells.
const Grid = struct {
    texture: wgpu.WGPUTexture = null,
    view: wgpu.WGPUTextureView = null,

    fn init(device: wgpu.WGPUDevice, label: []const u8, cells: [3]u16) Grid {
        var desc = std.mem.zeroes(wgpu.WGPUTextureDescriptor);
        desc.label = buffers.view(label);
        desc.usage = wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_StorageBinding | wgpu.WGPUTextureUsage_CopySrc;
        desc.dimension = wgpu.WGPUTextureDimension_3D;
        desc.size = .{ .width = cells[0], .height = cells[1], .depthOrArrayLayers = cells[2] };
        desc.format = wgpu.WGPUTextureFormat_RGBA16Float;
        desc.mipLevelCount = 1;
        desc.sampleCount = 1;
        const texture = wgpu.wgpuDeviceCreateTexture(device, &desc);
        var how = std.mem.zeroes(wgpu.WGPUTextureViewDescriptor);
        how.label = buffers.view(label);
        how.format = wgpu.WGPUTextureFormat_RGBA16Float;
        how.dimension = wgpu.WGPUTextureViewDimension_3D;
        how.mipLevelCount = 1;
        how.arrayLayerCount = 1;
        how.aspect = wgpu.WGPUTextureAspect_All;
        return .{ .texture = texture, .view = wgpu.wgpuTextureCreateView(texture, &how) };
    }

    fn deinit(self: *Grid) void {
        if (self.view != null) wgpu.wgpuTextureViewRelease(self.view);
        if (self.texture != null) wgpu.wgpuTextureRelease(self.texture);
        self.* = .{};
    }
};

/// What a picture needs to know to draw it: which way light comes from in the
/// box, and how much of it one metre of smoke stops.
pub const Light = struct {
    direction: [3]f32 = .{ 0, 1, 0 },
    stops: f32 = 8,
};

/// One of the grids the pressure is worked out on: the box's own cells, then
/// half as many each way, and half of those.
const Level = struct {
    cells: [3]u32,
    /// Where its numbers begin, how many pairs of cells a row has, and how
    /// many numbers each of the two colours has.
    first: u32,
    pairs: u32,
    count: u32,

    fn place(self: *const Level) [4]u32 {
        return .{ self.first, self.pairs, self.count, 0 };
    }
};

/// Every grid of a box.
const Levels = struct {
    list: [most]Level = undefined,
    count: u8 = 0,

    const most = 5;

    fn of(cells: [3]u16) Levels {
        var out: Levels = .{};
        var sides: [3]u32 = .{ cells[0], cells[1], cells[2] };
        var first: u32 = 0;
        while (out.count < most) {
            const pairs = (sides[0] + 1) / 2;
            const count = pairs * sides[1] * sides[2];
            out.list[out.count] = .{ .cells = sides, .first = first, .pairs = pairs, .count = count };
            out.count += 1;
            first += 2 * count;
            // Whole cells of this grid in each of the next, and enough of
            // them. One cell deep it stays one cell deep.
            const halves = for (sides, 0..) |side, axis| {
                if (axis == 2 and side == 1) continue;
                if (side % 2 != 0 or side < 8) break false;
            } else true;
            if (!halves) break;
            for (&sides) |*side| side.* = (side.* + 1) / 2;
        }
        return out;
    }

    /// How many numbers all of them have together.
    fn numbers(self: *const Levels) u32 {
        const last = &self.list[self.count - 1];
        return last.first + 2 * last.count;
    }

    /// How many cells the coarsest has along its longest side.
    fn longest(self: *const Levels) u32 {
        const last = &self.list[self.count - 1];
        return @max(last.cells[0], @max(last.cells[1], last.cells[2]));
    }

    /// Rounds that settle the coarsest for good.
    fn lastRounds(self: *const Levels) u32 {
        return @max(6, self.longest() * 2 / 3);
    }

    fn dataOf(self: *const Levels, index: usize) LevelData {
        const own = &self.list[index];
        // Cells of the box in one of this grid's.
        const wide: f32 = @floatFromInt(@as(u32, 1) << @intCast(index));
        var out: LevelData = .{
            .cells = own.cells,
            // Young's best for a grid this large, where a grid is settled for
            // good; on the others a round has to smooth, not to settle.
            .past = if (index + 1 == self.count) 2 / (1 + @sin(std.math.pi / @as(f32, @floatFromInt(self.longest() + 1)))) else past_each,
            .place = own.place(),
            // Between a cell's middle and where there is no pressure lie
            // `(wide + 1) / 2` cells of the box; a straight line from the
            // coarse cell's middle to there passes the finer one's.
            .walls = .{ 2 * wide / (wide + 1) - 1, 4 * (0.5 * wide + 0.5) / (wide + 0.5) - 3, 0, 0 },
        };
        if (index + 1 < self.count) {
            const next = &self.list[index + 1];
            out.coarse_cells = .{ next.cells[0], next.cells[1], next.cells[2], 0 };
            out.coarse_place = next.place();
        }
        return out;
    }
};

/// Rounds on each grid on the way to the coarser ones and on the way back, and
/// how far past settled one takes each cell. All of it leaves a tenth of what
/// was wrong, however large the box is.
const rounds_down = 1;
const rounds_up = 1;
const past_each = 1.15;

/// One box of air.
pub const Air = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    cells: [3]u16,
    levels: Levels,
    air: [3]Grid,
    stuff: [3]Grid,
    pressure: Growing = .{ .label = "effects fluid pressure" },
    crowding: Growing = .{ .label = "effects fluid crowding" },
    params: Growing = .{ .label = "effects fluid", .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .least = slot_bytes * (most_steps + 1) },
    level_params: Growing = .{ .label = "effects fluid levels", .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, .least = level_bytes * Levels.most },
    groups: [@typeInfo(Turn).@"enum".field_names.len]wgpu.WGPUBindGroup,
    /// Steps since the queue was last given anything.
    waiting: u32 = 0,
    /// Seconds of air that went by.
    time: f32 = 0,

    pub fn init(solver: *Solver, cells: [3]u16) Air {
        solver.prepare();
        var self: Air = .{
            .device = solver.device,
            .queue = solver.queue,
            .cells = cells,
            .levels = .of(cells),
            .air = undefined,
            .stuff = undefined,
            .groups = undefined,
        };
        for (&self.air) |*grid| grid.* = .init(solver.device, "effects fluid air", cells);
        for (&self.stuff) |*grid| grid.* = .init(solver.device, "effects fluid stuff", cells);
        const bytes = @as(u64, self.levels.numbers()) * @sizeOf(f32);
        _ = self.pressure.ensure(solver.device, bytes, null);
        _ = self.crowding.ensure(solver.device, bytes, null);
        _ = self.params.ensure(solver.device, slot_bytes * (most_steps + 1), null);
        _ = self.level_params.ensure(solver.device, level_bytes * Levels.most, null);
        for (0..self.levels.count) |index| {
            const data = self.levels.dataOf(index);
            self.level_params.write(self.queue, index * level_bytes, std.mem.asBytes(&data));
        }
        // What each pass reads first and second, and what it writes.
        self.groups[@backingInt(Turn.carry)] = self.group(solver, .{ 0, 0 }, .{ 2, 2 }, .{ 1, 1 });
        self.groups[@backingInt(Turn.sharpen)] = self.group(solver, .{ 0, 0 }, .{ 1, 1 }, .{ 2, 2 });
        self.groups[@backingInt(Turn.spin)] = self.group(solver, .{ 2, 2 }, .{ 1, 1 }, .{ 0, 0 });
        self.groups[@backingInt(Turn.swirl)] = self.group(solver, .{ 2, 2 }, .{ 0, 1 }, .{ 1, 0 });
        self.groups[@backingInt(Turn.free)] = self.group(solver, .{ 1, 0 }, .{ 2, 2 }, .{ 0, 1 });
        self.groups[@backingInt(Turn.shade)] = self.group(solver, .{ 0, 0 }, .{ 1, 1 }, .{ 2, 2 });
        self.groups[@backingInt(Turn.empty)] = self.group(solver, .{ 1, 1 }, .{ 2, 2 }, .{ 0, 0 });
        return self;
    }

    pub fn deinit(self: *Air) void {
        for (self.groups) |one| wgpu.wgpuBindGroupRelease(one);
        for (&self.air) |*grid| grid.deinit();
        for (&self.stuff) |*grid| grid.deinit();
        self.pressure.deinit();
        self.crowding.deinit();
        self.params.deinit();
        self.level_params.deinit();
        self.* = undefined;
    }

    /// Smoke, heat and fuel in each cell.
    pub fn stuffView(self: *const Air) wgpu.WGPUTextureView {
        return self.stuff[0].view;
    }

    /// How much light gets to each cell, after `shade`.
    pub fn shadeView(self: *const Air) wgpu.WGPUTextureView {
        return self.air[2].view;
    }

    /// A grid between two steps nobody needs: for the light a picture works
    /// out for each cell.
    pub fn spareView(self: *const Air) wgpu.WGPUTextureView {
        return self.stuff[2].view;
    }

    fn group(self: *const Air, solver: *const Solver, first: [2]u8, second: [2]u8, out: [2]u8) wgpu.WGPUBindGroup {
        return buffers.groupOf(self.device, "effects fluid", solver.layout, &.{
            .{ .part = .{ .handle = self.params.handle, .size = @sizeOf(FluidData) } },
            .{ .sampler = solver.sampler },
            .{ .texture = self.air[first[0]].view },
            .{ .texture = self.stuff[first[1]].view },
            .{ .texture = self.air[second[0]].view },
            .{ .texture = self.stuff[second[1]].view },
            .{ .texture = self.air[out[0]].view },
            .{ .texture = self.stuff[out[1]].view },
            .{ .buffer = &self.pressure },
            .{ .buffer = &self.crowding },
            .{ .part = .{ .handle = self.level_params.handle, .size = @sizeOf(LevelData) } },
        }, null);
    }

    /// Clear air again, as if it had just been made: before any step of a
    /// submission.
    pub fn empty(self: *Air, solver: *const Solver, encoder: wgpu.WGPUCommandEncoder, flow: *const Flow) void {
        self.time = 0;
        const offset = most_steps * slot_bytes;
        const data = dataOf(flow, self.cells, 1.0 / 60.0, 0, &.{}, &.{});
        self.params.write(self.queue, offset, std.mem.asBytes(&data));
        const pass = buffers.beginCompute(encoder, "effects fluid empty");
        self.run(solver, pass, .empty, offset);
        buffers.endCompute(pass);
    }

    /// One step of `seconds`, in which the box itself went by `shift`.
    /// At most `most_steps` go into one submission.
    pub fn step(self: *Air, solver: *const Solver, encoder: wgpu.WGPUCommandEncoder, flow: *const Flow, seconds: f32, shift: *const Shift) void {
        std.debug.assert(self.waiting < most_steps);
        const offset = self.waiting * slot_bytes;
        self.waiting += 1;
        const data = dataOf(flow, self.cells, seconds, self.time, shift, &.{});
        self.params.write(self.queue, offset, std.mem.asBytes(&data));
        self.time += seconds;
        const pass = buffers.beginCompute(encoder, "effects fluid");
        self.run(solver, pass, .carry, offset);
        self.run(solver, pass, .sharpen, offset);
        self.run(solver, pass, .spin, offset);
        self.run(solver, pass, .swirl, offset);
        self.run(solver, pass, .crowd, offset);
        self.settle(solver, pass, offset);
        self.run(solver, pass, .free, offset);
        buffers.endCompute(pass);
    }

    /// The pressure that lets no air pile up: down to the coarsest grid, which
    /// is settled there, and back up.
    fn settle(self: *const Air, solver: *const Solver, pass: wgpu.WGPUComputePassEncoder, offset: u32) void {
        const last = self.levels.count - 1;
        for (0..last) |level| {
            self.press(solver, pass, offset, level, rounds_down);
            self.runOn(solver, pass, .coarser, offset, level);
        }
        self.press(solver, pass, offset, last, self.levels.lastRounds());
        var level: usize = last;
        while (level > 0) {
            level -= 1;
            self.runOn(solver, pass, .finer, offset, level);
            self.press(solver, pass, offset, level, rounds_up);
        }
    }

    fn press(self: *const Air, solver: *const Solver, pass: wgpu.WGPUComputePassEncoder, offset: u32, level: usize, rounds: usize) void {
        for (0..rounds) |_| {
            self.runOn(solver, pass, .press_even, offset, level);
            self.runOn(solver, pass, .press_odd, offset, level);
        }
    }

    /// How much of the light gets to each cell: once a picture, after its
    /// steps.
    pub fn shade(self: *Air, solver: *const Solver, encoder: wgpu.WGPUCommandEncoder, flow: *const Flow, light: *const Light) void {
        const offset = most_steps * slot_bytes;
        const data = dataOf(flow, self.cells, 1.0 / 60.0, self.time, &.{}, light);
        self.params.write(self.queue, offset, std.mem.asBytes(&data));
        const pass = buffers.beginCompute(encoder, "effects fluid light");
        self.run(solver, pass, .shade, offset);
        buffers.endCompute(pass);
    }

    /// What was encoded has been handed to the queue.
    pub fn submitted(self: *Air) void {
        self.waiting = 0;
    }

    fn run(self: *const Air, solver: *const Solver, pass: wgpu.WGPUComputePassEncoder, what: Pass, offset: u32) void {
        self.runOn(solver, pass, what, offset, 0);
    }

    /// One pass over the grid `level`.
    fn runOn(self: *const Air, solver: *const Solver, pass: wgpu.WGPUComputePassEncoder, what: Pass, offset: u32, level: usize) void {
        const own = &self.levels.list[level];
        const over: [3]u32 = switch (what) {
            .press_even, .press_odd => .{ own.pairs, own.cells[1], own.cells[2] },
            .coarser => self.levels.list[level + 1].cells,
            else => own.cells,
        };
        const offsets = [2]u32{ offset, @intCast(level * level_bytes) };
        wgpu.wgpuComputePassEncoderSetPipeline(pass, solver.pipelines[@backingInt(what)]);
        wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, self.groups[@backingInt(turnOf(what))], offsets.len, &offsets);
        wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, groupsOf(over[0]), groupsOf(over[1]), groupsOf(over[2]));
    }

    fn groupsOf(cells: u32) u32 {
        return (cells + 3) / 4;
    }

    /// A grid's four numbers a cell, on the processor: x, then y, then z. For
    /// tools and tests: it waits for the card.
    pub fn read(self: *const Air, allocator: Allocator, instance: wgpu.WGPUInstance, what: enum { air, stuff, shade }) ![]f32 {
        const grid = switch (what) {
            .air => self.air[0],
            .stuff => self.stuff[0],
            .shade => self.air[2],
        };
        const wide: usize = self.cells[0];
        const high: usize = self.cells[1];
        const deep: usize = self.cells[2];
        // Rows of a copy begin at whole 256 bytes.
        const row_bytes = std.mem.alignForward(usize, wide * 8, 256);
        const size = row_bytes * high * deep;
        const back = compute.createReadbackBuffer(self.device, "effects fluid back", size);
        defer wgpu.wgpuBufferRelease(back);
        const encoder = buffers.newEncoder(self.device, "effects fluid back");
        wgpu.wgpuCommandEncoderCopyTextureToBuffer(encoder, &.{
            .texture = grid.texture,
            .mipLevel = 0,
            .origin = .{ .x = 0, .y = 0, .z = 0 },
            .aspect = wgpu.WGPUTextureAspect_All,
        }, &.{
            .buffer = back,
            .layout = .{ .offset = 0, .bytesPerRow = @intCast(row_bytes), .rowsPerImage = @intCast(high) },
        }, &.{ .width = @intCast(wide), .height = @intCast(high), .depthOrArrayLayers = @intCast(deep) });
        if (!submit.submitEncoderChecked(self.queue, encoder, "effects fluid back")) return error.CardRefused;
        const mapped = compute.mapBufferSync(instance, back, size) orelse return error.NothingRead;
        defer wgpu.wgpuBufferUnmap(back);
        const out = try allocator.alloc(f32, wide * high * deep * 4);
        for (0..high * deep) |row| {
            const halves: [*]const f16 = @ptrCast(@alignCast(mapped + row * row_bytes));
            for (out[row * wide * 4 ..][0 .. wide * 4], halves[0 .. wide * 4]) |*lane, half| lane.* = half;
        }
        return out;
    }
};

fn dataOf(flow: *const Flow, cells: [3]u16, seconds: f32, time: f32, shift: *const Shift, light: *const Light) FluidData {
    var out: FluidData = .{
        .cells = .{ cells[0], cells[1], cells[2], @intFromBool(flow.floor) },
        .size = .{ flow.cell, seconds, time, flow.swirl },
        .rise = .{ flow.lift, flow.weight, flow.drag, flow.room },
        .burn = .{ flow.burning, flow.burn_heat, flow.burn_smoke, flow.cooling },
        .fade = .{ flow.fading, flow.stir, 1 / @max(flow.clumps, 1e-3), flow.stir_speed },
        .wind = .{ flow.wind[0], flow.wind[1], flow.wind[2], flow.grip },
        .moved = .{ shift.moved[0] / flow.cell, shift.moved[1] / flow.cell, shift.moved[2] / flow.cell, @floatFromInt(flow.source_count) },
        .turn = .{ @cos(shift.turned), @sin(shift.turned), 0, 0 },
        .light = .{ light.direction[0], light.direction[1], light.direction[2], light.stops },
        .sources = undefined,
    };
    for (&flow.sources, &out.sources) |*from, *slot| slot.* = .{
        .place = from.place,
        .radius = from.radius,
        .speed = from.speed,
        .push = from.push,
        .gives = .{ from.smoke, from.heat, from.fuel, from.share(time) },
        .rags = .{ from.ragged, from.rags, from.flicker, if (from.disc) 1 else 0 },
    };
    return out;
}

test {
    _ = @import("effects_fluid_tests.zig");
}
