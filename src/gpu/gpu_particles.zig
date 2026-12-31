//! **GPU particle simulation** (docs/RENDERING.md → "Particles" → "GPU
//! simulation"): an emitter with `simulation: gpu` lives on the GPU — its
//! particles in a storage buffer of its own, stepped by a compute pass every
//! frame (`shaders/particles_gpu.wgsl`) and drawn straight from that buffer
//! (`particles.wgsl`'s `vs_gpu`).
//!
//! **Outside the world, on purpose.** Nothing about a GPU emitter's particles
//! is world state: `particles.tick` skips the emitter (it never gets a
//! `Pool`), the renderer keeps the buffers keyed by entity, and the clock is
//! the `time` the host renders with (`Session.elapsed`: it stands still while
//! paused, and running backwards — Stop, a scene load — empties the buffer
//! and starts again). So a replay, a state digest and a test never depend on
//! the GPU path, and the CPU simulation stays the deterministic default.
//!
//! What the CPU decides each frame, and the GPU does not: how many particles
//! are born (the start burst, the rate accumulator — the same rules as
//! `particles/system.zig`), into which slots of the ring, and with which
//! spawn numbers (the GPU's random stream is a hash of the seed and that
//! number). Everything per particle — ageing, gravity, drag, spin, the spawn
//! shape and cone — is the compute pass.
const std = @import("std");
const wgpu = @import("wgpu");
const passes = @import("passes.zig");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const world_matrices_mod = @import("../scene/world_matrices.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const weather_rules = @import("../environment/weather.zig");
const compute = @import("compute.zig");
const submit = @import("submit.zig");
const particles = @import("../particles/particles.zig");
const particle_pipeline_mod = @import("particle_pipeline.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;

/// One particle in the storage buffer (48 bytes; `GpuParticle` in WGSL).
pub const GpuParticle = extern struct {
    position: [3]f32,
    age: f32,
    velocity: [3]f32,
    /// 0: the slot is empty.
    lifetime: f32,
    rotation: f32,
    spin: f32,
    pad: [2]f32 = .{ 0, 0 },
};

/// One emitter's parameters for a frame (208 bytes; `GpuParams` in WGSL).
pub const Params = extern struct {
    origin: [4]f32,
    orientation: [4]f32,
    direction: [4]f32,
    gravity: [4]f32,
    shape_size: [4]f32,
    color_start: [4]f32,
    color_end: [4]f32,
    motion: [4]f32,
    sizes: [4]f32,
    spin: [4]f32,
    counts: [4]u32,
    more: [4]u32,
    wind: [4]f32,
};

comptime {
    std.debug.assert(@sizeOf(GpuParticle) == 48);
    std.debug.assert(@sizeOf(Params) == 208);
}

/// Invocations per compute workgroup (`@workgroup_size` in the shader).
const workgroup: u32 = 64;
/// The longest step one frame takes: a host that stalls for a second does
/// not fire a second's particles at once.
const max_step: f32 = 0.25;

/// One GPU emitter's buffers and the CPU-side bookkeeping of its emission.
pub const State = struct {
    particles: wgpu.WGPUBuffer,
    params: wgpu.WGPUBuffer,
    compute_group: wgpu.WGPUBindGroup,
    render_group: wgpu.WGPUBindGroup,
    capacity: u32,
    last_time: f32 = 0,
    accumulator: f32 = 0,
    next_slot: u32 = 0,
    spawned: u32 = 0,
    started: bool = false,
    /// Nothing has run yet: the first update steps by 0 whatever the clock.
    fresh: bool = true,
    /// Last processed `ParticleEmitter.gpu_burst_seq` / `gpu_clear_seq`.
    last_burst_seq: u32 = 0,
    last_burst_total: u32 = 0,
    last_clear_seq: u32 = 0,
    /// The update that last saw the emitter; older states are released.
    seen: u64 = 0,

    fn release(self: *State) void {
        wgpu.wgpuBindGroupRelease(self.compute_group);
        wgpu.wgpuBindGroupRelease(self.render_group);
        wgpu.wgpuBufferRelease(self.particles);
        wgpu.wgpuBufferRelease(self.params);
    }
};

pub const GpuParticles = struct {
    allocator: std.mem.Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// The compute pipeline, built the first frame a GPU emitter appears (a
    /// scene without one compiles no extra shader).
    pipeline: ?compute.ComputePipeline = null,
    /// The draw's group 2 layout (`ParticlePipeline.ensureGpu`), borrowed:
    /// the particle pipeline owns it. Null until the first GPU emitter.
    render_layout: ?wgpu.WGPUBindGroupLayout = null,
    states: std.AutoHashMapUnmanaged(Entity, State) = .empty,
    updates: u64 = 0,
    /// The emitters of one `update` as they were before it.
    before: std.ArrayList(struct { entity: Entity, state: State }) = .empty,

    pub fn init(allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) GpuParticles {
        return .{ .allocator = allocator, .device = device, .queue = queue };
    }

    pub fn deinit(self: *GpuParticles) void {
        var states = self.states.valueIterator();
        while (states.next()) |state| state.release();
        self.states.deinit(self.allocator);
        self.before.deinit(self.allocator);
        if (self.pipeline) |*pipeline| pipeline.deinit();
    }

    /// The compute pipeline and the draw's group-2 layout, built on first use.
    fn ensure(self: *GpuParticles, particle_pipeline: *particle_pipeline_mod.ParticlePipeline) void {
        if (self.render_layout == null) self.render_layout = particle_pipeline.ensureGpu();
        if (self.pipeline != null) return;
        const source = @embedFile("../shaders/particles_gpu_common.wgsl") ++ @embedFile("../shaders/particles_gpu.wgsl");
        const entries = [_]wgpu.WGPUBindGroupLayoutEntry{
            compute.storageBufferEntry(0, false),
            compute.uniformBufferEntry(1),
        };
        self.pipeline = compute.ComputePipeline.init(self.device, "particles_gpu", source, "cs_main", &entries);
    }

    /// The state of `entity`'s GPU emitter, or null.
    pub fn stateOf(self: *const GpuParticles, entity: Entity) ?*const State {
        return self.states.getPtr(entity);
    }

    /// Step every GPU emitter of `world` to `time` (seconds of simulation)
    /// and submit their compute passes in one command buffer. `matrices` is
    /// the renderer's world-matrix pass for this frame (the emitters spawn
    /// at their world position and rotation).
    pub fn update(self: *GpuParticles, world: *const World, matrices: *const world_matrices_mod.WorldMatrices, time: f32, particle_pipeline: *particle_pipeline_mod.ParticlePipeline) !void {
        self.updates +%= 1;
        self.before.clearRetainingCapacity();
        var encoder: ?wgpu.WGPUCommandEncoder = null;
        var pass: ?wgpu.WGPUComputePassEncoder = null;
        errdefer {
            if (pass) |compute_pass| {
                wgpu.wgpuComputePassEncoderEnd(compute_pass);
                wgpu.wgpuComputePassEncoderRelease(compute_pass);
            }
            if (encoder) |commands| wgpu.wgpuCommandEncoderRelease(commands);
        }
        for (world.entitiesWith(components.ParticleEmitter)) |entity| {
            const emitter = world.getComponent(entity, components.ParticleEmitter) orelse continue;
            if (emitter.simulation != .gpu) continue;
            const capacity = @min(emitter.max_particles, particles.max_capacity);
            if (capacity == 0) continue;
            self.ensure(particle_pipeline);
            const state = try self.stateFor(entity, capacity);
            state.seen = self.updates;
            try self.before.append(self.allocator, .{ .entity = entity, .state = state.* });

            var reset = false;
            var dt = time - state.last_time;
            if (state.fresh) {
                state.fresh = false;
                dt = 0;
            }
            if (dt < 0 or emitter.gpu_clear_seq != state.last_clear_seq) {
                // The clock ran backwards (Stop, a scene load) or `particles.clear` fired.
                reset = true;
                state.started = false;
                state.accumulator = 0;
                state.next_slot = 0;
                state.spawned = 0;
                state.last_clear_seq = emitter.gpu_clear_seq;
                state.last_burst_seq = emitter.gpu_burst_seq;
                state.last_burst_total = emitter.gpu_burst_count;
                if (dt < 0) dt = 0;
            }
            dt = @min(dt, max_step);
            state.last_time = time;

            var emit: u32 = 0;
            if (!state.started and emitter.playing) {
                state.started = true;
                emit +|= emitter.burst;
            }
            if (emitter.gpu_burst_seq != state.last_burst_seq) {
                const delta = emitter.gpu_burst_count -| state.last_burst_total;
                emit +|= if (delta > 0) delta else emitter.burst;
                state.last_burst_seq = emitter.gpu_burst_seq;
                state.last_burst_total = emitter.gpu_burst_count;
            }
            if (dt > 0 and emitter.playing and emitter.looping and emitter.rate > 0) {
                state.accumulator += emitter.rate * dt;
                const whole = @floor(state.accumulator);
                state.accumulator -= whole;
                emit +|= @intFromFloat(@min(whole, @as(f32, @floatFromInt(capacity))));
            }
            emit = @min(emit, capacity);
            if (!reset and emit == 0 and !(dt > 0)) continue;

            const params = paramsFor(emitter, world, matrices, entity, dt, capacity, state.next_slot, emit, state.spawned, reset);
            wgpu.wgpuQueueWriteBuffer(self.queue, state.params, 0, &params, @sizeOf(Params));
            if (encoder == null) {
                const encoder_desc = wgpu.WGPUCommandEncoderDescriptor{ .nextInChain = null, .label = wgpu.WGPUStringView{ .data = "particles_gpu", .length = 13 } };
                encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &encoder_desc);
                const pass_desc = wgpu.WGPUComputePassDescriptor{ .nextInChain = null, .label = wgpu.WGPUStringView{ .data = "particles_gpu", .length = 13 }, .timestampWrites = null };
                pass = passes.beginCompute(encoder.?, &pass_desc);
                wgpu.wgpuComputePassEncoderSetPipeline(pass.?, self.pipeline.?.handle);
            }
            wgpu.wgpuComputePassEncoderSetBindGroup(pass.?, 0, state.compute_group, 0, null);
            wgpu.wgpuComputePassEncoderDispatchWorkgroups(pass.?, (capacity + workgroup - 1) / workgroup, 1, 1);
            state.next_slot = (state.next_slot + emit) % capacity;
            state.spawned +%= emit;
        }
        if (pass) |compute_pass| {
            wgpu.wgpuComputePassEncoderEnd(compute_pass);
            wgpu.wgpuComputePassEncoderRelease(compute_pass);
        }
        if (encoder) |commands| {
            // A step the graphics card refused was not taken: the next picture takes it.
            if (!submit.submitEncoderChecked(self.queue, commands, "particles_gpu")) {
                for (self.before.items) |*one| self.states.getPtr(one.entity).?.* = one.state;
            }
        }
        self.prune();
    }

    /// How many of `entity`'s GPU particles are alive right now — the buffer
    /// copied back and counted (tests and debugging; it waits on the GPU).
    pub fn aliveCount(self: *GpuParticles, instance: wgpu.WGPUInstance, entity: Entity) !u32 {
        const state = self.states.getPtr(entity) orelse return 0;
        const size: u64 = @as(u64, state.capacity) * @sizeOf(GpuParticle);
        const readback = compute.createReadbackBuffer(self.device, "particles_gpu_readback", size);
        defer wgpu.wgpuBufferRelease(readback);
        const encoder_desc = wgpu.WGPUCommandEncoderDescriptor{ .nextInChain = null, .label = wgpu.WGPUStringView{ .data = "particles_gpu_copy", .length = 18 } };
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &encoder_desc);
        wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, state.particles, 0, readback, 0, size);
        // A dropped copy left the buffer empty: no count to read.
        if (!submit.submitEncoderChecked(self.queue, encoder, "particles_gpu_copy")) return error.ReadbackFailed;
        const mapped = compute.mapBufferSync(instance, readback, size) orelse return error.ReadbackFailed;
        defer wgpu.wgpuBufferUnmap(readback);
        const slots: [*]const GpuParticle = @ptrCast(@alignCast(mapped));
        var alive: u32 = 0;
        for (slots[0..state.capacity]) |slot| {
            if (slot.lifetime > 0 and slot.age < slot.lifetime) alive += 1;
        }
        return alive;
    }

    fn stateFor(self: *GpuParticles, entity: Entity, capacity: u32) !*State {
        const slot = try self.states.getOrPut(self.allocator, entity);
        if (slot.found_existing and slot.value_ptr.capacity == capacity) return slot.value_ptr;
        if (slot.found_existing) slot.value_ptr.release();
        const size: u64 = @as(u64, capacity) * @sizeOf(GpuParticle);
        // A new storage buffer is zeroed (WebGPU): every slot starts empty.
        const storage = compute.createStorageBuffer(self.device, "particles_gpu", size);
        const params_desc = wgpu.WGPUBufferDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "particles_gpu_params", .length = 20 },
            .usage = wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst,
            .size = @sizeOf(Params),
            .mappedAtCreation = @intFromBool(false),
        };
        const params = wgpu.wgpuDeviceCreateBuffer(self.device, &params_desc);
        const entries = [_]wgpu.WGPUBindGroupEntry{
            compute.bufferBindGroupEntry(0, storage, size),
            compute.bufferBindGroupEntry(1, params, @sizeOf(Params)),
        };
        const render_desc = wgpu.WGPUBindGroupDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "particles_gpu_draw", .length = 18 },
            .layout = self.render_layout.?,
            .entryCount = entries.len,
            .entries = &entries,
        };
        slot.value_ptr.* = .{
            .particles = storage,
            .params = params,
            .compute_group = self.pipeline.?.createBindGroup(&entries),
            .render_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &render_desc),
            .capacity = capacity,
        };
        return slot.value_ptr;
    }

    /// Release the state of every entity this update did not see (its
    /// emitter went back to the CPU, or it is gone).
    fn prune(self: *GpuParticles) void {
        var stale: [16]Entity = undefined;
        while (true) {
            var found: usize = 0;
            var entries = self.states.iterator();
            while (entries.next()) |entry| {
                if (entry.value_ptr.seen == self.updates) continue;
                stale[found] = entry.key_ptr.*;
                found += 1;
                if (found == stale.len) break;
            }
            if (found == 0) return;
            for (stale[0..found]) |entity| {
                var removed = self.states.fetchRemove(entity) orelse continue;
                removed.value.release();
            }
        }
    }
};

fn lanes(value: math.Vec) [4]f32 {
    return .{ value[0], value[1], value[2], value[3] };
}

fn paramsFor(
    emitter: *const components.ParticleEmitter,
    world: *const World,
    matrices: *const world_matrices_mod.WorldMatrices,
    entity: Entity,
    dt: f32,
    capacity: u32,
    first_slot: u32,
    emit: u32,
    spawned: u32,
    reset: bool,
) Params {
    const matrix = matrices.worldOf(entity);
    const placement = hierarchy.decompose(matrix);
    // The weather's wind there, along the axes its particles are kept in.
    const blown = weather_rules.windOn(world, .{ matrix[3][0], matrix[3][1], matrix[3][2] }, emitter.weather_wind);
    var wind = math.vec4(blown[0], blown[1], blown[2], 0);
    if (emitter.local_space and @reduce(.Or, wind != math.vec3_zero)) wind = math.mul(wind, zm.inverse(matrix));
    return .{
        .origin = .{ placement.position[0], placement.position[1], placement.position[2], 0 },
        .orientation = lanes(placement.rotation),
        .direction = .{ emitter.direction[0], emitter.direction[1], emitter.direction[2], math.toRadians(std.math.clamp(emitter.spread_deg, 0, 180)) },
        .gravity = .{ emitter.gravity[0], emitter.gravity[1], emitter.gravity[2], emitter.drag },
        .shape_size = .{ emitter.shape_size[0], emitter.shape_size[1], emitter.shape_size[2], @floatFromInt(@backingInt(emitter.shape)) },
        .color_start = lanes(emitter.color_start),
        .color_end = lanes(emitter.color_end),
        .motion = .{ emitter.speed, emitter.speed_jitter, emitter.lifetime, emitter.lifetime_jitter },
        .sizes = .{ emitter.size_start, emitter.size_end, dt, 0 },
        .spin = .{ math.toRadians(emitter.rotation_deg), math.toRadians(emitter.rotation_jitter_deg), math.toRadians(emitter.spin_deg), math.toRadians(emitter.spin_jitter_deg) },
        .counts = .{ capacity, first_slot, emit, emitter.seed },
        .more = .{ spawned, @intFromBool(reset), @intFromBool(emitter.local_space), 0 },
        .wind = .{ wind[0], wind[1], wind[2], 0 },
    };
}
