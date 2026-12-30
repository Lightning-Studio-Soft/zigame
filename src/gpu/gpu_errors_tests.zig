//! A GPU error that no scope catches is logged, counted and survived
//! (`gpu_errors.zig`), and it leaves a note where a person finds it when
//! crash reports are on (docs/PRIVACY.md → "Crash reports").
const std = @import("std");
const wgpu = @import("wgpu");
const forward = @import("forward_pipeline.zig");
const gpu_errors = @import("gpu_errors.zig");
const submit = @import("submit.zig");
const headless = @import("headless.zig");
const support = @import("trace_test_support.zig");
const crash_report = @import("../util/crash_report.zig");

const allocator = std.testing.allocator;

fn buffer(device: wgpu.WGPUDevice, label: []const u8, usage: wgpu.WGPUBufferUsage) wgpu.WGPUBuffer {
    return wgpu.wgpuDeviceCreateBuffer(device, &wgpu.WGPUBufferDescriptor{
        .nextInChain = null,
        .label = .{ .data = label.ptr, .length = label.len },
        .usage = usage,
        .size = 16,
        .mappedAtCreation = 0,
    });
}

test "a GPU validation error no scope catches is counted and its work dropped, and the device keeps drawing" {
    const device = try headless.sharedDevice();
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;

    // Map-read and storage together is invalid: the buffer is an error, and
    // so is every command that names it. Before the callback, wgpu-native's
    // default handler panicked right here and took the process with it.
    const bad = buffer(device.device, "map_read_storage", wgpu.WGPUBufferUsage_MapRead | wgpu.WGPUBufferUsage_Storage);
    defer wgpu.wgpuBufferRelease(bad);
    const source = buffer(device.device, "source", wgpu.WGPUBufferUsage_CopySrc);
    defer wgpu.wgpuBufferRelease(source);
    const encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, null);
    wgpu.wgpuCommandEncoderCopyBufferToBuffer(encoder, source, 0, bad, 0, 16);
    // An invalid command buffer handed to `wgpuQueueSubmit` is fatal in
    // wgpu-native, callback or not: the door drops it.
    submit.submitEncoder(device.queue, encoder, "copy_into_an_invalid_buffer");

    try std.testing.expect(gpu_errors.count() >= 1);
    try std.testing.expectEqual(@as(u32, 1), gpu_errors.droppedSubmits());
    var message: [gpu_errors.max_message_bytes]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, gpu_errors.lastMessage(&message), "map_read_storage") != null);

    // The next frame's work is submitted: the device is fine.
    const target = buffer(device.device, "target", wgpu.WGPUBufferUsage_CopyDst);
    defer wgpu.wgpuBufferRelease(target);
    const good = wgpu.wgpuDeviceCreateCommandEncoder(device.device, null);
    wgpu.wgpuCommandEncoderCopyBufferToBuffer(good, source, 0, target, 0, 16);
    submit.submitEncoder(device.queue, good, "a_valid_copy");
    _ = wgpu.wgpuDevicePoll(device.device, 1, null);
    try std.testing.expectEqual(@as(u32, 1), gpu_errors.droppedSubmits());
}

test "a GPU error marks only the work recorded before the next submit" {
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    try std.testing.expect(!gpu_errors.takeSuspect());
    gpu_errors.report("validation", "a bind group names a released view");
    try std.testing.expect(gpu_errors.takeSuspect());
    try std.testing.expect(!gpu_errors.takeSuspect());
    try std.testing.expectEqual(@as(u32, 1), gpu_errors.count());
}

test "a GPU error on a thread that makes something for later is that thread's own, and drops nobody's work" {
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    var aside: gpu_errors.Aside = .{};
    const Maker = struct {
        fn make(own: *gpu_errors.Aside) void {
            own.begin();
            defer own.end();
            gpu_errors.report("validation", "no such entry");
            gpu_errors.report("validation", "and what came of it");
        }
    };
    const thread = try std.Thread.spawn(.{}, Maker.make, .{&aside});
    thread.join();
    try std.testing.expectEqualStrings("no such entry", aside.message());
    try std.testing.expectEqual(0, gpu_errors.count());
    try std.testing.expect(!gpu_errors.takeSuspect());
    // Here it is a frame's again.
    gpu_errors.test_expects_errors = true;
    gpu_errors.report("validation", "a frame's own");
    try std.testing.expect(gpu_errors.takeSuspect());
}

test "a frame in pieces of which a GPU error dropped one is dropped from there on" {
    const device = try headless.sharedDevice();
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    const source = buffer(device.device, "source", wgpu.WGPUBufferUsage_CopySrc | wgpu.WGPUBufferUsage_CopyDst);
    defer wgpu.wgpuBufferRelease(source);
    const target = buffer(device.device, "target", wgpu.WGPUBufferUsage_CopySrc | wgpu.WGPUBufferUsage_CopyDst);
    defer wgpu.wgpuBufferRelease(target);
    wgpu.wgpuQueueWriteBuffer(device.queue, source, 0, &[4]u32{ 7, 7, 7, 7 }, 16);
    var frame = forward.Submitting{ .encoder = wgpu.wgpuDeviceCreateCommandEncoder(device.device, null) };
    defer wgpu.wgpuCommandEncoderRelease(frame.encoder);
    gpu_errors.report("validation", "a bind group names a released view");
    frame.cut(device.device, device.queue);
    try std.testing.expect(!frame.arrived);
    // Nothing is wrong with the next piece, but the picture it belongs to is not whole.
    wgpu.wgpuCommandEncoderCopyBufferToBuffer(frame.encoder, source, 0, target, 0, 16);
    frame.cut(device.device, device.queue);
    try std.testing.expect(!frame.arrived);
    const held = try support.readBuffer(allocator, u32, device, target, 4);
    defer allocator.free(held);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 0, 0 }, held);
    try std.testing.expectEqual(1, gpu_errors.droppedSubmits());
}

test "a device destroyed or released on purpose is not a lost one, and every later submit still draws" {
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;

    // The editor makes and drops headless devices (a screenshot, a capture);
    // dropping one may be reported with either of these reasons.
    gpu_errors.reportLost(wgpu.WGPUDeviceLostReason_Destroyed, "Device was destroyed.");
    gpu_errors.reportLost(wgpu.WGPUDeviceLostReason_CallbackCancelled, "The callback was cancelled.");
    try std.testing.expect(!gpu_errors.deviceLost());
    try std.testing.expect(!gpu_errors.takeSuspect());
    try std.testing.expectEqual(@as(u32, 0), gpu_errors.count());

    gpu_errors.reportLost(wgpu.WGPUDeviceLostReason_Unknown, "the driver was reset");
    try std.testing.expect(gpu_errors.deviceLost());
    try std.testing.expect(gpu_errors.takeSuspect());
    try std.testing.expect(gpu_errors.takeSuspect());

    gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    gpu_errors.reportLost(wgpu.WGPUDeviceLostReason_FailedCreation, "no adapter could make the device");
    try std.testing.expect(gpu_errors.deviceLost());
}

test "a reported error that says the device is lost is a lost device, and every later submit is dropped" {
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;

    // What wgpu-native hands the uncaptured-error callback once memory ran
    // short and the device was lost (a Windows CI runner under WARP): a
    // validation error, never the device-lost callback with a real reason.
    gpu_errors.report("validation", "Validation Error\n\nCaused by:\n  In wgpuQueueWriteBuffer\n    Parent device is lost\n");
    try std.testing.expect(gpu_errors.deviceLost());
    try std.testing.expect(gpu_errors.takeSuspect());
    try std.testing.expect(gpu_errors.takeSuspect());

    // Any other error is not a loss: the next frame draws.
    gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;
    gpu_errors.report("validation", "a bind group names a released view");
    try std.testing.expect(!gpu_errors.deviceLost());
    try std.testing.expect(gpu_errors.takeSuspect());
    try std.testing.expect(!gpu_errors.takeSuspect());
}

/// A folder under a temp dir for the crash reports, and the switch turned on
/// with a project folder that must never appear in a note.
const Reports = struct {
    tmp: std.testing.TmpDir,
    path_buffer: [std.Io.Dir.max_path_bytes]u8,
    path_len: usize,

    const project = "C:\\Users\\Alice\\games\\SecretBossRush";

    fn init(self: *Reports, enabled: bool) !void {
        self.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer self.tmp.cleanup();
        self.path_len = try self.tmp.dir.realPath(std.testing.io, &self.path_buffer);
        crash_report.resetForTest();
        crash_report.configure(.{ .enabled = enabled, .directory = self.path_buffer[0..self.path_len], .project_root = project });
    }

    fn deinit(self: *Reports) void {
        crash_report.resetForTest();
        self.tmp.cleanup();
    }

    /// The one note in the folder, or null.
    fn note(self: *Reports, out: []u8) !?[]const u8 {
        var dir = self.tmp.dir;
        var iterator = dir.iterate();
        var found: ?[]const u8 = null;
        while (try iterator.next(std.testing.io)) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "gpu-error-")) continue;
            try std.testing.expect(found == null);
            found = try dir.readFile(std.testing.io, entry.name, out);
        }
        return found;
    }
};

test "a GPU error leaves a note beside the crash reports when they are on, with the project's folder scrubbed" {
    var reports: Reports = undefined;
    try reports.init(true);
    defer reports.deinit();
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;

    gpu_errors.report("validation", "Texture binding 9 was given a released view; c:/users/alice/games/secretbossrush/assets/sky.hdr");
    var storage: [8 * 1024]u8 = undefined;
    const text = (try reports.note(&storage)) orelse return error.NoNoteWritten;
    try std.testing.expect(std.mem.indexOf(u8, text, "Texture binding 9 was given a released view") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "<project>/assets/sky.hdr") != null);
    var lower: [8 * 1024]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, std.ascii.lowerString(&lower, text), "alice") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Nothing was sent anywhere") != null);
}

test "a GPU error writes nothing when crash reports are off" {
    var reports: Reports = undefined;
    try reports.init(false);
    defer reports.deinit();
    gpu_errors.resetForTest();
    defer gpu_errors.resetForTest();
    gpu_errors.test_expects_errors = true;

    gpu_errors.report("validation", "a bind group names a released view");
    var storage: [8 * 1024]u8 = undefined;
    try std.testing.expect((try reports.note(&storage)) == null);
}
