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
//! an error, and the caller's scope or the device's handler hears of one each time.
//!
//! **A pipeline is compiled outside the lock**: that takes seconds where the
//! driver is slow (`lit_ahead.zig`), and only who asks for that same one waits
//! for it. **A shader's text is parsed in the lock**, a hundredth of a second for a lit one,
//! on a worker too: so a frame that makes nothing must not come near the lock (`locks`).
//!
//! **What reads the light that bounces has a twin that doesn't** (`Twin`): the
//! share knows the one from the other, and has it made before a frame asks for it.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const gpu_errors = @import("gpu_errors.zig");
const meanwhile = @import("meanwhile.zig");
const blocking_io = @import("../util/blocking_io.zig");
const whole_file = @import("../util/whole_file.zig");
const shader_files = @import("shader_files.zig");
const software_surface = @import("software_surface.zig");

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

/// **The other form of a pipeline that was asked for without the light probes**
/// (`forward_pipeline.probeConstants`): the same in all else, whatever draws with
/// it. A window that is to show light that bounces has them made beside its frames
/// (`light_behind.zig`), and finds each here when it asks for it.
pub const Twin = struct {
    room: std.heap.ArenaAllocator,
    description: union(enum) { render: wgpu.WGPURenderPipelineDescriptor, compute: wgpu.WGPUComputePipelineDescriptor },
    /// When the one without was last asked for (`now`).
    asked: u64,
    state: enum { missing, making, there } = .missing,

    /// The switch, as every shader that has one calls it.
    pub const name = "PROBE_LIT";

    fn of(kind: Kind, descriptor: *const anyopaque) error{OutOfMemory}!*Twin {
        const self = try allocator.create(Twin);
        errdefer allocator.destroy(self);
        self.* = .{ .room = .init(allocator), .description = undefined, .asked = 0 };
        errdefer self.room.deinit();
        const arena = self.room.allocator();
        switch (kind) {
            .render_pipeline => {
                var copy = @as(*const wgpu.WGPURenderPipelineDescriptor, @ptrCast(@alignCast(descriptor))).*;
                copy.label = try text(arena, copy.label);
                copy.vertex.entryPoint = try text(arena, copy.vertex.entryPoint);
                copy.vertex.constants = try switched(arena, copy.vertex.constantCount, copy.vertex.constants);
                const buffers = try arena.dupe(wgpu.WGPUVertexBufferLayout, slice(wgpu.WGPUVertexBufferLayout, copy.vertex.bufferCount, copy.vertex.buffers));
                for (buffers) |*buffer| buffer.attributes = (try arena.dupe(wgpu.WGPUVertexAttribute, slice(wgpu.WGPUVertexAttribute, buffer.attributeCount, buffer.attributes))).ptr;
                copy.vertex.buffers = buffers.ptr;
                if (copy.depthStencil != null) copy.depthStencil = &(try arena.dupe(wgpu.WGPUDepthStencilState, copy.depthStencil[0..1]))[0];
                if (copy.fragment != null) {
                    const fragment = &(try arena.dupe(wgpu.WGPUFragmentState, copy.fragment[0..1]))[0];
                    fragment.entryPoint = try text(arena, fragment.entryPoint);
                    fragment.constants = try switched(arena, fragment.constantCount, fragment.constants);
                    const targets = try arena.dupe(wgpu.WGPUColorTargetState, slice(wgpu.WGPUColorTargetState, fragment.targetCount, fragment.targets));
                    for (targets) |*target| if (target.blend != null) {
                        target.blend = &(try arena.dupe(wgpu.WGPUBlendState, target.blend[0..1]))[0];
                    };
                    fragment.targets = targets.ptr;
                    copy.fragment = fragment;
                }
                self.description = .{ .render = copy };
            },
            .compute_pipeline => {
                var copy = @as(*const wgpu.WGPUComputePipelineDescriptor, @ptrCast(@alignCast(descriptor))).*;
                copy.label = try text(arena, copy.label);
                copy.compute.entryPoint = try text(arena, copy.compute.entryPoint);
                copy.compute.constants = try switched(arena, copy.compute.constantCount, copy.compute.constants);
                self.description = .{ .compute = copy };
            },
            else => unreachable,
        }
        return self;
    }

    fn destroy(self: *Twin) void {
        self.room.deinit();
        allocator.destroy(self);
    }

    fn text(arena: std.mem.Allocator, view: wgpu.WGPUStringView) error{OutOfMemory}!wgpu.WGPUStringView {
        const kept_text = try arena.dupe(u8, textOf(view));
        return .{ .data = if (view.data == null) null else kept_text.ptr, .length = kept_text.len };
    }

    fn slice(comptime T: type, count: usize, items: [*c]const T) []const T {
        return if (count == 0) &.{} else items[0..count];
    }

    fn switched(arena: std.mem.Allocator, count: usize, entries: [*c]const wgpu.WGPUConstantEntry) error{OutOfMemory}![*c]const wgpu.WGPUConstantEntry {
        const own = try arena.dupe(wgpu.WGPUConstantEntry, slice(wgpu.WGPUConstantEntry, count, entries));
        for (own) |*entry| {
            entry.key = try text(arena, entry.key);
            if (std.mem.eql(u8, textOf(entry.key), name)) entry.value = 1;
        }
        return own.ptr;
    }

    /// Whether what `descriptor` says could read the light and doesn't.
    fn isWithout(descriptor: anytype) bool {
        return switch (@typeInfo(@TypeOf(descriptor)).pointer.child) {
            wgpu.WGPURenderPipelineDescriptor => isOff(descriptor.vertex.constantCount, descriptor.vertex.constants) or
                (descriptor.fragment != null and isOff(descriptor.fragment.*.constantCount, descriptor.fragment.*.constants)),
            wgpu.WGPUComputePipelineDescriptor => isOff(descriptor.compute.constantCount, descriptor.compute.constants),
            else => false,
        };
    }

    fn isOff(count: usize, entries: [*c]const wgpu.WGPUConstantEntry) bool {
        for (slice(wgpu.WGPUConstantEntry, count, entries)) |entry| if (entry.value == 0 and std.mem.eql(u8, textOf(entry.key), name)) return true;
        return false;
    }
};

const Object = struct {
    kind: Kind,
    handle: *anyopaque,
    /// Of a pipeline without the light probes: the one with them.
    twin: ?*Twin = null,
    /// References callers have been given and not released.
    refs: usize = 0,
    /// Of a pipeline: the modules it is made from.
    modules: [2]?*anyopaque = @splat(null),
    /// Of a pipeline layout: how many bind group layouts it names.
    groups: usize = 0,

    /// Not kept any longer: `key` is what it was kept by.
    fn drop(self: *Object, key: []const u8) void {
        _ = kept.remove(@intFromPtr(self.handle));
        releaseRaw(self.kind, self.handle);
        allocator.free(key);
        allocator.destroy(self);
    }
};

/// A pipeline that a thread compiles just now.
const Making = struct {
    done: std.Io.Event = .unset,
    /// The thread that compiles it, and all that wait for it: the last one to
    /// let go of this frees it.
    readers: usize = 1,

    /// In the lock.
    fn letGo(self: *Making) void {
        self.readers -= 1;
        if (self.readers == 0) allocator.destroy(self);
    }
};

const Device = struct {
    device: *anyopaque,
    instance: wgpu.WGPUInstance,
    objects: std.StringHashMapUnmanaged(*Object) = .empty,
    /// By the description, which is its maker's until it is made.
    making: std.StringHashMapUnmanaged(*Making) = .empty,
    asked: PerKind = .initFill(0),
    made: PerKind = .initFill(0),
    /// Every `Object.twin`, and how often one of those without was asked for.
    twins: std.ArrayList(*Twin) = .empty,
    without: u64 = 0,

    fn counts(self: *const Device) Counts {
        var result: Counts = .{ .asked = self.asked, .made = self.made };
        var objects = self.objects.valueIterator();
        while (objects.next()) |object| {
            result.held.getPtr(object.*.kind).* += 1;
            if (object.*.refs == 0) result.idle.getPtr(object.*.kind).* += 1;
        }
        return result;
    }

    fn noteAsked(self: *Device, object: *const Object) void {
        const twin = object.twin orelse return;
        self.without += 1;
        twin.asked = self.without;
    }

    /// Drop `module` and all that is made from it.
    fn forget(self: *Device, module: *anyopaque) void {
        // What is compiled now may be made from it, and is kept by its address.
        if (self.making.count() > 0) return;
        for (self.twins.items) |twin| if (twin.state == .making) return;
        while (self.madeFrom(module)) |key| {
            const object = self.objects.fetchRemove(key).?.value;
            if (object.twin) |twin| {
                _ = self.twins.swapRemove(std.mem.indexOfScalar(*Twin, self.twins.items, twin).?);
                twin.destroy();
            }
            object.drop(key);
        }
    }

    /// What something that is `module`, or made from it, is kept by.
    fn madeFrom(self: *const Device, module: *anyopaque) ?[]const u8 {
        var objects = self.objects.iterator();
        while (objects.next()) |pair| {
            const object = pair.value_ptr.*;
            if (object.handle == module or std.mem.indexOfScalar(?*anyopaque, &object.modules, module) != null) return pair.key_ptr.*;
        }
        return null;
    }
};

/// For what the pipelines' threads hold a moment too.
pub const allocator = if (builtin.cpu.arch.isWasm()) std.heap.wasm_allocator else std.heap.smp_allocator;
var devices: std.ArrayList(*Device) = .empty;
/// Every kept object by its handle, for a key's handles and for `release*`.
var kept: std.AutoHashMapUnmanaged(usize, *Object) = .empty;
var locked: std.atomic.Value(bool) = .init(false);

/// How often this thread has taken the lock, in a test.
pub threadlocal var locks: u64 = 0;

fn lock() void {
    if (builtin.is_test) locks += 1;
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
    while (entry.making.count() > 0) {
        unlock();
        std.Thread.yield() catch {};
        lock();
    }
    entry.making.deinit(allocator);
    for (entry.twins.items) |twin| twin.destroy();
    entry.twins.deinit(allocator);
    var objects = entry.objects.iterator();
    while (objects.next()) |pair| pair.value_ptr.*.drop(pair.key_ptr.*);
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

/// How many threads wait for a pipeline that another one compiles for `device`,
/// for the tests.
pub fn waiting(device: wgpu.WGPUDevice) usize {
    const handle = device orelse return 0;
    lock();
    defer unlock();
    const entry = find(handle) orelse return 0;
    var total: usize = 0;
    var making = entry.making.valueIterator();
    while (making.next()) |one| total += one.*.readers - 1;
    return total;
}

fn find(device: *anyopaque) ?*Device {
    for (devices.items) |entry| if (entry.device == device) return entry;
    return null;
}

/// **A test writes each shader's text into the folder `ZIGAME_SHADER_TEXTS` names**, for a browser to
/// read (docs/WEB.md → "Shaders"): one file for each text, named after what it holds. One that wgpu
/// refuses is left out, as a test broke it on purpose, and one that says `not for a browser` itself.
fn writeText(device: wgpu.WGPUDevice, descriptor: *const wgpu.WGPUShaderModuleDescriptor) !void {
    const folder = std.c.getenv("ZIGAME_SHADER_TEXTS") orelse return;
    const wgsl: *const wgpu.WGPUShaderSourceWGSL = @ptrCast(@alignCast(descriptor.nextInChain orelse return));
    if (wgsl.chain.sType != wgpu.WGPUSType_ShaderSourceWGSL) return;
    const text = wgsl.code.data[0..wgsl.code.length];
    if (std.mem.indexOf(u8, text, "not for a browser") != null) return;
    var name: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&name, "{s}/{x:0>16}.wgsl", .{ folder, std.hash.Wyhash.hash(0, text) });
    const io = blocking_io.io();
    if (std.Io.Dir.cwd().access(io, path, .{})) return else |_| {}
    {
        lock();
        defer unlock();
        wgpu.wgpuDevicePushErrorScope(device, wgpu.WGPUErrorFilter_Validation);
        const module = wgpu.wgpuDeviceCreateShaderModule(device, descriptor);
        // wgpu-native answers at once, so nobody has to ask the instance.
        const taken = popClean(device, null);
        if (module != null) wgpu.wgpuShaderModuleRelease(module);
        if (!taken) return;
    }
    try whole_file.replace(io, path, text, .{});
}

/// `wgpuDeviceCreateShaderModule`, kept per device by its source. Windows' software driver has a surface shader of its own
/// (`software_surface.zig`).
pub fn shaderModule(device: wgpu.WGPUDevice, descriptor: *const wgpu.WGPUShaderModuleDescriptor) wgpu.WGPUShaderModule {
    const chain = descriptor.nextInChain;
    if (chain == null or chain.*.sType != wgpu.WGPUSType_ShaderSourceWGSL) return obtain(.shader_module, device, descriptor);
    var wgsl = @as(*const wgpu.WGPUShaderSourceWGSL, @ptrCast(@alignCast(chain))).*;
    var given = descriptor.*;
    given.nextInChain = @ptrCast(&wgsl);
    const edited = shader_files.current(wgsl.code.data[0..wgsl.code.length]);
    defer if (edited) |text| shader_files.free(text);
    if (edited) |text| wgsl.code = .{ .data = text.ptr, .length = text.len };
    const own = software_surface.ofDriver(allocator, wgsl.code.data[0..wgsl.code.length]);
    defer if (own) |text| allocator.free(text);
    if (own) |text| wgsl.code = .{ .data = text.ptr, .length = text.len };
    if (builtin.is_test) writeText(device, &given) catch |err| std.debug.panic("ZIGAME_SHADER_TEXTS: {t}", .{err});
    return obtain(.shader_module, device, &given);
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

/// Whether what `device` is asked for is kept.
pub fn isKept(device: wgpu.WGPUDevice) bool {
    lock();
    defer unlock();
    return find(device orelse return false) != null;
}

/// A moment for `nextTwin`: what is asked for from here on is asked later.
pub fn now(device: wgpu.WGPUDevice) u64 {
    lock();
    defer unlock();
    const entry = find(device orelse return 0) orelse return 0;
    return entry.without;
}

/// How many twins of what was asked for after `since` are not there.
pub fn twinsLeft(device: wgpu.WGPUDevice, since: u64) usize {
    lock();
    defer unlock();
    const entry = find(device orelse return 0) orelse return 0;
    var left: usize = 0;
    for (entry.twins.items) |twin| left += @intFromBool(twin.asked > since and twin.state != .there);
    return left;
}

/// One of them that nobody makes yet, for `makeTwin`.
pub fn nextTwin(device: wgpu.WGPUDevice, since: u64) ?*Twin {
    lock();
    defer unlock();
    const entry = find(device orelse return null) orelse return null;
    for (entry.twins.items) |twin| if (twin.asked > since and twin.state == .missing) {
        twin.state = .making;
        return twin;
    };
    return null;
}

/// Have `twin` there, on whatever thread. One that wgpu refuses is told of when a frame asks.
pub fn makeTwin(device: wgpu.WGPUDevice, twin: *Twin) void {
    switch (twin.description) {
        .render => |*description| if (renderPipeline(device, description)) |made| releaseRenderPipeline(made),
        .compute => |*description| if (computePipeline(device, description)) |made| releaseComputePipeline(made),
    }
    lock();
    defer unlock();
    twin.state = .there;
}

/// A twin that was to be made will not be.
pub fn dropTwin(twin: *Twin) void {
    lock();
    defer unlock();
    twin.state = .missing;
}

/// Let go of the shader that `pipeline` is made from, and of all that is made
/// from it: a game's own, whose file changed. Nobody asks for these again, and
/// who edits a shader all day would fill the memory with them. What callers
/// hold stays theirs. While a pipeline is compiled all of it stays.
pub fn forgetShaderOf(pipeline: wgpu.WGPURenderPipeline) void {
    lock();
    defer unlock();
    const object = kept.get(@intFromPtr(pipeline orelse return)) orelse return;
    const module = object.modules[0] orelse return;
    for (devices.items) |entry| entry.forget(module);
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

/// What this thread makes just now is its caller's alone: `disable` doesn't wait for it, and no other thread. For a
/// file that may hold a compiler for ever (`screen_shader.zig`).
pub threadlocal var alone = false;

pub fn pipelinesMade() usize {
    return pipelines_made.load(.monotonic);
}

/// A frame waits for `count` pipelines that threads make for it (`together.zig`).
pub fn countMade(count: usize) void {
    _ = pipelines_made.fetchAdd(count, .monotonic);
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

fn isPipeline(kind: Kind) bool {
    return kind == .render_pipeline or kind == .compute_pipeline;
}

/// Runs before a pipeline is compiled, on the thread that will: how a test has
/// one that takes long.
pub var before_compile: ?*const fn (label: []const u8) void = null;
/// The same before a shader's text is parsed, in the lock: it must ask nothing of the share.
pub var before_parse: ?*const fn (label: []const u8) void = null;
/// The same while a new pipeline is asked whether wgpu made it, in the lock (`isSound`).
pub var in_question: ?*const fn () void = null;

fn createRaw(comptime kind: Kind, device: wgpu.WGPUDevice, descriptor: anytype) Handle(kind) {
    const Work = struct {
        device: wgpu.WGPUDevice,
        descriptor: @TypeOf(descriptor),
        made: Handle(kind) = null,
        /// Who hears what goes wrong, though a helper may make it (`meanwhile.apart`).
        listener: ?*gpu_errors.Aside,

        pub fn run(self: *@This()) void {
            const own = gpu_errors.Aside.lend(self.listener);
            defer _ = gpu_errors.Aside.lend(own);
            if (builtin.is_test and isPipeline(kind)) if (before_compile) |hold| if (self.descriptor.label.data) |name| hold(name[0..self.descriptor.label.length]);
            if (builtin.is_test and kind == .shader_module) if (before_parse) |hold| if (self.descriptor.label.data) |name| hold(name[0..self.descriptor.label.length]);
            self.made = switch (kind) {
                .shader_module => wgpu.wgpuDeviceCreateShaderModule(self.device, self.descriptor),
                .bind_group_layout => wgpu.wgpuDeviceCreateBindGroupLayout(self.device, self.descriptor),
                .pipeline_layout => wgpu.wgpuDeviceCreatePipelineLayout(self.device, self.descriptor),
                .render_pipeline => wgpu.wgpuDeviceCreateRenderPipeline(self.device, self.descriptor),
                .compute_pipeline => wgpu.wgpuDeviceCreateComputePipeline(self.device, self.descriptor),
            };
        }
    };
    var work: Work = .{ .device = device, .descriptor = descriptor, .listener = gpu_errors.Aside.listening() };
    if (!isPipeline(kind) or ordered or alone) {
        work.run();
        return work.made;
    }
    // A thread that draws makes it.
    _ = pipelines_made.fetchAdd(1, .monotonic);
    const waited: Wait = .begin();
    defer waited.end();
    meanwhile.apart(&work);
    return work.made;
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

/// **The scopes that catch a device's errors are one pile for all its threads**
/// (wgpu-native 29): an error goes to the one on top, whoever laid it there.
/// So none may lie there while another thread works: a project's shader that is
/// refused on a thread of its own was then told of one that is right. Natively each
/// thread hears its own errors instead (`gpu_errors.Aside`). This is for a browser,
/// which has one thread, and for a test or a tool with a device to itself. The share
/// lays its own in the lock, and asks again when what it hears is another's.
pub fn pushScope(device: wgpu.WGPUDevice, filter: wgpu.WGPUErrorFilter) void {
    lock();
    defer unlock();
    wgpu.wgpuDevicePushErrorScope(device, filter);
}

/// `pushScope`. The callback asks nothing of the share: it may run in here.
pub fn popScope(device: wgpu.WGPUDevice, callback: wgpu.WGPUPopErrorScopeCallbackInfo) void {
    lock();
    defer unlock();
    _ = wgpu.wgpuDevicePopErrorScope(device, callback);
}

fn obtain(comptime kind: Kind, device: wgpu.WGPUDevice, descriptor: anytype) Handle(kind) {
    const device_handle = device orelse return createRaw(kind, device, descriptor);
    if (isPipeline(kind) and alone) return createRaw(kind, device, descriptor);
    lock();
    var entry = find(device_handle) orelse {
        // Nothing is kept for it, so its threads need not wait for each other.
        unlock();
        return createRaw(kind, device, descriptor);
    };
    entry.asked.getPtr(kind).* += 1;

    var key: Key = .{};
    defer key.bytes.deinit(allocator);
    key.byte(@backingInt(kind));
    if (!key.describe(descriptor) or key.failed) {
        entry.made.getPtr(kind).* += 1;
        unlock();
        return createRaw(kind, device, descriptor);
    }
    // One that was refused is made once more, by who waited: it is that
    // thread's scope that has to hear of it.
    while (true) {
        if (entry.objects.get(key.bytes.items)) |object| {
            defer unlock();
            entry.noteAsked(object);
            addRef(kind, object.handle);
            object.refs += 1;
            return @ptrCast(object.handle);
        }
        const making = entry.making.get(key.bytes.items) orelse break;
        making.readers += 1;
        unlock();
        const wait: ?Wait = if (isPipeline(kind) and !ordered) .begin() else null;
        meanwhile.waitFor(&making.done);
        if (wait) |waited| waited.end();
        lock();
        making.letGo();
        entry = find(device_handle) orelse {
            unlock();
            return createRaw(kind, device, descriptor);
        };
    }

    entry.made.getPtr(kind).* += 1;
    if (comptime isPipeline(kind) and !builtin.single_threaded) {
        const layout = kept.get(@intFromPtr(descriptor.layout));
        if (layout != null and layout.?.groups > 0) return compile(kind, entry, device, descriptor, key.bytes.items);
    }
    defer unlock();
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
    object.modules = modulesOf(kind, descriptor);
    if (kind == .pipeline_layout) object.groups = descriptor.bindGroupLayoutCount;
    addRef(kind, handle);
    object.refs += 1;
    return made;
}

/// Make a pipeline outside the lock, which the caller has and is without after.
fn compile(comptime kind: Kind, entry: *Device, device: wgpu.WGPUDevice, descriptor: anytype, key: []const u8) Handle(kind) {
    const making = noted: {
        const making = allocator.create(Making) catch break :noted null;
        making.* = .{};
        entry.making.put(allocator, key, making) catch {
            allocator.destroy(making);
            break :noted null;
        };
        break :noted making;
    } orelse {
        unlock();
        return createRaw(kind, device, descriptor);
    };
    unlock();
    const made = createRaw(kind, device, descriptor);
    lock();
    defer unlock();
    // `disable` waits for this, so `entry` is still there.
    _ = entry.making.remove(key);
    defer {
        making.done.set(blocking_io.io());
        making.letGo();
    }
    const handle: *anyopaque = made orelse return made;
    if (!isSound(kind, device, entry.instance, made)) {
        // Another thread's scope may have lain on the pile when wgpu refused it.
        // None of the share's does in the lock, so it is refused once more for
        // whoever asked to hear.
        releaseRaw(kind, handle);
        return createRaw(kind, device, descriptor);
    }
    const object = keep(kind, entry, key, handle) catch return made;
    object.modules = modulesOf(kind, descriptor);
    if (Twin.isWithout(descriptor)) if (Twin.of(kind, descriptor)) |twin| {
        if (entry.twins.append(allocator, twin)) object.twin = twin else |_| twin.destroy();
    } else |_| {};
    entry.noteAsked(object);
    addRef(kind, handle);
    object.refs += 1;
    return made;
}

/// Whether wgpu refused `pipeline`, for whoever made it out of a frame's way and has no
/// error scope to hear it. Never on a device that shares nothing.
pub fn isRefused(device: wgpu.WGPUDevice, pipeline: wgpu.WGPURenderPipeline) bool {
    if (pipeline == null) return true;
    lock();
    defer unlock();
    const entry = find(device orelse return false) orelse return false;
    return !isSound(.render_pipeline, device, entry.instance, pipeline);
}

/// Whether wgpu made `pipeline`: one that it refused is a handle all the same,
/// and has no layout to give. For one with bind groups, in the lock. Pipelines are
/// compiled outside of it, so the scope here may hear of another thread's: wgpu's
/// words name the call that was wrong, and only this one's own are an answer.
fn isSound(comptime kind: Kind, device: wgpu.WGPUDevice, instance: wgpu.WGPUInstance, pipeline: Handle(kind)) bool {
    for (0..1000) |_| {
        wgpu.wgpuDevicePushErrorScope(device, wgpu.WGPUErrorFilter_Validation);
        if (builtin.is_test) if (in_question) |hold| hold();
        const layout = switch (kind) {
            .render_pipeline => wgpu.wgpuRenderPipelineGetBindGroupLayout(pipeline, 0),
            .compute_pipeline => wgpu.wgpuComputePipelineGetBindGroupLayout(pipeline, 0),
            else => comptime unreachable,
        };
        const heard = popHeard(device, instance);
        if (layout != null) wgpu.wgpuBindGroupLayoutRelease(layout);
        switch (heard) {
            .nothing => return true,
            .refusal => return false,
            .other => {},
        }
    }
    return false;
}

/// Whether wgpu made the pipeline of a thread that is `alone`.
pub fn isWhole(device: wgpu.WGPUDevice, instance: wgpu.WGPUInstance, pipeline: wgpu.WGPURenderPipeline) bool {
    if (pipeline == null) return false;
    lock();
    defer unlock();
    return isSound(.render_pipeline, device, instance, pipeline);
}

fn modulesOf(comptime kind: Kind, descriptor: anytype) [2]?*anyopaque {
    return switch (kind) {
        .render_pipeline => .{ descriptor.vertex.module, if (descriptor.fragment != null) descriptor.fragment.*.module else null },
        .compute_pipeline => .{ descriptor.compute.module, null },
        else => @splat(null),
    };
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

/// Pop one error scope; true when it caught nothing.
fn popClean(device: wgpu.WGPUDevice, instance: wgpu.WGPUInstance) bool {
    return popHeard(device, instance) == .nothing;
}

/// What a scope around `isSound`'s question caught: that the pipeline was refused, or what
/// another thread did wrong meanwhile.
const Heard = enum { nothing, refusal, other };

/// Pop one error scope. One that does not settle counts as a refusal, so nothing unsure is kept.
fn popHeard(device: wgpu.WGPUDevice, instance: wgpu.WGPUInstance) Heard {
    const Reply = struct { settled: bool = false, heard: Heard = .refusal };
    var reply: Reply = .{};
    _ = wgpu.wgpuDevicePopErrorScope(device, .{
        .nextInChain = null,
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn popped(status: wgpu.WGPUPopErrorScopeStatus, kind: wgpu.WGPUErrorType, words: wgpu.WGPUStringView, userdata1: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                const out: *Reply = @ptrCast(@alignCast(userdata1));
                out.settled = true;
                if (status != wgpu.WGPUPopErrorScopeStatus_Success) return;
                if (kind == wgpu.WGPUErrorType_NoError) out.heard = .nothing else if (std.mem.indexOf(u8, textOf(words), "GetBindGroupLayout") == null) out.heard = .other;
            }
        }.popped,
        .userdata1 = @ptrCast(&reply),
        .userdata2 = null,
    });
    var polls: u32 = 0;
    while (!reply.settled and polls < 4096) : (polls += 1) wgpu.wgpuInstanceProcessEvents(instance);
    return reply.heard;
}

fn textOf(view: wgpu.WGPUStringView) []const u8 {
    if (view.data == null) return "";
    if (view.length == std.math.maxInt(usize)) return std.mem.span(@as([*:0]const u8, @ptrCast(view.data)));
    return view.data[0..view.length];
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
        const text = textOf(view);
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
