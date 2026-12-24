//! **One compile of each pipeline a device is asked for** (docs/RENDERING.md →
//! "Pipelines made once a device"). A device that opts in with `enable` keeps
//! the first shader module, bind group layout, pipeline layout and render or
//! compute pipeline made from each description, and hands that object out
//! again for the same description: a driver compiles a pipeline's shaders when
//! it is made, and a `WorldRenderer` makes dozens, so every renderer built on
//! one device paid the same compiles again (two thirds of a second each on a
//! desktop GPU's Vulkan driver). A device that has not opted in gets plain
//! `wgpuDeviceCreate*` calls, so a host with one renderer is unchanged.
//!
//! Every creation and release of those five kinds under `src/gpu/` goes
//! through here. A caller owns one reference of what it gets, exactly as from
//! wgpu, and gives it back with the matching `release*`; the share holds its
//! own until `disable`. Two descriptions are the same when every field is,
//! labels included, with each handle in them (a module, a layout) one this
//! share made; anything else (a chained extension, a handle made elsewhere)
//! is made as asked and not kept. What is kept is only what was made without
//! an error: a description wgpu refuses is made again outside the share's own
//! validation scope, so the caller's scope or the device's handler hears the error.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const blocking_io = @import("../util/blocking_io.zig");

/// The kinds of object the share keeps.
pub const Kind = enum(u8) { shader_module, bind_group_layout, pipeline_layout, render_pipeline, compute_pipeline };

/// A count per kind.
pub const PerKind = std.EnumArray(Kind, usize);

/// What one device's share has done (`counts`).
pub const Counts = struct {
    /// Objects asked for through the share.
    asked: PerKind = .initFill(0),
    /// Of those, the ones wgpu was asked to make.
    made: PerKind = .initFill(0),
    /// Objects the share keeps.
    held: PerKind = .initFill(0),
    /// Of those, the ones no caller holds: alive only for the next to ask.
    idle: PerKind = .initFill(0),

    fn add(self: *Counts, other: Counts) void {
        inline for (.{ "asked", "made", "held", "idle" }) |field| {
            for (&@field(self, field).values, @field(other, field).values) |*sum, value| sum.* += value;
        }
    }
};

const Object = struct {
    kind: Kind,
    handle: *anyopaque,
    /// References callers have been given and not released.
    refs: usize = 0,
};

const Device = struct {
    device: *anyopaque,
    instance: wgpu.WGPUInstance,
    objects: std.StringHashMapUnmanaged(*Object) = .empty,
    asked: PerKind = .initFill(0),
    made: PerKind = .initFill(0),

    fn counts(self: *const Device) Counts {
        var result: Counts = .{ .asked = self.asked, .made = self.made };
        var objects = self.objects.valueIterator();
        while (objects.next()) |object| {
            result.held.getPtr(object.*.kind).* += 1;
            if (object.*.refs == 0) result.idle.getPtr(object.*.kind).* += 1;
        }
        return result;
    }
};

const allocator = if (builtin.cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.smp_allocator;
var devices: std.ArrayList(*Device) = .empty;
/// Every kept object by its handle, for a key's handles and for `release*`.
var kept: std.AutoHashMapUnmanaged(usize, *Object) = .empty;
var locked: std.atomic.Value(bool) = .init(false);

fn lock() void {
    if (!builtin.single_threaded) {
        while (locked.swap(true, .acquire)) std.Thread.yield() catch {};
    }
}

fn unlock() void {
    if (!builtin.single_threaded) locked.store(false, .release);
}

/// Whether a thread is in the share now, for the tests.
pub fn isLocked() bool {
    return locked.load(.acquire);
}

/// Keep what `device` is asked for from now on. `instance` is the one it was
/// made from: the share settles its validation scope through it.
pub fn enable(device: wgpu.WGPUDevice, instance: wgpu.WGPUInstance) error{OutOfMemory}!void {
    const handle = device orelse return;
    lock();
    defer unlock();
    if (find(handle) != null) return;
    const entry = try allocator.create(Device);
    errdefer allocator.destroy(entry);
    entry.* = .{ .device = handle, .instance = instance };
    try devices.append(allocator, entry);
}

/// Release everything kept for `device` and stop keeping; before the device
/// itself is released. What callers still hold stays theirs.
pub fn disable(device: wgpu.WGPUDevice) void {
    const handle = device orelse return;
    lock();
    defer unlock();
    const entry = find(handle) orelse return;
    var objects = entry.objects.iterator();
    while (objects.next()) |pair| {
        const object = pair.value_ptr.*;
        _ = kept.remove(@intFromPtr(object.handle));
        releaseRaw(object.kind, object.handle);
        allocator.free(pair.key_ptr.*);
        allocator.destroy(object);
    }
    entry.objects.deinit(allocator);
    for (devices.items, 0..) |candidate, index| {
        if (candidate == entry) {
            _ = devices.swapRemove(index);
            break;
        }
    }
    allocator.destroy(entry);
}

/// What `device`'s share has done; all zero for a device that never opted in.
pub fn counts(device: wgpu.WGPUDevice) Counts {
    const handle = device orelse return .{};
    lock();
    defer unlock();
    const entry = find(handle) orelse return .{};
    return entry.counts();
}

/// The sum of `counts` over every device made from `instance`: what
/// `headless.census` takes off wgpu's own count, so a test counts what its
/// code holds, as it would without the share.
pub fn countsOn(instance: wgpu.WGPUInstance) Counts {
    lock();
    defer unlock();
    var total: Counts = .{};
    for (devices.items) |entry| {
        if (entry.instance == instance) total.add(entry.counts());
    }
    return total;
}

fn find(device: *anyopaque) ?*Device {
    for (devices.items) |entry| if (entry.device == device) return entry;
    return null;
}

/// `wgpuDeviceCreateShaderModule`, kept per device by its source.
pub fn shaderModule(device: wgpu.WGPUDevice, descriptor: *const wgpu.WGPUShaderModuleDescriptor) wgpu.WGPUShaderModule {
    return obtain(.shader_module, device, descriptor);
}

/// `wgpuDeviceCreateBindGroupLayout`, kept per device by its entries.
pub fn bindGroupLayout(device: wgpu.WGPUDevice, descriptor: *const wgpu.WGPUBindGroupLayoutDescriptor) wgpu.WGPUBindGroupLayout {
    return obtain(.bind_group_layout, device, descriptor);
}

/// `wgpuDeviceCreatePipelineLayout`, kept per device by its layouts.
pub fn pipelineLayout(device: wgpu.WGPUDevice, descriptor: *const wgpu.WGPUPipelineLayoutDescriptor) wgpu.WGPUPipelineLayout {
    return obtain(.pipeline_layout, device, descriptor);
}

/// How many render pipelines this thread has asked for, and how many compute
/// pipelines: what a test counts to know that a frame compiled none.
pub threadlocal var asked: u64 = 0;
pub threadlocal var asked_compute: u64 = 0;

/// `wgpuDeviceCreateRenderPipeline`, kept per device by its whole description.
pub fn renderPipeline(device: wgpu.WGPUDevice, descriptor: *const wgpu.WGPURenderPipelineDescriptor) wgpu.WGPURenderPipeline {
    asked += 1;
    return obtain(.render_pipeline, device, descriptor);
}

/// `wgpuDeviceCreateComputePipeline`, kept per device by its whole description.
pub fn computePipeline(device: wgpu.WGPUDevice, descriptor: *const wgpu.WGPUComputePipelineDescriptor) wgpu.WGPUComputePipeline {
    asked_compute += 1;
    return obtain(.compute_pipeline, device, descriptor);
}

/// `wgpuShaderModuleRelease` for what `shaderModule` gave.
pub fn releaseShaderModule(module: wgpu.WGPUShaderModule) void {
    giveBack(module);
    wgpu.wgpuShaderModuleRelease(module);
}

/// `wgpuBindGroupLayoutRelease` for what `bindGroupLayout` gave.
pub fn releaseBindGroupLayout(layout: wgpu.WGPUBindGroupLayout) void {
    giveBack(layout);
    wgpu.wgpuBindGroupLayoutRelease(layout);
}

/// `wgpuPipelineLayoutRelease` for what `pipelineLayout` gave.
pub fn releasePipelineLayout(layout: wgpu.WGPUPipelineLayout) void {
    giveBack(layout);
    wgpu.wgpuPipelineLayoutRelease(layout);
}

/// `wgpuRenderPipelineRelease` for what `renderPipeline` gave.
pub fn releaseRenderPipeline(pipeline: wgpu.WGPURenderPipeline) void {
    giveBack(pipeline);
    wgpu.wgpuRenderPipelineRelease(pipeline);
}

/// `wgpuComputePipelineRelease` for what `computePipeline` gave.
pub fn releaseComputePipeline(pipeline: wgpu.WGPUComputePipeline) void {
    giveBack(pipeline);
    wgpu.wgpuComputePipelineRelease(pipeline);
}

fn giveBack(handle: ?*anyopaque) void {
    const address = @intFromPtr(handle orelse return);
    lock();
    defer unlock();
    const object = kept.get(address) orelse return;
    object.refs -|= 1;
}

fn Handle(comptime kind: Kind) type {
    return switch (kind) {
        .shader_module => wgpu.WGPUShaderModule,
        .bind_group_layout => wgpu.WGPUBindGroupLayout,
        .pipeline_layout => wgpu.WGPUPipelineLayout,
        .render_pipeline => wgpu.WGPURenderPipeline,
        .compute_pipeline => wgpu.WGPUComputePipeline,
    };
}

/// Render and compute pipelines made since the program started, on every
/// device: a frame that made some spent its time compiling their shaders
/// (docs/TESTING.md → "The last ten minutes").
var pipelines_made: std.atomic.Value(usize) = .init(0);

/// What this thread makes just now was ordered of `pipeline_builder.zig`, and
/// may be made beside the frames: that knows which frame waited for it.
pub threadlocal var ordered = false;

pub fn pipelinesMade() usize {
    return pipelines_made.load(.monotonic);
}

/// Nanoseconds the threads that draw have waited for pipelines, on every device:
/// for those they made, and those of an order they could not go on without. Not counted
/// on a page: the browser compiles there, nobody asks, and wasm32 adds to no 64 bits at once.
const waits_counted = !builtin.cpu.arch.isWasm();
var waited_ns: std.atomic.Value(u64) = .init(0);

pub fn waitedNs() u64 {
    if (comptime !waits_counted) return 0;
    return waited_ns.load(.monotonic);
}

/// **A thread that draws waits for a pipeline**, from here to `end`.
pub const Wait = struct {
    began_ns: i96,

    pub fn begin() Wait {
        return .{ .began_ns = nowNs() };
    }

    pub fn end(self: Wait) void {
        if (comptime !waits_counted) return;
        _ = waited_ns.fetchAdd(@intCast(@max(0, nowNs() - self.began_ns)), .monotonic);
    }

    fn nowNs() i96 {
        if (comptime !waits_counted) return 0;
        return std.Io.Timestamp.now(blocking_io.io(), .awake).nanoseconds;
    }
};

fn createRaw(comptime kind: Kind, device: wgpu.WGPUDevice, descriptor: anytype) Handle(kind) {
    const drawing = (kind == .render_pipeline or kind == .compute_pipeline) and !ordered;
    if (drawing) _ = pipelines_made.fetchAdd(1, .monotonic);
    const wait: ?Wait = if (drawing) .begin() else null;
    defer if (wait) |waited| waited.end();
    return switch (kind) {
        .shader_module => wgpu.wgpuDeviceCreateShaderModule(device, descriptor),
        .bind_group_layout => wgpu.wgpuDeviceCreateBindGroupLayout(device, descriptor),
        .pipeline_layout => wgpu.wgpuDeviceCreatePipelineLayout(device, descriptor),
        .render_pipeline => wgpu.wgpuDeviceCreateRenderPipeline(device, descriptor),
        .compute_pipeline => wgpu.wgpuDeviceCreateComputePipeline(device, descriptor),
    };
}

fn releaseRaw(kind: Kind, handle: *anyopaque) void {
    switch (kind) {
        .shader_module => wgpu.wgpuShaderModuleRelease(@ptrCast(handle)),
        .bind_group_layout => wgpu.wgpuBindGroupLayoutRelease(@ptrCast(handle)),
        .pipeline_layout => wgpu.wgpuPipelineLayoutRelease(@ptrCast(handle)),
        .render_pipeline => wgpu.wgpuRenderPipelineRelease(@ptrCast(handle)),
        .compute_pipeline => wgpu.wgpuComputePipelineRelease(@ptrCast(handle)),
    }
}

fn addRef(kind: Kind, handle: *anyopaque) void {
    switch (kind) {
        .shader_module => wgpu.wgpuShaderModuleAddRef(@ptrCast(handle)),
        .bind_group_layout => wgpu.wgpuBindGroupLayoutAddRef(@ptrCast(handle)),
        .pipeline_layout => wgpu.wgpuPipelineLayoutAddRef(@ptrCast(handle)),
        .render_pipeline => wgpu.wgpuRenderPipelineAddRef(@ptrCast(handle)),
        .compute_pipeline => wgpu.wgpuComputePipelineAddRef(@ptrCast(handle)),
    }
}

fn obtain(comptime kind: Kind, device: wgpu.WGPUDevice, descriptor: anytype) Handle(kind) {
    const device_handle = device orelse return createRaw(kind, device, descriptor);
    lock();
    const entry = find(device_handle) orelse {
        // Nothing is kept for it, so its threads need not wait for each other.
        unlock();
        return createRaw(kind, device, descriptor);
    };
    defer unlock();
    entry.asked.getPtr(kind).* += 1;

    var key: Key = .{};
    defer key.bytes.deinit(allocator);
    key.byte(@backingInt(kind));
    if (!key.describe(descriptor) or key.failed) {
        entry.made.getPtr(kind).* += 1;
        return createRaw(kind, device, descriptor);
    }
    if (entry.objects.get(key.bytes.items)) |object| {
        addRef(kind, object.handle);
        object.refs += 1;
        return @ptrCast(object.handle);
    }

    entry.made.getPtr(kind).* += 1;
    // Validation only: the pinned wgpu-native panics on the `Internal` filter
    // ("invalid error filter"), and an out-of-memory error with no scope of
    // the caller's ends the process either way.
    wgpu.wgpuDevicePushErrorScope(device, wgpu.WGPUErrorFilter_Validation);
    const made = createRaw(kind, device, descriptor);
    const clean = popClean(device, entry.instance);
    const handle: *anyopaque = made orelse return made;
    if (!clean) {
        // Made again outside the share's scopes, so whoever listens hears why.
        releaseRaw(kind, handle);
        return createRaw(kind, device, descriptor);
    }
    const object = keep(kind, entry, key.bytes.items, handle) catch return made;
    addRef(kind, handle);
    object.refs += 1;
    return made;
}

fn keep(kind: Kind, entry: *Device, key: []const u8, handle: *anyopaque) error{OutOfMemory}!*Object {
    const owned_key = try allocator.dupe(u8, key);
    errdefer allocator.free(owned_key);
    const object = try allocator.create(Object);
    errdefer allocator.destroy(object);
    object.* = .{ .kind = kind, .handle = handle };
    try entry.objects.ensureUnusedCapacity(allocator, 1);
    try kept.ensureUnusedCapacity(allocator, 1);
    entry.objects.putAssumeCapacity(owned_key, object);
    kept.putAssumeCapacity(@intFromPtr(handle), object);
    return object;
}

/// Pop one error scope; true when it caught nothing. A scope that does not
/// settle counts as an error, so nothing unsure is kept.
fn popClean(device: wgpu.WGPUDevice, instance: wgpu.WGPUInstance) bool {
    const Reply = struct { settled: bool = false, clean: bool = false };
    var reply: Reply = .{};
    _ = wgpu.wgpuDevicePopErrorScope(device, .{
        .nextInChain = null,
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn popped(status: wgpu.WGPUPopErrorScopeStatus, kind: wgpu.WGPUErrorType, _: wgpu.WGPUStringView, userdata1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                const out: *Reply = @ptrCast(@alignCast(userdata1));
                out.settled = true;
                out.clean = status == wgpu.WGPUPopErrorScopeStatus_Success and kind == wgpu.WGPUErrorType_NoError;
            }
        }.popped,
        .userdata1 = @ptrCast(&reply),
        .userdata2 = null,
    });
    var polls: u32 = 0;
    while (!reply.settled and polls < 4096) : (polls += 1) wgpu.wgpuInstanceProcessEvents(instance);
    return reply.settled and reply.clean;
}

/// A description written out field by field: what two descriptions are
/// compared by. `describe` answers false for one the share cannot compare.
const Key = struct {
    bytes: std.ArrayList(u8) = .empty,
    failed: bool = false,

    fn byte(self: *Key, value: u8) void {
        self.bytes.append(allocator, value) catch {
            self.failed = true;
        };
    }

    fn raw(self: *Key, data: []const u8) void {
        self.bytes.appendSlice(allocator, data) catch {
            self.failed = true;
        };
    }

    fn number(self: *Key, value: anytype) void {
        self.raw(std.mem.asBytes(&value));
    }

    fn string(self: *Key, view: wgpu.WGPUStringView) void {
        const text: []const u8 = if (view.data == null)
            ""
        else if (view.length == std.math.maxInt(usize))
            std.mem.span(@as([*:0]const u8, @ptrCast(view.data)))
        else
            view.data[0..view.length];
        self.number(@as(u64, text.len));
        self.byte(@intFromBool(view.data != null));
        self.raw(text);
    }

    /// A handle this share keeps, by its address; false for any other.
    fn handle(self: *Key, value: ?*anyopaque, kind: Kind) bool {
        const address = @intFromPtr(value orelse return false);
        const object = kept.get(address) orelse return false;
        if (object.kind != kind) return false;
        self.number(@as(u64, address));
        return true;
    }

    /// A struct of numbers and nested such structs, each `nextInChain` null.
    fn plain(self: *Key, value: anytype) bool {
        const T = @TypeOf(value);
        if (T == wgpu.WGPUStringView) {
            self.string(value);
            return true;
        }
        switch (@typeInfo(T)) {
            .int, .float, .bool => self.number(value),
            .@"struct" => |info| inline for (info.field_names, info.field_types) |name, Field| {
                if (comptime std.mem.eql(u8, name, "nextInChain")) {
                    if (@field(value, name) != null) return false;
                } else if (!self.plain(@as(Field, @field(value, name)))) return false;
            },
            else => @compileError("pipeline_share: write " ++ @typeName(T) ++ " out by hand"),
        }
        return true;
    }

    fn constants(self: *Key, count: usize, entries: [*c]const wgpu.WGPUConstantEntry) bool {
        self.number(@as(u64, count));
        if (count == 0) return true;
        for (entries[0..count]) |entry| if (!self.plain(entry)) return false;
        return true;
    }

    fn describe(self: *Key, descriptor: anytype) bool {
        const Descriptor = @typeInfo(@TypeOf(descriptor)).pointer.child;
        if (Descriptor != wgpu.WGPUShaderModuleDescriptor and descriptor.nextInChain != null) return false;
        self.string(descriptor.label);
        switch (Descriptor) {
            wgpu.WGPUShaderModuleDescriptor => {
                // WGSL source, and nothing chained after it.
                const chain = descriptor.nextInChain;
                if (chain == null) return false;
                if (chain.*.sType != wgpu.WGPUSType_ShaderSourceWGSL or chain.*.next != null) return false;
                const source: *const wgpu.WGPUShaderSourceWGSL = @ptrCast(@alignCast(chain));
                self.string(source.code);
            },
            wgpu.WGPUBindGroupLayoutDescriptor => {
                self.number(@as(u64, descriptor.entryCount));
                if (descriptor.entryCount > 0) {
                    for (descriptor.entries[0..descriptor.entryCount]) |entry| if (!self.plain(entry)) return false;
                }
            },
            wgpu.WGPUPipelineLayoutDescriptor => {
                self.number(descriptor.immediateSize);
                self.number(@as(u64, descriptor.bindGroupLayoutCount));
                if (descriptor.bindGroupLayoutCount > 0) {
                    for (descriptor.bindGroupLayouts[0..descriptor.bindGroupLayoutCount]) |layout| {
                        if (!self.handle(layout, .bind_group_layout)) return false;
                    }
                }
            },
            wgpu.WGPURenderPipelineDescriptor => {
                if (!self.handle(descriptor.layout, .pipeline_layout)) return false;
                if (!self.vertex(descriptor.vertex)) return false;
                if (!self.plain(descriptor.primitive)) return false;
                if (!self.plain(descriptor.multisample)) return false;
                self.byte(@intFromBool(descriptor.depthStencil != null));
                if (descriptor.depthStencil != null and !self.plain(descriptor.depthStencil.*)) return false;
                self.byte(@intFromBool(descriptor.fragment != null));
                if (descriptor.fragment != null and !self.fragment(descriptor.fragment.*)) return false;
            },
            wgpu.WGPUComputePipelineDescriptor => {
                if (!self.handle(descriptor.layout, .pipeline_layout)) return false;
                const stage = descriptor.compute;
                if (stage.nextInChain != null) return false;
                if (!self.handle(stage.module, .shader_module)) return false;
                self.string(stage.entryPoint);
                if (!self.constants(stage.constantCount, stage.constants)) return false;
            },
            else => @compileError("pipeline_share: no key for " ++ @typeName(Descriptor)),
        }
        return true;
    }

    fn vertex(self: *Key, stage: wgpu.WGPUVertexState) bool {
        if (stage.nextInChain != null) return false;
        if (!self.handle(stage.module, .shader_module)) return false;
        self.string(stage.entryPoint);
        if (!self.constants(stage.constantCount, stage.constants)) return false;
        self.number(@as(u64, stage.bufferCount));
        if (stage.bufferCount == 0) return true;
        for (stage.buffers[0..stage.bufferCount]) |buffer| {
            if (buffer.nextInChain != null) return false;
            self.number(buffer.stepMode);
            self.number(buffer.arrayStride);
            self.number(@as(u64, buffer.attributeCount));
            if (buffer.attributeCount == 0) continue;
            for (buffer.attributes[0..buffer.attributeCount]) |attribute| if (!self.plain(attribute)) return false;
        }
        return true;
    }

    fn fragment(self: *Key, stage: wgpu.WGPUFragmentState) bool {
        if (stage.nextInChain != null) return false;
        if (!self.handle(stage.module, .shader_module)) return false;
        self.string(stage.entryPoint);
        if (!self.constants(stage.constantCount, stage.constants)) return false;
        self.number(@as(u64, stage.targetCount));
        if (stage.targetCount == 0) return true;
        for (stage.targets[0..stage.targetCount]) |target| {
            if (target.nextInChain != null) return false;
            self.number(target.format);
            self.number(target.writeMask);
            self.byte(@intFromBool(target.blend != null));
            if (target.blend != null and !self.plain(target.blend.*)) return false;
        }
        return true;
    }
};

test {
    _ = @import("pipeline_share_tests.zig");
}
