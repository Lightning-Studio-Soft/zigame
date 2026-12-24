//! **A stand-in for the web game module** (docs/WEB.md -> "The page"): a small
//! `wasm32-wasi` reactor with every export of the ABI `src/web/host.zig` answers, so the page,
//! the packaging and the gate harness can be built and checked before the engine itself runs
//! in a browser. It is never shipped.
//!
//! What it does, in the calls the real module makes:
//!
//! - `zigame_web_start` reads `/game/project.json` and lists `/game/scenes` through `std.Io`
//!   over WASI (the page's in-memory file system), counts its visits in
//!   `/saves/stub-game/visits.txt` (written atomically, so a rename reaches the page's save
//!   storage), and makes the `#zigame` canvas its surface through the WebGPU bridge;
//! - `zigame_web_frame` runs fixed 1/60 s steps for the time it is given, folds every step's
//!   input into a digest, and clears the canvas to a colour that follows the frame count (and
//!   turns blue while a key is held), so a picture proves frames ran;
//! - input (`zigame_web_key`, `_pointer`, `_gamepad`) lands on the NEXT step, as the engine's
//!   does, so scripted input changes the digest reproducibly.
//!
//! Without a GPU (Node's WASI, the page tests) it runs the same simulation and draws nothing.
const std = @import("std");
const wgpu = @import("wgpu");

/// The ABI version this stand-in speaks (`web.abi_version` in the real module).
const abi_version: u32 = 1;

/// Logs go to WASI's stderr, one line each: the page prints them to the console.
pub const std_options: std.Options = .{
    .log_level = .info,
    .logFn = stubLog,
};

fn stubLog(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    var buffer: [1024]u8 = undefined;
    const prefix = comptime "[" ++ @tagName(scope) ++ "] " ++ level.asText() ++ ": ";
    const line = std.fmt.bufPrint(&buffer, prefix ++ format ++ "\n", args) catch prefix ++ "(log line too long)\n";
    _ = std.c.write(2, line.ptr, line.len);
}

/// A panic names itself on stderr, then traps: the page shows the line and the trap.
pub const panic = std.debug.FullPanic(stubPanic);

fn stubPanic(message: []const u8, first_trace_address: ?usize) noreturn {
    _ = first_trace_address;
    const prefix = "[stub] panic: ";
    _ = std.c.write(2, prefix.ptr, prefix.len);
    _ = std.c.write(2, message.ptr, message.len);
    _ = std.c.write(2, "\n", 1);
    @trap();
}

const log = std.log.scoped(.stub);
const allocator = std.heap.c_allocator;

/// One blocking `Io` (the module has one thread), as `util/blocking_io.zig` gives the engine.
var threaded: std.Io.Threaded = blk: {
    var single: std.Io.Threaded = .init_single_threaded;
    single.allocator = std.heap.c_allocator;
    break :blk single;
};

fn io() std.Io {
    return threaded.io();
}

// ─── The key table (the page builds its `KeyboardEvent.code -> index` map from it) ─────────

const Key = struct {
    code: [:0]const u8,
    name: [:0]const u8,
};

const letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
const digits = "0123456789";

const keys: []const Key = blk: {
    var table: []const Key = &.{};
    for (letters) |letter| table = table ++ [_]Key{.{ .code = "Key" ++ [_]u8{letter}, .name = &[_:0]u8{letter} }};
    for (digits) |digit| table = table ++ [_]Key{.{ .code = "Digit" ++ [_]u8{digit}, .name = &[_:0]u8{digit} }};
    table = table ++ [_]Key{
        .{ .code = "Space", .name = "Space" },
        .{ .code = "Enter", .name = "Return" },
        .{ .code = "Escape", .name = "Escape" },
        .{ .code = "Backspace", .name = "Backspace" },
        .{ .code = "Tab", .name = "Tab" },
        .{ .code = "ArrowLeft", .name = "Left" },
        .{ .code = "ArrowRight", .name = "Right" },
        .{ .code = "ArrowUp", .name = "Up" },
        .{ .code = "ArrowDown", .name = "Down" },
        .{ .code = "ShiftLeft", .name = "Left Shift" },
        .{ .code = "ShiftRight", .name = "Right Shift" },
        .{ .code = "ControlLeft", .name = "Left Ctrl" },
        .{ .code = "AltLeft", .name = "Left Alt" },
    };
    break :blk table;
};

// ─── State ───────────────────────────────────────────────────────────────────────────────────

/// Fixed simulation step, as the engine's (1/60 s).
const step_ms: f64 = 1000.0 / 60.0;
/// Most steps one animation frame may run (a tab that slept does not replay minutes).
const max_steps_per_frame: u32 = 8;

const Input = struct {
    /// Held keys, one bit per table index.
    held: [4]u64 = @splat(0),
    pointer_x: f32 = -1,
    pointer_y: f32 = -1,
    pointer_buttons: u32 = 0,
    /// Notches the wheel turned since the last step.
    wheel: f32 = 0,
    /// Standard Gamepad button bits per pad, as reported this frame.
    pad_buttons: [4]u32 = @splat(0),
    /// Left stick x per pad (enough to prove the analogue values arrive).
    pad_left_x: [4]f32 = @splat(0),
    /// Pads reported since the last frame; one not reported is released (the ABI's rule).
    pads_reported: u32 = 0,

    fn anyKey(self: Input) bool {
        for (self.held) |word| {
            if (word != 0) return true;
        }
        return false;
    }
};

var started = false;
/// What the page reported since the last step; copied into `applied` when a step runs.
var pending: Input = .{};
/// What the last step saw.
var applied: Input = .{};
var accumulator_ms: f64 = 0;
var frame_count: u64 = 0;
var digest_value: u64 = fnv_offset;
var width: u32 = 0;
var height: u32 = 0;

const fnv_offset: u64 = 0xcbf29ce484222325;
const fnv_prime: u64 = 0x100000001b3;

fn fold(hash: u64, bytes: []const u8) u64 {
    var value = hash;
    for (bytes) |byte| {
        value ^= byte;
        value *%= fnv_prime;
    }
    return value;
}

fn foldValue(hash: u64, value: anytype) u64 {
    return fold(hash, std.mem.asBytes(&value));
}

/// One simulation step: the input reported since the last one becomes this step's.
fn step() void {
    applied = pending;
    pending.wheel = 0;
    frame_count += 1;
    var hash = foldValue(digest_value, frame_count);
    hash = foldValue(hash, applied.held);
    hash = foldValue(hash, applied.pointer_x);
    hash = foldValue(hash, applied.pointer_y);
    hash = foldValue(hash, applied.pointer_buttons);
    hash = foldValue(hash, applied.wheel);
    hash = foldValue(hash, applied.pad_buttons);
    hash = foldValue(hash, applied.pad_left_x);
    digest_value = hash;
}

// ─── Files ───────────────────────────────────────────────────────────────────────────────────

const Manifest = struct { name: []const u8 = "" };

/// What `zigame_web_start` read, for its log line.
const Opened = struct {
    manifest_bytes: usize,
    scenes: usize,
    visit: u64,
};

fn openProject(name_out: *[128]u8, name_len: *usize) !Opened {
    const cwd = std.Io.Dir.cwd();
    const manifest = try cwd.readFileAlloc(io(), "/game/project.json", allocator, .limited(1 << 20));
    defer allocator.free(manifest);
    const parsed = try std.json.parseFromSlice(Manifest, allocator, manifest, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const shown = parsed.value.name[0..@min(parsed.value.name.len, name_out.len)];
    @memcpy(name_out[0..shown.len], shown);
    name_len.* = shown.len;
    digest_value = fold(fnv_offset, manifest);

    var scenes: usize = 0;
    if (cwd.openDir(io(), "/game/scenes", .{ .iterate = true })) |opened| {
        var dir = opened;
        defer dir.close(io());
        var iterator = dir.iterate();
        while (try iterator.next(io())) |entry| {
            if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".json")) scenes += 1;
        }
    } else |_| {}

    return .{ .manifest_bytes = manifest.len, .scenes = scenes, .visit = countVisit() };
}

/// Read, bump and atomically rewrite `/saves/stub-game/visits.txt`; 0 when the page gave the
/// module no `/saves` (it still plays).
fn countVisit() u64 {
    const cwd = std.Io.Dir.cwd();
    const path = "/saves/stub-game/visits.txt";
    cwd.createDirPath(io(), "/saves/stub-game") catch |err| {
        log.warn("no save folder ({s}): visits are not counted", .{@errorName(err)});
        return 0;
    };
    var previous: u64 = 0;
    if (cwd.readFileAlloc(io(), path, allocator, .limited(64))) |bytes| {
        defer allocator.free(bytes);
        previous = std.fmt.parseInt(u64, std.mem.trim(u8, bytes, " \r\n"), 10) catch 0;
    } else |_| {}
    const visit = previous + 1;
    var text_buffer: [32]u8 = undefined;
    const count_text = std.fmt.bufPrint(&text_buffer, "{d}\n", .{visit}) catch unreachable;
    var staged = cwd.createFileAtomic(io(), path, .{ .replace = true }) catch |err| {
        log.warn("cannot write {s} ({s})", .{ path, @errorName(err) });
        return visit;
    };
    defer staged.deinit(io());
    var buffer: [64]u8 = undefined;
    var writer = staged.file.writer(io(), &buffer);
    writer.interface.writeAll(count_text) catch return visit;
    writer.flush() catch return visit;
    staged.replace(io()) catch |err| log.warn("cannot replace {s} ({s})", .{ path, @errorName(err) });
    return visit;
}

// ─── The GPU (through the WebGPU bridge; absent under Node) ──────────────────────────────────

var instance: wgpu.WGPUInstance = null;
var adapter: wgpu.WGPUAdapter = null;
var device: wgpu.WGPUDevice = null;
var queue: wgpu.WGPUQueue = null;
var surface: wgpu.WGPUSurface = null;
var surface_format: wgpu.WGPUTextureFormat = wgpu.WGPUTextureFormat_BGRA8Unorm;

fn text(comptime value: []const u8) wgpu.WGPUStringView {
    return .{ .data = value.ptr, .length = value.len };
}

/// Instance, adapter, device, queue and the canvas surface, synchronously (the page acquired
/// the adapter and device before the module started). False without a GPU.
fn initGpu() bool {
    instance = wgpu.wgpuCreateInstance(&wgpu.WGPUInstanceDescriptor{}) orelse return false;
    _ = wgpu.wgpuInstanceRequestAdapter(instance, &wgpu.WGPURequestAdapterOptions{ .powerPreference = wgpu.WGPUPowerPreference_HighPerformance }, .{
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn answer(status: wgpu.WGPURequestAdapterStatus, received: wgpu.WGPUAdapter, _: wgpu.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                if (status == wgpu.WGPURequestAdapterStatus_Success) adapter = received;
            }
        }.answer,
    });
    if (adapter == null) return false;
    _ = wgpu.wgpuAdapterRequestDevice(adapter, &wgpu.WGPUDeviceDescriptor{ .label = text("zigame stub") }, .{
        .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
        .callback = &struct {
            fn answer(status: wgpu.WGPURequestDeviceStatus, received: wgpu.WGPUDevice, _: wgpu.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
                if (status == wgpu.WGPURequestDeviceStatus_Success) device = received;
            }
        }.answer,
    });
    if (device == null) return false;
    queue = wgpu.wgpuDeviceGetQueue(device) orelse return false;
    var selector = wgpu.WGPUEmscriptenSurfaceSourceCanvasHTMLSelector{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_EmscriptenSurfaceSourceCanvasHTMLSelector },
        .selector = text("#zigame"),
    };
    surface = wgpu.wgpuInstanceCreateSurface(instance, &wgpu.WGPUSurfaceDescriptor{ .nextInChain = @ptrCast(&selector), .label = text("canvas") }) orelse return false;
    var capabilities: wgpu.WGPUSurfaceCapabilities = .{};
    if (wgpu.wgpuSurfaceGetCapabilities(surface, adapter, &capabilities) != wgpu.WGPUStatus_Success) return false;
    if (capabilities.formatCount > 0) surface_format = capabilities.formats[0];
    wgpu.wgpuSurfaceCapabilitiesFreeMembers(capabilities);
    configure();
    return true;
}

fn configure() void {
    if (surface == null or width == 0 or height == 0) return;
    wgpu.wgpuSurfaceConfigure(surface, &wgpu.WGPUSurfaceConfiguration{
        .device = device,
        .format = surface_format,
        .usage = wgpu.WGPUTextureUsage_RenderAttachment,
        .width = width,
        .height = height,
        .alphaMode = wgpu.WGPUCompositeAlphaMode_Auto,
        .presentMode = wgpu.WGPUPresentMode_Fifo,
    });
}

/// The colour of frame `frame`: a slow cycle through warm and cool greys, blue while a key is
/// held. Never black, never white — the harness reads "not blank" from it.
fn colour(frame: u64, key_held: bool) wgpu.WGPUColor {
    const phase: f64 = @as(f64, @floatFromInt(frame % 240)) / 240.0 * std.math.tau;
    if (key_held) return .{ .r = 0.1, .g = 0.2, .b = 0.9, .a = 1 };
    return .{
        .r = 0.5 + 0.3 * @sin(phase),
        .g = 0.45 + 0.3 * @sin(phase + 2.1),
        .b = 0.4 + 0.2 * @sin(phase + 4.2),
        .a = 1,
    };
}

fn draw() void {
    if (surface == null) return;
    var surface_texture: wgpu.WGPUSurfaceTexture = .{};
    wgpu.wgpuSurfaceGetCurrentTexture(surface, &surface_texture);
    if (surface_texture.status != wgpu.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal and
        surface_texture.status != wgpu.WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal) return;
    const view = wgpu.wgpuTextureCreateView(surface_texture.texture, null);
    defer wgpu.wgpuTextureViewRelease(view);
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device, &wgpu.WGPUCommandEncoderDescriptor{ .label = text("stub frame") });
    const attachment = wgpu.WGPURenderPassColorAttachment{
        .view = view,
        .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
        .loadOp = wgpu.WGPULoadOp_Clear,
        .storeOp = wgpu.WGPUStoreOp_Store,
        .clearValue = colour(frame_count, applied.anyKey()),
    };
    const pass = wgpu.wgpuCommandEncoderBeginRenderPass(encoder, &wgpu.WGPURenderPassDescriptor{
        .label = text("stub clear"),
        .colorAttachmentCount = 1,
        .colorAttachments = &attachment,
    });
    wgpu.wgpuRenderPassEncoderEnd(pass);
    wgpu.wgpuRenderPassEncoderRelease(pass);
    const commands = wgpu.wgpuCommandEncoderFinish(encoder, &wgpu.WGPUCommandBufferDescriptor{ .label = text("stub commands") });
    wgpu.wgpuQueueSubmit(queue, 1, &commands);
    wgpu.wgpuCommandBufferRelease(commands);
    wgpu.wgpuCommandEncoderRelease(encoder);
    _ = wgpu.wgpuSurfacePresent(surface);
}

// ─── The ABI (docs/WEB.md -> "The ABI") ──────────────────────────────────────────────────────

export fn zigame_web_version() u32 {
    return abi_version;
}

/// 0 on success; -1 no `/game/project.json` (or not JSON); -4 already started.
export fn zigame_web_start(start_width: u32, start_height: u32) i32 {
    if (started) return -4;
    width = start_width;
    height = start_height;
    var name_buffer: [128]u8 = undefined;
    var name_len: usize = 0;
    const opened = openProject(&name_buffer, &name_len) catch |err| {
        log.err("no game at /game ({s})", .{@errorName(err)});
        return -1;
    };
    const gpu = initGpu();
    log.info("stub playing \"{s}\": project.json {d} bytes, {d} scene file(s), visit {d}, {s}", .{
        name_buffer[0..name_len],
        opened.manifest_bytes,
        opened.scenes,
        opened.visit,
        if (gpu) "drawing into #zigame" else "no GPU (headless)",
    });
    started = true;
    return 0;
}

/// Steps run for `dt_ms` of real time (0 is normal), -1 before a start.
export fn zigame_web_frame(dt_ms: f64) i32 {
    if (!started) return -1;
    for (&pending.pad_buttons, &pending.pad_left_x, 0..) |*buttons, *left_x, pad| {
        if (pending.pads_reported & (@as(u32, 1) << @intCast(pad)) != 0) continue;
        buttons.* = 0;
        left_x.* = 0;
    }
    pending.pads_reported = 0;
    if (std.math.isFinite(dt_ms) and dt_ms > 0) accumulator_ms += dt_ms;
    var steps: u32 = 0;
    while (accumulator_ms >= step_ms and steps < max_steps_per_frame) : (steps += 1) {
        accumulator_ms -= step_ms;
        step();
    }
    if (steps == max_steps_per_frame) accumulator_ms = 0;
    draw();
    return @intCast(steps);
}

export fn zigame_web_key(code: u32, down: u32) void {
    if (code >= keys.len) return;
    const word = code / 64;
    const bit = @as(u64, 1) << @intCast(code % 64);
    if (down != 0) pending.held[word] |= bit else pending.held[word] &= ~bit;
}

/// Nothing here says what a key is called.
export fn zigame_web_key_print(_: u32, _: u32) void {}
export fn zigame_web_gamepad_about(_: u32, _: u32, _: u32) void {}
export fn zigame_web_rumble(_: u32) ?*const [5]f32 {
    return null;
}

export fn zigame_web_spoken() ?[*]const u8 {
    return null;
}

export fn zigame_web_spoken_len() u32 {
    return 0;
}

export fn zigame_web_key_count() u32 {
    return @intCast(keys.len);
}

export fn zigame_web_key_code(index: u32) ?[*:0]const u8 {
    if (index >= keys.len) return null;
    return keys[index].code.ptr;
}

export fn zigame_web_key_name(index: u32) ?[*:0]const u8 {
    if (index >= keys.len) return null;
    return keys[index].name.ptr;
}

export fn zigame_web_pointer(x: f32, y: f32, buttons: u32) void {
    pending.pointer_x = x;
    pending.pointer_y = y;
    pending.pointer_buttons = buttons;
}

export fn zigame_web_wheel(notches: f32) void {
    pending.wheel += notches;
}

export fn zigame_web_gamepad(
    pad: u32,
    buttons: u32,
    left_x: f32,
    left_y: f32,
    right_x: f32,
    right_y: f32,
    left_trigger: f32,
    right_trigger: f32,
) void {
    _ = .{ left_y, right_x, right_y, left_trigger, right_trigger };
    if (pad >= pending.pad_buttons.len) return;
    pending.pad_buttons[pad] = buttons;
    pending.pad_left_x[pad] = left_x;
    pending.pads_reported |= @as(u32, 1) << @intCast(pad);
}

export fn zigame_web_resize(new_width: u32, new_height: u32) void {
    width = new_width;
    height = new_height;
    configure();
}

export fn zigame_web_edges(left: f32, top: f32, right: f32, bottom: f32) void {
    _ = .{ left, top, right, bottom };
}

export fn zigame_web_languages(len: u32) void {
    _ = len;
}

export fn zigame_web_less_motion(is_less: u32) void {
    _ = is_less;
}

export fn zigame_web_digest() u64 {
    return if (started) digest_value else 0;
}

export fn zigame_web_frame_count() u64 {
    return frame_count;
}
