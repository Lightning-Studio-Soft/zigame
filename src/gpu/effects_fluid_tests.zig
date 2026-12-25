//! The box of air: what is hot rises, what burns spreads, air does not pile
//! up, and nothing in it ever breaks. The pictures are for looking at.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const compute = @import("compute.zig");
const submit = @import("submit.zig");
const buffers = @import("effects_buffers.zig");
const effects_fluid = @import("effects_fluid.zig");
const flow_mod = @import("../effects/flow.zig");
const six_way = @import("../effects/six_way.zig");
const look_at = @import("../effects/look_at.zig");

const testing = std.testing;
const allocator = testing.allocator;
const Flow = flow_mod.Flow;
const Air = effects_fluid.Air;
const Solver = effects_fluid.Solver;

/// A box of air and what runs it.
const Bench = struct {
    device: *headless.HeadlessDevice,
    solver: Solver,
    air: Air,
    flow: Flow,

    fn init(flow: Flow) !Bench {
        const device = try headless.sharedDevice();
        var solver = Solver.init(device.device, device.queue);
        const scope = compute.ErrorScope.push(device.device, device.instance);
        const air = Air.init(&solver, flow.cells);
        try testing.expectEqual(@as(usize, 0), scope.pop());
        return .{ .device = device, .solver = solver, .air = air, .flow = flow };
    }

    fn deinit(self: *Bench) void {
        self.air.deinit();
        self.solver.deinit();
    }

    fn run(self: *Bench, steps: usize) !void {
        for (0..steps) |_| try self.step(&.{});
    }

    fn step(self: *Bench, shift: *const effects_fluid.Shift) !void {
        const scope = compute.ErrorScope.push(self.device.device, self.device.instance);
        const encoder = buffers.newEncoder(self.device.device, "effects fluid test");
        self.air.step(&self.solver, encoder, &self.flow, 1.0 / 60.0, shift);
        submit.submitEncoder(self.device.queue, encoder, "effects fluid test");
        self.air.submitted();
        try testing.expectEqual(@as(usize, 0), scope.pop());
    }

    /// The middle of the smoke, in metres from the middle of the box's floor.
    fn middle(self: *Bench) ![3]f32 {
        const all = try self.volume();
        defer freeVolume(&all);
        var out: [3]f32 = @splat(0);
        var sum: f32 = 0;
        for (0..all.depth) |deep| for (0..all.height) |up| for (0..all.width) |across| {
            const smoke = all.density[all.at(across, up, deep)];
            sum += smoke;
            for (&out, [3]usize{ across, up, deep }) |*lane, cell| lane.* += smoke * (@as(f32, @floatFromInt(cell)) + 0.5);
        };
        const size = self.flow.size();
        for (&out) |*lane| lane.* = lane.* / @max(sum, 1e-6) * self.flow.cell;
        return .{ out[0] - 0.5 * size[0], out[1], out[2] - 0.5 * size[2] };
    }

    /// Smoke and heat, for a picture.
    fn volume(self: *Bench) !six_way.Volume {
        const stuff = try self.air.read(allocator, self.device.instance, .stuff);
        defer allocator.free(stuff);
        const count = self.flow.count();
        const density = try allocator.alloc(f32, count);
        const heat = try allocator.alloc(f32, count);
        for (density, heat, 0..) |*thick, *hot, cell| {
            thick.* = stuff[cell * 4];
            hot.* = @min(stuff[cell * 4 + 1], 1);
        }
        return .{ .width = self.flow.cells[0], .height = self.flow.cells[1], .depth = self.flow.cells[2], .density = density, .heat = heat };
    }
};

fn freeVolume(volume: *const six_way.Volume) void {
    allocator.free(volume.density);
    allocator.free(volume.heat);
}

/// How far a step's air is from flowing round itself: how much comes into a
/// cell and does not leave it, a second, over all cells (the root of the mean
/// square).
fn crowded(speeds: []const f32, cells: [3]u16, cell: f32) f32 {
    const wide: usize = cells[0];
    const high: usize = cells[1];
    var sum: f64 = 0;
    var count: f64 = 0;
    for (2..cells[2] - 2) |deep| for (2..high - 2) |up| for (2..wide - 2) |across| {
        const at = (deep * high + up) * wide + across;
        const gain = (speeds[(at + 1) * 4] - speeds[(at - 1) * 4] + speeds[(at + wide) * 4 + 1] - speeds[(at - wide) * 4 + 1] +
            speeds[(at + wide * high) * 4 + 2] - speeds[(at - wide * high) * 4 + 2]) * 0.5 / cell;
        sum += gain * gain;
        count += 1;
    };
    return @floatCast(@sqrt(sum / count));
}

/// The same for blocks of `block` cells a side: how much comes into a block
/// and does not leave it, a second and for each cell of it. Zero but for what
/// is wrong over many cells.
fn crowdedOver(speeds: []const f32, cells: [3]u16, cell: f32, block: usize) f32 {
    const wide: usize = cells[0];
    const high: usize = cells[1];
    const blocks: [3]usize = .{ (wide - 4) / block, (high - 4) / block, (cells[2] - 4) / block };
    var sum: f64 = 0;
    for (0..blocks[2]) |far_z| for (0..blocks[1]) |far_y| for (0..blocks[0]) |far_x| {
        var gain: f64 = 0;
        for (0..block) |deep| for (0..block) |up| for (0..block) |across| {
            const at = ((2 + far_z * block + deep) * high + 2 + far_y * block + up) * wide + 2 + far_x * block + across;
            gain += (speeds[(at + 1) * 4] - speeds[(at - 1) * 4] + speeds[(at + wide) * 4 + 1] - speeds[(at - wide) * 4 + 1] +
                speeds[(at + wide * high) * 4 + 2] - speeds[(at - wide * high) * 4 + 2]) * 0.5 / cell;
        };
        gain /= @floatFromInt(block * block * block);
        sum += gain * gain;
    };
    return @floatCast(@sqrt(sum / @as(f64, @floatFromInt(blocks[0] * blocks[1] * blocks[2]))));
}

fn numbers(bench: *Bench, buffer: wgpu.WGPUBuffer, count: usize) ![]f32 {
    const size = count * @sizeOf(f32);
    const back = compute.createReadbackBuffer(bench.device.device, "effects fluid test", size);
    defer wgpu.wgpuBufferRelease(back);
    const encoder = buffers.newEncoder(bench.device.device, "effects fluid test");
    wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, buffer, 0, back, 0, size);
    submit.submitEncoder(bench.device.queue, encoder, "effects fluid test");
    const mapped = compute.mapBufferSync(bench.device.instance, back, size) orelse return error.NothingRead;
    defer wgpu.wgpuBufferUnmap(back);
    const out = try allocator.alloc(f32, count);
    @memcpy(std.mem.sliceAsBytes(out), mapped[0..size]);
    return out;
}

/// How much of what piles up the pressure leaves, as a share of it (both the
/// root of the mean square).
fn unsettled(bench: *Bench) !f32 {
    const grid = &bench.air.levels.list[0];
    const pressure = try numbers(bench, bench.air.pressure.handle, 2 * grid.count);
    defer allocator.free(pressure);
    const crowding = try numbers(bench, bench.air.crowding.handle, 2 * grid.count);
    defer allocator.free(crowding);
    const Look = struct {
        fn at(list: []const f32, on: @TypeOf(grid), closed: bool, x: i64, y: i64, z: i64, other: f32) f32 {
            if (y < 0 and closed) return other;
            if (x < 0 or y < 0 or z < 0 or x >= on.cells[0] or y >= on.cells[1] or z >= on.cells[2]) return 0;
            const color: usize = @intCast(@mod(x + y + z, 2));
            return list[color * on.count + (@as(usize, @intCast(z)) * on.cells[1] + @as(usize, @intCast(y))) * on.pairs + @as(usize, @intCast(x)) / 2];
        }
    };
    var wrong: f64 = 0;
    var whole: f64 = 0;
    for (0..grid.cells[2]) |deep| for (0..grid.cells[1]) |up| for (0..grid.cells[0]) |across| {
        const x: i64 = @intCast(across);
        const y: i64 = @intCast(up);
        const z: i64 = @intCast(deep);
        const closed = bench.flow.floor;
        const own = Look.at(pressure, grid, closed, x, y, z, 0);
        var sum = Look.at(pressure, grid, closed, x - 1, y, z, own) + Look.at(pressure, grid, closed, x + 1, y, z, own) +
            Look.at(pressure, grid, closed, x, y - 1, z, own) + Look.at(pressure, grid, closed, x, y + 1, z, own) - 4 * own;
        if (grid.cells[2] > 1) sum += Look.at(pressure, grid, closed, x, y, z - 1, own) + Look.at(pressure, grid, closed, x, y, z + 1, own) - 2 * own;
        const wanted = Look.at(crowding, grid, false, x, y, z, 0);
        wrong += (wanted - sum) * (wanted - sum);
        whole += wanted * wanted;
    };
    return @floatCast(@sqrt(wrong / whole));
}

test "effects: the pressure answers what piles up, in a box of any shape" {
    for ([_]struct { cells: [3]u16, floor: bool }{
        .{ .cells = .{ 32, 48, 32 }, .floor = true },
        .{ .cells = .{ 76, 104, 44 }, .floor = true },
        .{ .cells = .{ 64, 24, 64 }, .floor = false },
        .{ .cells = .{ 72, 96, 1 }, .floor = true },
    }) |one| {
        var flow: Flow = .{ .cells = one.cells, .cell = 0.05, .floor = one.floor };
        flow.sources[0] = .{ .place = .{ 0, 0.6, 0 }, .radius = 0.35, .push = 6, .smoke = 10, .heat = 10 };
        var bench = try Bench.init(flow);
        defer bench.deinit();
        for ([_]usize{ 13, 50 }) |steps| {
            try bench.run(steps);
            const left = try unsettled(&bench);
            errdefer std.debug.print("{d} of what piles up is left after {d} steps more, in {any} cells, floor {}\n", .{ left, steps, one.cells, one.floor });
            try testing.expect(left < 0.05);
        }
    }
}

test "effects: what is blown out of the middle of a large box gets out of its own way" {
    var flow: Flow = .{ .cells = .{ 80, 96, 72 }, .cell = 0.05, .floor = false, .lift = 0, .weight = 0, .swirl = 0, .stir = 0 };
    flow.sources[0] = .{ .place = .{ 0, 2.4, 0 }, .radius = 1.2, .push = 9, .smoke = 10, .ragged = 0 };
    var bench = try Bench.init(flow);
    defer bench.deinit();
    try bench.run(4);
    const speeds = try bench.air.read(allocator, bench.device.instance, .air);
    defer allocator.free(speeds);
    // Nothing takes any room, so what is blown outwards has to come back: over
    // eight cells hardly a hundredth of what is blown out a second is missing.
    const blown = 3 * flow.sources[0].push / flow.sources[0].radius;
    const left = crowdedOver(speeds, flow.cells, flow.cell, 8);
    errdefer std.debug.print("{d} a second piles up over eight cells, {d} in each, where {d} is blown out\n", .{ left, crowded(speeds, flow.cells, flow.cell), blown });
    try testing.expect(left < 0.01 * blown);
}

const Middle = struct { smoke: f32, height: f32, heat: f32 };

fn middleOf(volume: *const six_way.Volume) Middle {
    var out: Middle = .{ .smoke = 0, .height = 0, .heat = 0 };
    for (0..volume.depth) |deep| for (0..volume.height) |up| for (0..volume.width) |across| {
        const cell = volume.at(across, up, deep);
        out.smoke += volume.density[cell];
        out.height += volume.density[cell] * @as(f32, @floatFromInt(up));
        out.heat += volume.heat[cell];
    };
    out.height /= @max(out.smoke, 1e-6);
    return out;
}

test "effects: smoke stays where it is in the world while its box moves and turns" {
    // Still air: nothing lifts, stirs or thins what is in it.
    var flow: Flow = .{ .cells = .{ 48, 16, 48 }, .cell = 0.05, .floor = false, .lift = 0, .weight = 0, .drag = 0, .swirl = 0, .stir = 0, .fading = 0, .cooling = 0 };
    flow.sources[0] = .{ .place = .{ 0.5, 0.4, 0.1 }, .radius = 0.15, .smoke = 40, .ragged = 0, .lasts = 0.05, .ease = 0.001 };
    var bench = try Bench.init(flow);
    defer bench.deinit();
    try bench.run(6);
    const before = try bench.middle();
    try testing.expectApproxEqAbs(@as(f32, 0.5), before[0], 0.02);
    // A quarter of a turn and a third of a metre along, in half a second.
    var place: [3]f32 = .{ 0, 0, 0 };
    var yaw: f32 = 0;
    const steps = 30;
    for (0..steps) |_| {
        const way: [3]f32 = .{ 0.3 / @as(f32, steps), 0.05 / @as(f32, steps), -0.15 / @as(f32, steps) };
        const turned = 0.5 * std.math.pi / @as(f32, steps);
        try bench.step(&.{ .moved = .{ way[0] * @cos(yaw) - way[2] * @sin(yaw), way[1], way[2] * @cos(yaw) + way[0] * @sin(yaw) }, .turned = turned });
        for (&place, way) |*lane, along| lane.* += along;
        yaw += turned;
    }
    const local = try bench.middle();
    const after: [3]f32 = .{
        place[0] + local[0] * @cos(yaw) + local[2] * @sin(yaw),
        place[1] + local[1],
        place[2] + local[2] * @cos(yaw) - local[0] * @sin(yaw),
    };
    errdefer std.debug.print("before {any}, after {any}\n", .{ before, after });
    for (before, after) |was, is| try testing.expectApproxEqAbs(was, is, 0.6 * flow.cell);
}

test "effects: a box that starts again is empty" {
    var flow: Flow = .{ .cells = .{ 16, 24, 16 }, .cell = 0.08 };
    flow.sources[0] = .{ .smoke = 20, .heat = 10, .fuel = 10, .speed = .{ 1, 2, 0 } };
    var bench = try Bench.init(flow);
    defer bench.deinit();
    try bench.run(12);
    const encoder = buffers.newEncoder(bench.device.device, "effects fluid test");
    bench.air.empty(&bench.solver, encoder, &flow);
    submit.submitEncoder(bench.device.queue, encoder, "effects fluid test");
    inline for (.{ .air, .stuff }) |what| {
        const all = try bench.air.read(allocator, bench.device.instance, what);
        defer allocator.free(all);
        for (all) |value| try testing.expectEqual(@as(f32, 0), value);
    }
    try testing.expectEqual(@as(f32, 0), bench.air.time);
}

test "effects: hot smoke rises in its box, and the air flows round itself" {
    var flow: Flow = .{ .cells = .{ 32, 48, 32 }, .cell = 0.06 };
    flow.sources[0] = .{ .radius = 0.3, .place = .{ 0, 0.4, 0 }, .smoke = 6, .heat = 4, .lasts = 0.5 };
    var bench = try Bench.init(flow);
    defer bench.deinit();
    try bench.run(20);
    const early = try bench.volume();
    defer freeVolume(&early);
    try bench.run(50);
    const late = try bench.volume();
    defer freeVolume(&late);
    for (late.density, late.heat) |thick, hot| {
        try testing.expect(std.math.isFinite(thick) and thick >= 0);
        try testing.expect(std.math.isFinite(hot) and hot >= 0);
    }
    const before = middleOf(&early);
    const after = middleOf(&late);
    errdefer std.debug.print("before {any}, after {any}\n", .{ before, after });
    try testing.expect(before.smoke > 50);
    // It is all there, the last of it that came in too, and has risen as high
    // as the box it came in at is wide.
    try testing.expect(after.smoke > before.smoke);
    try testing.expect((after.height - before.height) * flow.cell > 0.4);
    // Cooler than it was.
    try testing.expect(after.heat < before.heat);

    const speeds = try bench.air.read(allocator, bench.device.instance, .air);
    defer allocator.free(speeds);
    var fastest: f32 = 0;
    for (0..speeds.len / 4) |cell| fastest = @max(fastest, @abs(speeds[cell * 4 + 1]));
    try testing.expect(fastest > 0.5);
    // Hardly any of what comes into a cell stays: a hundredth of what a cell
    // this fast could hold back.
    const left = crowded(speeds, flow.cells, flow.cell);
    errdefer std.debug.print("{d} a second piles up at {d} metres a second\n", .{ left, fastest });
    try testing.expect(left < 0.01 * fastest / flow.cell);
}

/// The light of what burns, as an eye sees it: red where it is cool, white
/// where it is hottest.
fn glowOf(heat: f32) [3]f32 {
    const hot = std.math.clamp(heat, 0, 1);
    return .{ 3.4 * std.math.pow(f32, hot, 1.7), 1.9 * std.math.pow(f32, hot, 2.7), 0.9 * std.math.pow(f32, hot, 4.6) };
}

/// Frames of a box side by side, lit from the upper right.
fn strip(name: []const u8, flow: Flow, frames: usize, apart: usize, white: f32, settings: *const six_way.Settings) !void {
    const side = 256;
    var bench = try Bench.init(flow);
    defer bench.deinit();
    const sheet = try allocator.alloc(u8, side * side * frames * 4);
    defer allocator.free(sheet);
    const first = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(first);
    const second = try allocator.alloc(u8, side * side * 4);
    defer allocator.free(second);
    for (0..frames) |frame| {
        try bench.run(apart);
        const whole = try bench.volume();
        defer freeVolume(&whole);
        @memset(first, 0);
        @memset(second, 0);
        try six_way.draw(allocator, &whole, settings, first, second, null, side, .{ .left = 0, .top = 0, .across = side });
        for (0..side) |row| for (0..side) |column| {
            const at = (row * side + column) * 4;
            const one = first[at..][0..4];
            const two = second[at..][0..4];
            const share = struct {
                fn of(byte: u8) f32 {
                    return @as(f32, @floatFromInt(byte)) / 255;
                }
            }.of;
            const solid = share(one[3]);
            // Sun from the upper right and a little in front, sky all round.
            const sun = 0.45 * share(one[0]) + 0.6 * share(one[1]) + 0.3 * share(two[2]);
            const sky = (share(one[0]) + share(two[0]) + 1.6 * share(one[1]) + 0.5 * share(two[1]) + share(two[2]) + share(one[2])) / 6;
            const flame = glowOf(share(two[3]));
            const behind = 0.05 + 0.05 * @as(f32, @floatFromInt(side - row)) / side;
            const to = sheet[(row * side * frames + frame * side + column) * 4 ..][0..4];
            for (to[0..3], [_]f32{ 1, 0.93, 0.82 }, [_]f32{ 0.7, 0.85, 1 }, flame) |*lane, warm, cold, hot| {
                const light = behind * (1 - solid) + solid * white * (sun * 2.4 * warm + sky * 0.5 * cold) + hot;
                lane.* = @intFromFloat(255 * std.math.pow(f32, 1 - @exp(-1.3 * light), 1.0 / 2.2));
            }
            to[3] = 255;
        };
    }
    look_at.save(allocator, name, sheet, side * @as(u32, @intCast(frames)), side);
}

test "effects: smoke and fire from the box, to look at" {
    if ((try headless.sharedDevice()).software) {
        std.debug.print("effects: a software adapter takes minutes to draw these, and they are only to be looked at; skipping\n", .{});
        return error.SkipZigTest;
    }
    var smoke: Flow = .{ .cells = .{ 64, 64, 64 }, .cell = 0.05, .floor = false, .lift = 9, .cooling = 1.6, .fading = 0.25, .stir = 5, .clumps = 0.5 };
    smoke.sources[0] = .{ .radius = 0.55, .place = .{ 0, 1.0, 0 }, .smoke = 14, .heat = 9, .lasts = 0.25, .ragged = 0.6, .rags = 0.3, .push = 2.5 };
    try strip("fluid-smoke", smoke, 8, 14, 0.8, &.{});
    var fire: Flow = .{ .cells = .{ 64, 96, 64 }, .cell = 0.025, .lift = 16, .burning = 7, .burn_heat = 1, .burn_smoke = 0.05, .cooling = 3.5, .fading = 2, .stir = 14, .clumps = 0.25, .swirl = 7, .room = 0.3 };
    fire.sources[0] = .{ .radius = 0.32, .place = .{ 0, 0.05, 0 }, .disc = true, .fuel = 16, .heat = 0, .ragged = 1.2, .rags = 0.16, .flicker = 4 };
    try strip("fluid-fire", fire, 8, 20, 0.3, &.{ .thick = 6, .bright = 5 });
    var blast: Flow = .{ .cells = .{ 80, 80, 80 }, .cell = 0.05, .floor = false, .lift = 7, .burning = 6, .burn_heat = 1.8, .burn_smoke = 0.7, .cooling = 2.2, .fading = 0.2, .stir = 9, .clumps = 0.4, .swirl = 7, .room = 1 };
    blast.sources[0] = .{ .radius = 0.5, .place = .{ 0, 1.5, 0 }, .fuel = 50, .heat = 0, .lasts = 0.08, .ease = 0.01, .ragged = 0.6, .rags = 0.25, .push = 7 };
    try strip("fluid-blast", blast, 8, 9, 0.18, &.{ .bright = 10 });
}
