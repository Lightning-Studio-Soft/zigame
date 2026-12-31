//! **The one door every pass of a frame begins and ends through**, and the
//! timers behind it: what each pass cost on the GPU's own clock, and how many
//! pixels it shaded (docs/TESTING.md → "GPU time, pass by pass").
//!
//! `beginRender` / `endRender` (and the compute pair) are wgpu's own calls
//! while nobody is measuring: one load and a branch. Between
//! `PassTimers.beginFrame` and `endFrame` every pass begun on this thread
//! also writes the GPU's time at its start and its end into a query set,
//! under its own label, and counts its vertex and fragment shaders' invocations where
//! the device can. The answers come back a frame or two later on a window
//! (`latest`), or at once where the host waits for the GPU anyway (`bench
//! --render`).
//!
//! The device must have been asked for the features when it was made
//! (`requiredFeatures`); an adapter without timestamp queries, and the
//! browser, measure nothing and say so (`PassTimers.init` answers null).
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const submit = @import("submit.zig");
const gpu_timings = @import("../harness/gpu_timings.zig");

const native = builtin.cpu.arch != .wasm32;

/// Passes timed in one frame; the ones after it run untimed. A picture with everything in it has
/// close to 300.
pub const max_slots = 512;
/// Frames whose answers may be on their way at once: a window is at most
/// this far ahead of its GPU. With none free, a frame goes unmeasured.
const readback_count = 4;
const timestamp_bytes = max_slots * 2 * @sizeOf(u64);
/// One query of the counts: the vertices, then the fragments (a query answers its
/// statistics in the API's order, whatever order they were asked in).
const counts_per_query = 2;
/// The timestamps, then the counts (a query resolve's destination is 256-byte
/// aligned; both stretches are a whole number of those).
const buffer_bytes = timestamp_bytes + max_slots * counts_per_query * @sizeOf(u64);
/// Whether a query set's resolve waits by itself for the passes that write
/// it. Metal's does not: it ran while the frame's last pass was still being
/// drawn, so that pass began in this frame and ended in the one before
/// (measured on an M5). There the resolve is sent once the frame is done.
const resolve_waits = !builtin.os.tag.isDarwin();

/// The timers measuring the frame being drawn on this thread. A renderer is
/// used from one thread and its passes are recorded in between, so the passes
/// need no pointer handed down through every pipeline.
threadlocal var current: ?*PassTimers = null;

/// The frame whose passes this thread times now: the number its times will
/// carry (`gpu_timings.Frame.number`), and the newest times its timers have.
pub const Timed = struct { number: u64, newest: *const gpu_timings.Frame };

/// Null when this thread times no passes now.
pub fn timedFrame() ?Timed {
    if (comptime !native) return null;
    return if (current) |timers| .{ .number = timers.frame.number, .newest = &timers.latest_frame } else null;
}

/// Whether the passes this thread begins are being timed.
pub fn isTiming() bool {
    return current != null;
}

// ─── The door ────────────────────────────────────────────────────────────────

/// `wgpuCommandEncoderBeginRenderPass`, timed under the descriptor's label.
/// End it with `endRender`.
pub fn beginRender(encoder: wgpu.WGPUCommandEncoder, desc: *const wgpu.WGPURenderPassDescriptor) wgpu.WGPURenderPassEncoder {
    if (comptime native) if (current) |timers| if (timers.take(encoder, desc.label)) |slot| {
        const writes = timers.writesAt(slot);
        var timed = desc.*;
        timed.timestampWrites = &writes;
        const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &timed);
        if (timers.recording.fragment_set) |set| if (timers.counts) {
            timers.frame.fragments[slot] = timers.frame.counted;
            wgpu.wgpuRenderPassEncoderBeginPipelineStatisticsQuery(pass, set, timers.frame.counted);
            timers.frame.counted += 1;
            timers.counting = pass;
        };
        return pass;
    };
    return wgpu.wgpuCommandEncoderBeginRenderPass(encoder, desc);
}

/// End and release a pass `beginRender` began.
pub fn endRender(pass: wgpu.WGPURenderPassEncoder) void {
    if (comptime native) if (current) |timers| if (timers.counting == pass) {
        wgpu.wgpuRenderPassEncoderEndPipelineStatisticsQuery(pass);
        timers.counting = null;
    };
    wgpu.wgpuRenderPassEncoderEnd(pass);
    wgpu.wgpuRenderPassEncoderRelease(pass);
}

/// `wgpuCommandEncoderBeginComputePass`, timed under the descriptor's label.
/// End it as ever.
pub fn beginCompute(encoder: wgpu.WGPUCommandEncoder, desc: *const wgpu.WGPUComputePassDescriptor) wgpu.WGPUComputePassEncoder {
    if (comptime native) if (current) |timers| if (timers.take(encoder, desc.label)) |slot| {
        const writes = timers.writesAt(slot);
        var timed = desc.*;
        timed.timestampWrites = &writes;
        return wgpu.wgpuCommandEncoderBeginComputePass(encoder, &timed);
    };
    return wgpu.wgpuCommandEncoderBeginComputePass(encoder, desc);
}

/// What was recorded in `encoder` is with the graphics card (`submit.zig`): its passes will
/// write their stamps.
pub fn arrived(encoder: wgpu.WGPUCommandEncoder) void {
    if (comptime !native) return;
    const timers = current orelse return;
    for (timers.encoders[0..timers.held], 0..) |one, slot| if (one == encoder) timers.sent.set(slot);
}

/// A stretch of an encoder between two passes, for work whose passes
/// somebody else begins (the HUD's: dvui may swap its first for others).
/// Where an encoder cannot write a time between passes, the stretch's first
/// pass carries both (`writes`), and is the whole of it unless there were
/// more. Null when nothing measures it.
pub const Scope = struct {
    slot: u32,
    /// For the first pass's `timestampWrites`.
    writes: ?wgpu.WGPUPassTimestampWrites = null,

    /// `only_first`: the stretch was its first pass and no other.
    pub fn end(self: *const Scope, encoder: wgpu.WGPUCommandEncoder, only_first: bool) void {
        if (comptime !native) return;
        const timers = current orelse return;
        if (self.writes != null) {
            if (!only_first) timers.frame.partial.set(self.slot);
            return;
        }
        wgpu.wgpuCommandEncoderWriteTimestamp(encoder, timers.recording.set, self.slot * 2 + 1);
    }
};

pub fn beginScope(encoder: wgpu.WGPUCommandEncoder, name: []const u8) ?Scope {
    if (comptime !native) return null;
    const timers = current orelse return null;
    const slot = timers.take(encoder, .{ .data = name.ptr, .length = name.len }) orelse return null;
    if (!timers.scopes) return .{ .slot = slot, .writes = timers.writesAt(slot) };
    wgpu.wgpuCommandEncoderWriteTimestamp(encoder, timers.recording.set, slot * 2);
    return .{ .slot = slot };
}

/// **Whose shadow the next passes draw.** The renderer hands over the frame's
/// lights once (`setLights`), and the shadow passes say which one they are
/// for: its passes are then added up under its entity too
/// (`gpu_timings.Frame.owned`). Nothing at all while nobody measures.
pub const Lights = struct {
    /// The sun whose shadow the frame has.
    sun: ?u32 = null,
    /// The entity behind each light, at its place in the frame's list. The
    /// renderer's own: read until the frame ends.
    entities: []const u32 = &.{},
};

pub fn setLights(lights: Lights) void {
    if (comptime !native) return;
    const timers = current orelse return;
    if (timers.within == null) timers.lights = lights;
}

pub fn ofSun() void {
    if (comptime !native) return;
    const timers = current orelse return;
    if (timers.within == null) timers.owner = timers.lights.sun;
}

/// `index`: the light's place in the frame's list.
pub fn ofLight(index: u32) void {
    if (comptime !native) return;
    const timers = current orelse return;
    if (timers.within != null) return;
    timers.owner = if (index < timers.lights.entities.len) timers.lights.entities[index] else null;
}

pub fn ofNobody() void {
    if (comptime !native) return;
    if (current) |timers| timers.owner = null;
}

/// **A picture inside this one**: another renderer draws in the middle of the
/// frame (the 3D models on a screen, `model_views.zig`). Until `endWithin` all
/// its passes are told under `name`: under their own they would be taken for the
/// scene's, and its lights for entities of the game. `name` outlives the frame.
pub fn beginWithin(name: []const u8) void {
    if (comptime !native) return;
    const timers = current orelse return;
    timers.within = name;
    timers.owner = null;
}

pub fn endWithin() void {
    if (comptime !native) return;
    if (current) |timers| timers.within = null;
}

// ─── The features ────────────────────────────────────────────────────────────

/// The features the timers and the compressed textures use that `adapter` has,
/// for the device's descriptor: optional, so a device is never refused for want
/// of one.
pub const Features = struct {
    list: [4]wgpu.WGPUFeatureName = undefined,
    len: usize = 0,

    pub fn of(adapter: wgpu.WGPUAdapter) Features {
        var features = Features{};
        if (comptime !native) return features;
        for ([_]wgpu.WGPUFeatureName{
            wgpu.WGPUFeatureName_TimestampQuery,
            wgpu.WGPUNativeFeature_TimestampQueryInsideEncoders,
            wgpu.WGPUNativeFeature_PipelineStatisticsQuery,
            wgpu.WGPUFeatureName_TextureCompressionBC,
        }) |feature| {
            if (wgpu.wgpuAdapterHasFeature(adapter, feature) == 0) continue;
            features.list[features.len] = feature;
            features.len += 1;
        }
        return features;
    }

    pub fn ptr(self: *const Features) ?[*]const wgpu.WGPUFeatureName {
        return if (self.len == 0) null else &self.list;
    }
};

// ─── The timers ──────────────────────────────────────────────────────────────

/// `drawing`: the frame's commands are still running; `drawn`: they are done
/// and its queries may be resolved (both only without `resolve_waits`).
/// `pending`: its answers are on their way.
const ReadbackState = enum(u8) { idle, drawing, drawn, pending, ready, failed };

/// Which pass each query of a frame was.
const Recorded = struct {
    names: [max_slots]gpu_timings.Name = undefined,
    /// The pass's query in the fragment counts' set, or `no_fragments` (a
    /// compute pass, a scope, a device that cannot count).
    fragments: [max_slots]u32 = undefined,
    /// The entity behind the pass (`ofLight`), or null.
    owners: [max_slots]?u32 = undefined,
    used: u32 = 0,
    counted: u32 = 0,
    /// Queries whose two stamps are only a part of what their name ran.
    partial: std.StaticBitSet(max_slots) = .empty,
    number: u64 = 0,
    /// The caller's own number for the frame (`FrameClock.mark`).
    mark: u32 = 0,
};

const no_fragments: u32 = std.math.maxInt(u32);

/// One frame's queries, and its answers on their way back. The queries are
/// the frame's own: the next one is drawn before these are resolved.
const Readback = struct {
    buffer: wgpu.WGPUBuffer,
    set: wgpu.WGPUQuerySet,
    /// The fragment counts' set, where the device can count.
    fragment_set: ?wgpu.WGPUQuerySet,
    state: std.atomic.Value(ReadbackState) = .init(.idle),
    frame: Recorded = .{},
};

pub const PassTimers = struct {
    allocator: std.mem.Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    /// Whether an encoder may write a timestamp between passes (`Scope`).
    /// Metal says so and never writes one: an encoder with nothing in it is
    /// not run there.
    scopes: bool,
    resolve: wgpu.WGPUBuffer,
    /// Nanoseconds per tick.
    period: f64,
    /// `resolve_waits`, or false to resolve the late way on any backend.
    resolve_waits: bool = resolve_waits,
    /// On the heap: a callback holds a pointer to its readback.
    readbacks: *[readback_count]Readback,
    /// The one whose queries the frame being recorded writes.
    recording: *Readback,
    /// What each of its passes was recorded in, held until the frame ends: another encoder made
    /// in the meantime would have the same address. And which of them reached the card (`arrived`).
    encoders: [max_slots]wgpu.WGPUCommandEncoder = undefined,
    held: u32 = 0,
    sent: std.StaticBitSet(max_slots) = .empty,
    /// The frame being recorded.
    frame: Recorded = .{},
    counting: wgpu.WGPURenderPassEncoder = null,
    /// Whether a render pass's vertices and pixels are counted as well.
    counts: bool = true,
    /// The frame's lights, and the one the next passes are for (`ofLight`).
    lights: Lights = .{},
    owner: ?u32 = null,
    /// What every pass is called for now (`beginWithin`).
    within: ?[]const u8 = null,
    latest_frame: gpu_timings.Frame = .{},
    /// Whether `latest` has a frame nobody has taken.
    fresh: bool = false,
    /// Frames the GPU has answered for, and the mark of the last.
    answers: u64 = 0,
    latest_mark: u32 = 0,

    /// Null when `device` cannot time a pass (it was not asked to, its
    /// adapter cannot, or a browser runs it).
    pub fn init(allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) error{OutOfMemory}!?*PassTimers {
        if (comptime !native) return null;
        if (wgpu.wgpuDeviceHasFeature(device, wgpu.WGPUFeatureName_TimestampQuery) == 0) return null;
        const period = wgpu.wgpuQueueGetTimestampPeriod(queue);
        if (!(period > 0)) return null;
        const self = try allocator.create(PassTimers);
        errdefer allocator.destroy(self);
        const readbacks = try allocator.create([readback_count]Readback);
        const fragments = wgpu.wgpuDeviceHasFeature(device, wgpu.WGPUNativeFeature_PipelineStatisticsQuery) != 0;
        self.* = .{
            .allocator = allocator,
            .device = device,
            .queue = queue,
            .scopes = !builtin.os.tag.isDarwin() and wgpu.wgpuDeviceHasFeature(device, wgpu.WGPUNativeFeature_TimestampQueryInsideEncoders) != 0,
            .resolve = buffer(device, "pass_times_resolve", wgpu.WGPUBufferUsage_QueryResolve | wgpu.WGPUBufferUsage_CopySrc),
            .period = period,
            .readbacks = readbacks,
            .recording = &readbacks[0],
        };
        for (readbacks) |*readback| readback.* = .{
            .buffer = buffer(device, "pass_times_readback", wgpu.WGPUBufferUsage_MapRead | wgpu.WGPUBufferUsage_CopyDst),
            .set = wgpu.wgpuDeviceCreateQuerySet(device, &.{ .label = text("pass_times"), .type = wgpu.WGPUQueryType_Timestamp, .count = max_slots * 2 }),
            .fragment_set = if (fragments) fragmentSet(device) else null,
        };
        return self;
    }

    pub fn deinit(self: *PassTimers) void {
        if (comptime !native) return;
        if (current == self) current = null;
        self.letGo();
        // A callback still on its way holds a pointer into `readbacks`: the
        // destroy cancels a mapping, and they are waited for before the free.
        for (self.readbacks) |*readback| {
            if (readback.state.load(.acquire) == .ready) wgpu.wgpuBufferUnmap(readback.buffer);
            wgpu.wgpuBufferDestroy(readback.buffer);
        }
        var polls: u32 = 0;
        while (polls < 1024 and self.anyPending()) : (polls += 1) _ = wgpu.wgpuDevicePoll(self.device, @intFromBool(true), null);
        for (self.readbacks) |*readback| {
            wgpu.wgpuBufferRelease(readback.buffer);
            wgpu.wgpuQuerySetRelease(readback.set);
            if (readback.fragment_set) |set| wgpu.wgpuQuerySetRelease(set);
        }
        wgpu.wgpuBufferRelease(self.resolve);
        self.allocator.destroy(self.readbacks);
        self.allocator.destroy(self);
    }

    fn anyPending(self: *const PassTimers) bool {
        for (self.readbacks) |*readback| switch (readback.state.load(.acquire)) {
            .drawing, .pending => return true,
            else => {},
        };
        return false;
    }

    /// Time every pass begun on this thread until `endFrame`.
    pub fn beginFrame(self: *PassTimers) void {
        if (comptime !native) return;
        self.collect();
        self.frame.used = 0;
        self.frame.counted = 0;
        self.frame.partial = .empty;
        self.letGo();
        self.frame.number += 1;
        self.frame.mark = 0;
        self.counting = null;
        self.lights = .{};
        self.owner = null;
        self.within = null;
        current = null;
        for (self.readbacks) |*readback| {
            if (readback.state.load(.acquire) != .idle) continue;
            self.recording = readback;
            current = self;
            return;
        }
    }

    /// Stop timing, and send this frame's answers on their way back, at once
    /// or when its commands are done.
    pub fn endFrame(self: *PassTimers) void {
        if (comptime !native) return;
        if (current != self) return;
        current = null;
        defer self.letGo();
        if (self.frame.used == 0) return;
        // The card waits for every stamp it is asked for (Vulkan). That of a pass whose work was
        // refused, or broke off, is never written, and the card would stand still until its driver
        // resets it: such a frame goes unmeasured.
        if (self.sent.count() != self.frame.used) return;
        const readback = self.recording;
        readback.frame = self.frame;
        if (self.resolve_waits) return self.fetch(readback);
        readback.state.store(.drawing, .release);
        _ = wgpu.wgpuQueueOnSubmittedWorkDone(self.queue, .{
            .nextInChain = null,
            .mode = wgpu.WGPUCallbackMode_AllowSpontaneous,
            .callback = &finished,
            .userdata1 = @ptrCast(readback),
            .userdata2 = null,
        });
    }

    fn letGo(self: *PassTimers) void {
        for (self.encoders[0..self.held]) |encoder| wgpu.wgpuCommandEncoderRelease(encoder);
        self.held = 0;
        self.sent = .empty;
    }

    /// Resolve a frame's queries and map the answers.
    fn fetch(self: *PassTimers, readback: *Readback) void {
        const encoder = wgpu.wgpuDeviceCreateCommandEncoder(self.device, &.{ .label = text("pass_times") });
        wgpu.wgpuCommandEncoderResolveQuerySet(encoder, readback.set, 0, readback.frame.used * 2, self.resolve, 0);
        if (readback.fragment_set) |set| if (readback.frame.counted > 0) {
            wgpu.wgpuCommandEncoderResolveQuerySet(encoder, set, 0, readback.frame.counted, self.resolve, timestamp_bytes);
        };
        wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, self.resolve, 0, readback.buffer, 0, buffer_bytes);
        submit.submitEncoder(self.queue, encoder, "pass_times");
        readback.state.store(.pending, .release);
        _ = wgpu.wgpuBufferMapAsync(readback.buffer, wgpu.WGPUMapMode_Read, 0, buffer_bytes, .{
            .nextInChain = null,
            .mode = wgpu.WGPUCallbackMode_AllowSpontaneous,
            .callback = &mapped,
            .userdata1 = @ptrCast(readback),
            .userdata2 = null,
        });
    }

    /// The newest frame whose answers have come back, once: null until
    /// another one has.
    pub fn latest(self: *PassTimers) ?*const gpu_timings.Frame {
        self.collect();
        defer self.fresh = false;
        return if (self.fresh) &self.latest_frame else null;
    }

    /// Wait for the GPU and for every answer it owes, so `latest` is the
    /// frame just ended: for a host that waits for its frame anyway.
    pub fn finish(self: *PassTimers) void {
        if (comptime !native) return;
        // Late answers take a second wait: the frame, then its resolve.
        for (0..2) |_| {
            _ = wgpu.wgpuDevicePoll(self.device, @intFromBool(true), null);
            self.collect();
            if (!self.anyPending()) return;
        }
        _ = wgpu.wgpuDevicePoll(self.device, @intFromBool(true), null);
    }

    /// Read every answer that has landed, and ask for those of a frame that
    /// is done. Never waits (`finish` does).
    fn collect(self: *PassTimers) void {
        if (comptime !native) return;
        if (self.anyPending()) _ = wgpu.wgpuDevicePoll(self.device, @intFromBool(false), null);
        for (self.readbacks) |*readback| switch (readback.state.load(.acquire)) {
            .idle, .drawing, .pending => {},
            .drawn => self.fetch(readback),
            .failed => readback.state.store(.idle, .release),
            .ready => {
                self.read(readback);
                wgpu.wgpuBufferUnmap(readback.buffer);
                readback.state.store(.idle, .release);
            },
        };
    }

    fn read(self: *PassTimers, readback: *const Readback) void {
        const bytes = wgpu.wgpuBufferGetConstMappedRange(readback.buffer, 0, buffer_bytes) orelse return;
        const words: [*]const u64 = @ptrCast(@alignCast(bytes));
        var frame = gpu_timings.Frame{};
        var spans: [max_slots]gpu_timings.Stamps = undefined;
        var timed: usize = 0;
        for (0..readback.frame.used) |slot| {
            const start = words[slot * 2];
            const end = words[slot * 2 + 1];
            const query = readback.frame.fragments[slot];
            const counts: [counts_per_query]u64 = if (query == no_fragments) @splat(0) else words[timestamp_bytes / @sizeOf(u64) + @as(usize, query) * counts_per_query ..][0..counts_per_query].*;
            var ticks = if (readback.frame.partial.isSet(slot)) null else ticksOf(start, end);
            if (ticks != null) {
                spans[timed] = .{ .start = start, .end = end };
                timed += 1;
                ticks = gpu_timings.added(spans[0..timed]);
            }
            const time = if (ticks) |count| self.toNs(count) else null;
            frame.add(readback.frame.names[slot], time, counts[1]);
            frame.addVertices(readback.frame.names[slot], counts[0]);
            if (readback.frame.owners[slot]) |owner| frame.addOwned(owner, time, counts[0]);
        }
        if (timed == readback.frame.used) {
            var ended: u64 = 0;
            for (spans[0..timed]) |span| ended = @max(ended, span.end);
            frame.ended_ns = self.toNs(ended);
            frame.span_ns = self.toNs(gpu_timings.covered(spans[0..timed]));
        }
        frame.number = readback.frame.number;
        self.latest_frame = frame;
        self.latest_mark = readback.frame.mark;
        self.fresh = true;
        self.answers += 1;
    }

    /// What a pass took, or null when its two stamps are not one pass's: a
    /// clock reset between them, one never written (0), or the value a driver
    /// gives for an error (all ones).
    pub fn ticksOf(start: u64, end: u64) ?u64 {
        if (start == 0 or end < start or end == std.math.maxInt(u64)) return null;
        return end - start;
    }

    fn toNs(self: *const PassTimers, ticks: u64) u64 {
        return nsOf(ticks, self.period);
    }

    /// `ticks` of `period` nanoseconds each. A stamp counts from any moment: one that goes past the end of
    /// 64 bits is the most there is.
    pub fn nsOf(ticks: u64, period: f64) u64 {
        return std.math.lossyCast(u64, @as(f64, @floatFromInt(ticks)) * period);
    }

    fn take(self: *PassTimers, encoder: wgpu.WGPUCommandEncoder, label: wgpu.WGPUStringView) ?u32 {
        const frame = &self.frame;
        if (frame.used == max_slots) return null;
        const slot = frame.used;
        frame.used += 1;
        frame.names[slot] = .of(self.within orelse if (label.data == null or label.length == 0) "unnamed" else label.data[0..label.length]);
        frame.fragments[slot] = no_fragments;
        frame.owners[slot] = self.owner;
        wgpu.wgpuCommandEncoderAddRef(encoder);
        self.encoders[slot] = encoder;
        self.held = frame.used;
        return slot;
    }

    fn writesAt(self: *const PassTimers, slot: u32) wgpu.WGPUPassTimestampWrites {
        return .{ .querySet = self.recording.set, .beginningOfPassWriteIndex = slot * 2, .endOfPassWriteIndex = slot * 2 + 1 };
    }

    fn finished(status: wgpu.WGPUQueueWorkDoneStatus, _: wgpu.WGPUStringView, userdata1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const readback: *Readback = @ptrCast(@alignCast(userdata1));
        readback.state.store(if (status == wgpu.WGPUQueueWorkDoneStatus_Success) .drawn else .idle, .release);
    }

    fn mapped(status: wgpu.WGPUMapAsyncStatus, _: wgpu.WGPUStringView, userdata1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
        const readback: *Readback = @ptrCast(@alignCast(userdata1));
        readback.state.store(if (status == wgpu.WGPUMapAsyncStatus_Success) .ready else .failed, .release);
    }
};

/// **A host's timers**: made on the device the first time a frame is asked to
/// be timed, so a host that never asks holds nothing.
pub const FrameClock = struct {
    timers: ?*PassTimers = null,
    /// This device cannot time a pass: not asked again.
    cannot: bool = false,

    pub fn deinit(self: *FrameClock) void {
        if (self.timers) |timers| timers.deinit();
        self.* = .{};
    }

    /// Time every pass this thread begins until `end`, and count its vertices
    /// and pixels.
    pub fn begin(self: *FrameClock, allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) void {
        self.beginFrame(allocator, device, queue, true);
    }

    /// `begin` without the counts: for a window that wants to know how long the
    /// GPU works and nothing else (`scale_hold.zig`).
    pub fn beginTimes(self: *FrameClock, allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) void {
        self.beginFrame(allocator, device, queue, false);
    }

    fn beginFrame(self: *FrameClock, allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, counts: bool) void {
        if (self.timers == null and !self.cannot) {
            self.timers = PassTimers.init(allocator, device, queue) catch null;
            self.cannot = self.timers == null;
        }
        const timers = self.timers orelse return;
        timers.counts = counts;
        timers.beginFrame();
    }

    pub fn end(self: *FrameClock) void {
        if (self.timers) |timers| timers.endFrame();
    }

    /// Wait for this frame's answers (`PassTimers.finish`).
    pub fn finish(self: *FrameClock) void {
        if (self.timers) |timers| timers.finish();
    }

    /// The newest frame the GPU has answered for (`PassTimers.latest`).
    pub fn latest(self: *FrameClock) ?*const gpu_timings.Frame {
        return if (self.timers) |timers| timers.latest() else null;
    }

    /// Give the frame that has begun a number of the caller's own. Its answer
    /// comes back a few frames later and brings the number along (`worked`).
    pub fn mark(self: *FrameClock, number: u32) void {
        if (self.timers) |timers| timers.frame.mark = number;
    }

    /// How long the GPU worked on a frame.
    pub const Worked = struct {
        milliseconds: f32,
        /// The number the frame was given (`mark`), or 0.
        mark: u32,
    };

    /// How long the GPU worked on the newest frame it has answered for, once
    /// for each caller's own `heard`. `latest` still hands the frame out to
    /// whoever shows it.
    pub fn worked(self: *FrameClock, heard: *u64) ?Worked {
        const timers = self.timers orelse return null;
        timers.collect();
        if (timers.answers == heard.*) return null;
        heard.* = timers.answers;
        return .{ .milliseconds = timers.latest_frame.workedMs() orelse return null, .mark = timers.latest_mark };
    }
};

fn fragmentSet(device: wgpu.WGPUDevice) wgpu.WGPUQuerySet {
    const statistics = [counts_per_query]wgpu.WGPUPipelineStatisticName{ wgpu.WGPUPipelineStatisticName_VertexShaderInvocations, wgpu.WGPUPipelineStatisticName_FragmentShaderInvocations };
    var extras = wgpu.WGPUQuerySetDescriptorExtras{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_QuerySetDescriptorExtras },
        .pipelineStatistics = &statistics,
        .pipelineStatisticCount = statistics.len,
    };
    return wgpu.wgpuDeviceCreateQuerySet(device, &.{
        .nextInChain = @ptrCast(&extras.chain),
        .label = text("pass_fragments"),
        .type = wgpu.WGPUNativeQueryType_PipelineStatistics,
        .count = max_slots,
    });
}

fn buffer(device: wgpu.WGPUDevice, comptime name: []const u8, usage: wgpu.WGPUBufferUsage) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &.{ .label = text(name), .usage = usage, .size = buffer_bytes, .mappedAtCreation = 0 });
}

fn text(comptime value: []const u8) wgpu.WGPUStringView {
    return .{ .data = value.ptr, .length = value.len };
}

test {
    _ = @import("passes_tests.zig");
}
