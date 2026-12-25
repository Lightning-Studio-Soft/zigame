//! The graphics card's particles against the processor's: the same emitters,
//! the same steps, the same places.
const std = @import("std");
const wgpu = @import("wgpu");
const headless = @import("headless.zig");
const compute = @import("compute.zig");
const submit = @import("submit.zig");
const buffers = @import("effects_buffers.zig");
const effects_sim = @import("effects_sim.zig");
const effects_screen = @import("effects_screen.zig");
const params = @import("../effects/params.zig");
const system_mod = @import("../effects/system.zig");
const format = @import("../effects/format.zig");
const WholeRun = @import("../effects/whole_run.zig").WholeRun;

const testing = std.testing;
const allocator = testing.allocator;
const tick_seconds: f32 = 1.0 / 60.0;
const Simulation = effects_sim.Simulation;

fn put(system: *system_mod.System, name: []const u8, text: []const u8) !void {
    var why: format.Diag = .{};
    _ = system.library.put(name, text, &why) catch |err| {
        std.debug.print("{s} refused: {s}\n", .{ name, why.message() });
        return err;
    };
}

/// A simulation, its device, and the way back to the processor.
const Bench = struct {
    device: *headless.HeadlessDevice,
    simulation: Simulation,

    fn init() !Bench {
        const device = try headless.sharedDevice();
        return .{ .device = device, .simulation = .init(allocator, device.device, device.queue) };
    }

    fn deinit(self: *Bench) void {
        self.simulation.deinit();
    }

    fn run(self: *Bench, system: *system_mod.System, view: *const effects_sim.View, depth: ?effects_sim.Depth) !void {
        var guests: std.ArrayList(effects_sim.Guest) = .empty;
        defer guests.deinit(allocator);
        for (system.instances.items) |instance| try guests.append(allocator, .{ .system = system.id, .instance = instance });
        const scope = compute.ErrorScope.push(self.device.device, self.device.instance);
        const encoder = buffers.newEncoder(self.device.device, "effects test");
        try self.simulation.run(encoder, guests.items, view, depth);
        submit.submitEncoder(self.device.queue, encoder, "effects test");
        try testing.expectEqual(@as(usize, 0), scope.pop());
    }

    /// The particles of emitter `index` of `instance`, as the card has them.
    fn read(self: *Bench, system: *system_mod.System, instance: *system_mod.Instance, index: usize) ![]params.Particle {
        const held = self.simulation.find(.{ .system = system.id, .instance = instance }).?;
        const slot = &held.slots[index];
        const out = try allocator.alloc(params.Particle, instance.emitters[index].places);
        errdefer allocator.free(out);
        const size = out.len * @sizeOf(params.Particle);
        const back = compute.createReadbackBuffer(self.device.device, "effects read back", size);
        defer wgpu.wgpuBufferRelease(back);
        const encoder = buffers.newEncoder(self.device.device, "effects read back");
        wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, self.simulation.particles.handle, @as(u64, slot.firstPlace()) * @sizeOf(params.Particle), back, 0, size);
        submit.submitEncoder(self.device.queue, encoder, "effects read back");
        const bytes = compute.mapBufferSync(self.device.instance, back, size) orelse return error.NoAnswer;
        defer wgpu.wgpuBufferUnmap(back);
        @memcpy(std.mem.sliceAsBytes(out), bytes[0..size]);
        return out;
    }
};

const Agreement = struct { alive: u32 = 0, apart: u32 = 0, furthest: f32 = 0 };

/// Hold every emitter of `instance` on the card against `whole`.
fn compare(bench: *Bench, system: *system_mod.System, instance: *system_mod.Instance, whole: *const WholeRun) !Agreement {
    var out: Agreement = .{};
    for (instance.variant.compiled.emitters, 0..) |_, index| {
        const theirs = try bench.read(system, instance, index);
        defer allocator.free(theirs);
        for (whole.particles[index], theirs, 0..) |*mine, *other, place| {
            if ((mine.life > 0) != (other.life > 0) or (mine.life > 0 and mine.serial != other.serial)) {
                // A life that ends within a rounding of a step's end.
                const near = @abs(mine.age - mine.life) < 0.002 or @abs(other.age - other.life) < 0.002;
                if (!near) {
                    std.debug.print("emitter {d}, place {d}: processor {any}\ncard {any}\n", .{ index, place, mine.*, other.* });
                    return error.TestUnexpectedResult;
                }
                continue;
            }
            if (mine.life == 0) continue;
            out.alive += 1;
            const x = mine.position[0] - other.position[0];
            const y = mine.position[1] - other.position[1];
            const z = mine.position[2] - other.position[2];
            const apart = @sqrt(x * x + y * y + z * z);
            out.furthest = @max(out.furthest, apart);
            out.apart += @intFromBool(apart > 0.01);
            try testing.expectApproxEqAbs(mine.age, other.age, 1e-3);
            try testing.expectApproxEqAbs(mine.life, other.life, 1e-3);
            try testing.expectApproxEqAbs(mine.size, other.size, 1e-3);
            try testing.expectApproxEqAbs(mine.own, other.own, 1e-5);
        }
    }
    return out;
}

test "effects: the simulation's shader compiles" {
    const device = try headless.sharedDevice();
    const scope = compute.ErrorScope.push(device.device, device.instance);
    var simulation = Simulation.init(allocator, device.device, device.queue);
    defer simulation.deinit();
    simulation.prepare();
    try testing.expectEqual(@as(usize, 0), scope.pop());
}

test "effects: the shader's structs are as long as the processor's" {
    // A record of each kind goes over and its last field comes back.
    const device = try headless.sharedDevice();
    const source = @embedFile("../shaders/effects_common.wgsl") ++
        \\struct Step { place: vec4<f32>, before: vec4<f32>, turned: vec4<f32>, velocity: vec4<f32>, goal: vec4<f32>, birth: vec4<u32>, wind: vec4<f32>, };
        \\@group(0) @binding(0) var<storage, read_write> out: array<f32>;
        \\@group(0) @binding(1) var<storage, read> particles: array<Particle>;
        \\@group(0) @binding(2) var<storage, read> emitters: array<Emitter>;
        \\@group(0) @binding(3) var<storage, read> steps: array<Step>;
        \\@compute @workgroup_size(1) fn cs_sizes() {
        \\    out[0] = particles[1].travelled;
        \\    out[1] = emitters[1].forces[5].more.w;
        \\    out[2] = steps[1].wind.w;
        \\    out[3] = f32(arrayLength(&particles) * 100u + arrayLength(&emitters) * 10u + arrayLength(&steps));
        \\    out[4] = emitters[1].sheet.w;
        \\    out[5] = particles[1].size;
        \\}
    ;
    const stage = wgpu.WGPUShaderStage_Compute;
    const layout = buffers.layoutOf(device.device, "sizes", &.{ buffers.binding(0, stage, .write), buffers.binding(1, stage, .read), buffers.binding(2, stage, .read), buffers.binding(3, stage, .read) });
    defer @import("pipeline_share.zig").releaseBindGroupLayout(layout);
    const pipeline = buffers.computePipelines(device.device, "sizes", source, &.{layout}, &.{"cs_sizes"})[0];
    defer @import("pipeline_share.zig").releaseComputePipeline(pipeline);
    var out: buffers.Growing = .{ .label = "sizes out", .least = 24 };
    defer out.deinit();
    _ = out.ensure(device.device, 24, null);
    var particles: buffers.Growing = .{ .label = "sizes particles", .least = 2 * @sizeOf(params.Particle) };
    defer particles.deinit();
    _ = particles.ensure(device.device, 0, null);
    particles.write(device.queue, 0, std.mem.sliceAsBytes(&[2]params.Particle{ .{}, .{ .travelled = 7, .size = 11 } }));
    var emitters: buffers.Growing = .{ .label = "sizes emitters", .least = 2 * @sizeOf(params.Emitter) };
    defer emitters.deinit();
    _ = emitters.ensure(device.device, 0, null);
    var last: params.Emitter = .{ .sheet = .{ 0, 0, 0, 10 } };
    last.forces[5].more[3] = 8;
    emitters.write(device.queue, 0, std.mem.sliceAsBytes(&[2]params.Emitter{ .{}, last }));
    var steps: buffers.Growing = .{ .label = "sizes steps", .least = 2 * @sizeOf(params.Step) };
    defer steps.deinit();
    _ = steps.ensure(device.device, 0, null);
    steps.write(device.queue, 0, std.mem.sliceAsBytes(&[2]params.Step{ .{}, .{ .wind = .{ 0, 0, 0, 9 } } }));
    const group = buffers.groupOf(device.device, "sizes", layout, &.{ .{ .buffer = &out }, .{ .buffer = &particles }, .{ .buffer = &emitters }, .{ .buffer = &steps } }, null);
    defer wgpu.wgpuBindGroupRelease(group);
    const encoder = buffers.newEncoder(device.device, "sizes");
    const pass = buffers.beginCompute(encoder, "sizes");
    wgpu.wgpuComputePassEncoderSetPipeline(pass, pipeline);
    wgpu.wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, null);
    wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass, 1, 1, 1);
    buffers.endCompute(pass);
    const back = compute.createReadbackBuffer(device.device, "sizes back", 24);
    defer wgpu.wgpuBufferRelease(back);
    wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, out.handle, 0, back, 0, 24);
    submit.submitEncoder(device.queue, encoder, "sizes");
    const bytes = compute.mapBufferSync(device.instance, back, 24) orelse return error.NoAnswer;
    defer wgpu.wgpuBufferUnmap(back);
    try testing.expectEqualSlices(f32, &.{ 7, 8, 9, 222, 10, 11 }, @as([*]const f32, @ptrCast(@alignCast(bytes)))[0..6]);
}

const everything =
    \\{"length": 2, "loop": true, "emitters": [
    \\  {"name": "point", "rate": 40, "life": [0.5, 1], "speed": [1, 3], "spread": 180, "gravity": 0.4, "collide": "ground", "bounce": 0.5},
    \\  {"name": "line", "rate": 30, "life": 0.8, "shape": {"kind": "line", "to": [2, 0, 1]}, "drift": 2, "forces": [{"kind": "push", "to": [0, 1, 0.2], "strength": 3}]},
    \\  {"name": "disc", "rate": 30, "life": 0.8, "shape": {"kind": "disc", "radius": 1.5, "inner": 0.4}, "direction": [0.3, 1, 0.1], "speed": 1, "forces": [{"kind": "vortex", "strength": 3, "grip": 4, "inward": 0.5, "lift": 1, "radius": 5}]},
    \\  {"name": "ring", "rate": 30, "life": 1.1, "shape": {"kind": "ring", "radius": 1, "arc": 200}, "speed": 2, "outward": 0.7, "forces": [{"kind": "noise", "strength": 4, "scale": 1.3, "octaves": 3, "speed": 0.7}]},
    \\  {"name": "sphere", "rate": 30, "life": 0.9, "shape": {"kind": "sphere", "radius": 0.8, "inner": 0.2}, "speed": 1.5, "outward": 1, "forces": [{"kind": "wind", "to": [3, 0, -1], "strength": 1, "grip": 2, "gust": 0.6}]},
    \\  {"name": "shell", "rate": 30, "life": 0.9, "shape": {"kind": "shell", "radius": 0.8}, "drag": 2, "speed": 4, "outward": 1, "forces": [{"kind": "pull", "at": [0, 1, 0], "strength": 12, "radius": 4, "arrive": 0.3, "over_life": [1, 0.2]}]},
    \\  {"name": "box", "rate": 30, "life": 0.9, "shape": {"kind": "box", "size": [2, 0.5, 1]}, "space": "effect", "speed": 1, "gravity": 1, "inherit": 0.5, "drift": 5, "forces": [{"kind": "pull", "toward": "target", "strength": 5}]},
    \\  {"name": "cone", "rate": 30, "life": 0.9, "shape": {"kind": "cone", "radius": 0.6}, "spread": 30, "speed": 3, "inherit": 1, "gravity": 1.5, "collide": "ground", "on_hit": "stick"},
    \\  {"name": "alive", "parent": {"emitter": "point", "on": "alive", "rate": 20}, "life": 0.3, "speed": 0.4, "spread": 90},
    \\  {"name": "death", "parent": {"emitter": "ring", "on": "death", "count": 5}, "life": [0.2, 0.5], "speed": 2, "spread": 180, "inherit": 0.5},
    \\  {"name": "hit", "parent": {"emitter": "point", "on": "hit", "count": 4}, "life": 0.4, "speed": 2, "spread": 60, "gravity": 1},
    \\  {"name": "birth", "parent": {"emitter": "death", "on": "birth", "count": 2}, "life": 0.2, "speed": 1, "spread": 180}
    \\]}
;

fn moving(frame: usize) system_mod.Place {
    const time = @as(f32, @floatFromInt(frame)) * tick_seconds;
    const half = 0.4 * time;
    return .{ .position = .{ @sin(time) * 2, 1.5, time * 0.8 }, .turned = .{ 0, @sin(half), 0, @cos(half) } };
}

/// A wind that is another at every place.
fn blowing(_: *anyopaque, place: [3]f32) [3]f32 {
    return .{ 4 + place[0], 0.3, place[2] - 2 };
}

test "effects: every shape, force and event does the same on the card as on the processor" {
    var bench = try Bench.init();
    defer bench.deinit();
    var system = system_mod.System.init(allocator, "");
    defer system.deinit();
    try put(&system, "everything", everything);
    system.enter(1, false);
    const handle = system.play(&.{ .name = "everything", .seed = 3, .size = 1.2, .place = moving(0), .target = .{ .place = .{ 1, 2, -1 } } }).?;
    const instance = system.instances.items[0];
    var whole = try WholeRun.init(allocator, instance);
    defer whole.deinit();
    for (1..100) |frame| {
        system.enter(frame + 1, false);
        _ = system.move(handle, moving(frame));
        system.tick(&.{ .wind = blowing }, tick_seconds);
        // The card is asked every frame but a few.
        if (frame % 10 != 3) try bench.run(&system, &.none, null);
    }
    whole.catchUp(instance);
    const agreement = try compare(&bench, &system, instance, &whole);
    // About 300 of the ring emitters' and as many of their children.
    try testing.expect(agreement.alive > 350);
    // Rounding may send one or two off a bounce the other way; no more.
    if (agreement.apart * 50 > agreement.alive) {
        std.debug.print("{d} of {d} are more than a centimetre apart, the furthest {d:.3} m\n", .{ agreement.apart, agreement.alive, agreement.furthest });
        return error.TestUnexpectedResult;
    }
    // Room for a burst that is not on is not looked at.
    try testing.expect(bench.simulation.counts.places_run <= bench.simulation.counts.places);
}

test "effects: who comes late sees the same particles as who looked every frame" {
    var early = try Bench.init();
    defer early.deinit();
    var late = try Bench.init();
    defer late.deinit();
    var system = system_mod.System.init(allocator, "");
    defer system.deinit();
    try put(&system, "everything", everything);
    system.enter(1, false);
    _ = system.play(&.{ .name = "everything", .seed = 8, .place = .{ .position = .{ 0, 1, 0 } } }).?;
    const instance = system.instances.items[0];
    for (1..45) |frame| {
        system.enter(frame + 1, false);
        system.tick(&.{}, tick_seconds);
        try early.run(&system, &.none, null);
    }
    try late.run(&system, &.none, null);
    for (instance.variant.compiled.emitters, 0..) |_, index| {
        const first = try early.read(&system, instance, index);
        defer allocator.free(first);
        const second = try late.read(&system, instance, index);
        defer allocator.free(second);
        for (first, second) |*mine, *other| {
            try testing.expectEqual(mine.life > 0, other.life > 0);
            if (mine.life == 0) continue;
            try testing.expectEqual(mine.serial, other.serial);
            for (mine.position, other.position) |left, right| try testing.expectApproxEqAbs(left, right, 1e-3);
        }
    }
}

test "effects: one that the processor runs and that is seen late leaves the others in step" {
    var bench = try Bench.init();
    defer bench.deinit();
    var system = system_mod.System.init(allocator, "");
    defer system.deinit();
    try put(&system, "stones",
        \\{"length": 4, "loop": true, "emitters": [{"name": "stones", "rate": 20, "life": 2, "speed": 2, "collide": "physics"}]}
    );
    try put(&system, "burst",
        \\{"length": 1, "emitters": [{"name": "stars", "burst": 40, "life": 2, "speed": [2, 5], "spread": 180},
        \\ {"name": "trails", "parent": {"emitter": "stars", "on": "alive", "rate": 20}, "life": 0.4}]}
    );
    // Nobody looks at the stones for forty steps, then at both of them.
    _ = system.play(&.{ .name = "stones", .seed = 2 }).?;
    for (0..40) |_| system.tick(&.{}, tick_seconds);
    _ = system.play(&.{ .name = "burst", .seed = 5 }).?;
    for (0..6) |_| system.tick(&.{}, tick_seconds);
    try bench.run(&system, &.none, null);
    const burst = system.instances.items[1];
    var whole = try WholeRun.init(allocator, burst);
    defer whole.deinit();
    whole.catchUp(burst);
    const agreement = try compare(&bench, &system, burst, &whole);
    try testing.expect(agreement.alive >= 40);
}

test "effects: another depth texture where the last one was is not taken for that one" {
    var bench = try Bench.init();
    defer bench.deinit();
    var system = system_mod.System.init(allocator, "");
    defer system.deinit();
    try put(&system, "sand",
        \\{"length": 5, "emitters": [{"name": "sand", "rate": 60, "life": 1, "collide": "screen"}]}
    );
    _ = system.play(&.{ .name = "sand" }).?;
    var sheet: effects_screen.Sheet = .{};
    defer sheet.deinit();
    sheet.ensure(bench.device.device, "effects test depth", 8, 8, wgpu.WGPUTextureFormat_Depth32Float);
    var depth: effects_sim.Depth = .{ .view = sheet.view, .generation = 4 };
    for ([_]u32{ 1, 1, 2, 2 }, 0..) |made, picture| {
        if (picture == 2) depth.generation += 1;
        system.tick(&.{}, tick_seconds);
        try bench.run(&system, &.none, depth);
        try testing.expectEqual(made, bench.simulation.groups_made);
    }
}

test "effects: places are given back, taken again and hold nothing of whoever had them" {
    var bench = try Bench.init();
    defer bench.deinit();
    var system = system_mod.System.init(allocator, "");
    defer system.deinit();
    try put(&system, "cloud",
        \\{"length": 10, "emitters": [{"name": "cloud", "burst": 500, "life": 10, "speed": 1, "spread": 180}]}
    );
    try put(&system, "few",
        \\{"length": 1, "emitters": [{"name": "few", "rate": 20, "most": 400, "life": 0.5}]}
    );
    system.enter(1, false);
    const cloud = system.play(&.{ .name = "cloud", .seed = 2 }).?;
    for (1..6) |frame| {
        system.enter(frame + 1, false);
        system.tick(&.{}, tick_seconds);
        try bench.run(&system, &.none, null);
    }
    try testing.expectEqual(@as(u32, 8), bench.simulation.places_taken.taken);
    // Its five hundred are in the middle of their lives, and stay on the card
    // as they are.
    try testing.expect(system.stop(cloud, .now));
    for (6..120) |frame| {
        system.enter(frame + 1, false);
        system.tick(&.{}, tick_seconds);
        try bench.run(&system, &.none, null);
    }
    try testing.expect(bench.simulation.idle());
    try testing.expectEqual(@as(u32, 0), bench.simulation.places_taken.taken);
    try testing.expectEqual(@as(u32, 0), bench.simulation.rows_taken.taken);
    system.enter(200, false);
    _ = system.play(&.{ .name = "few", .seed = 2 }).?;
    for (0..12) |frame| {
        system.enter(201 + frame, false);
        system.tick(&.{}, tick_seconds);
        try bench.run(&system, &.none, null);
    }
    const instance = system.instances.items[system.instances.items.len - 1];
    const particles = try bench.read(&system, instance, 0);
    defer allocator.free(particles);
    var alive: u32 = 0;
    for (particles) |*particle| alive += @intFromBool(particle.life > 0);
    try testing.expectEqual(instance.expected(0), alive);
}

test "effects: what is drawn no more makes room at once, and what there is no room for is counted" {
    var bench = try Bench.init();
    defer bench.deinit();
    // Two worlds, as a strip of pictures has: one to find the effect in, one to
    // draw it in. Each fills more than half of the room there is.
    var worlds: [2]system_mod.System = .{ .init(allocator, ""), .init(allocator, "") };
    defer for (&worlds) |*world| world.deinit();
    for (&worlds) |*world| {
        try put(world, "sand",
            \\{"length": 2, "emitters": [{"name": "sand", "burst": 150000, "life": 1}]}
        );
        world.enter(1, false);
        _ = world.play(&.{ .name = "sand", .seed = 3 }).?;
        world.tick(&.{}, tick_seconds);
    }
    const guests: [2]effects_sim.Guest = .{
        .{ .system = worlds[0].id, .instance = worlds[0].instances.items[0] },
        .{ .system = worlds[1].id, .instance = worlds[1].instances.items[0] },
    };
    try bench.run(&worlds[0], &.none, null);
    try testing.expect(bench.simulation.find(guests[0]) != null);
    try bench.run(&worlds[1], &.none, null);
    try testing.expect(bench.simulation.find(guests[1]) != null);
    try testing.expectEqual(@as(u32, 0), bench.simulation.counts.refused);
    // Both in one picture: whoever has its places keeps them.
    const encoder = buffers.newEncoder(bench.device.device, "effects test");
    try bench.simulation.run(encoder, &guests, &.none, null);
    submit.submitEncoder(bench.device.queue, encoder, "effects test");
    try testing.expect(bench.simulation.find(guests[0]) == null);
    try testing.expect(bench.simulation.find(guests[1]) != null);
    try testing.expectEqual(@as(u32, 1), bench.simulation.counts.refused);
}
