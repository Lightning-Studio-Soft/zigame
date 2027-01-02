//! **A GPU error never kills the process** (docs/RENDERING.md → "GPU errors").
//!
//! A wgpu device made with no uncaptured-error callback hands every error that
//! no error scope catches to wgpu-native's default handler, which panics: one
//! validation error anywhere — a bad bind group in the preview, a format
//! mismatch — and the editor was gone without a word (a Rust abort, exit code
//! `0xc0000409` on Windows, with no message a person ever sees). Every device
//! the engine makes (`device.zig`, `headless.zig`) is given the callbacks here
//! instead. They:
//!
//!  - log the error with wgpu's own message (the first few, then one in a
//!    hundred, so a frame that fails every time does not flood the log), and
//!    count it (`count`), keeping the last message (`lastMessage`);
//!  - mark the work recorded since the last submit as suspect, so
//!    `submit.submitEncoder` drops that command buffer instead of handing it
//!    to `wgpuQueueSubmit` — which wgpu-native treats as FATAL for an invalid
//!    buffer, callback or not. The next frame records afresh and draws;
//!  - on a lost device (not one destroyed or released on purpose; an error
//!    that says `lost_words` is one), say so plainly and stop every later
//!    submit (`deviceLost`): wgpu-native's submit to a lost device is fatal
//!    whatever it is handed;
//!  - when crash reports are on, write the message beside them
//!    (`crash_report.writeNote`, the same scrubs), so it outlives the process.
//!
//! An error scope (`compute.ErrorScope`) still catches what it is pushed for
//! first: a test that counts errors sees them exactly as before. Without a
//! scope, a test's GPU error is an error-level log, which fails that test (and
//! only that test) instead of aborting the whole test binary.
//!
//! What this cannot catch: a panic inside wgpu-native that is not an error it
//! reports — a released handle used again (the stale sky maps of
//! `environment_land_tests.zig`). That is a bug to fix where it is. Every
//! submit goes through `submit.submitEncoder` (`submit_scan_tests.zig` fails
//! on any other `wgpuQueueSubmit`).
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const crash_report = @import("../util/crash_report.zig");
const log = @import("../util/log.zig").scoped(.gpu);

/// Errors logged in full before the log thins to one in `log_every`.
pub const logged_in_full: u32 = 8;
/// After the first `logged_in_full`, one error in this many is logged.
pub const log_every: u32 = 100;
/// Notes written beside the crash reports, at most, per process.
pub const max_notes: u32 = 4;
/// The longest message kept for `lastMessage`; a longer one is cut.
pub const max_message_bytes = 1024;
/// **The words that say a device was lost**: wgpu-core's for `DeviceError::Lost`.
/// wgpu-native (v29) reports almost every error on a lost device as a
/// validation error carrying them (the error that wraps the loss hides it from
/// the cause chain its device-lost callback is fired from), and fires that
/// callback for the rest with the reason `Destroyed`. So a reported error with
/// these words, not the callback, is how a lost device is told
/// (`report`). Every later `wgpuQueueSubmit` to it is fatal.
pub const lost_words = "Parent device is lost";

var errors = std.atomic.Value(u32).init(0);
var suspect = std.atomic.Value(bool).init(false);
var lost = std.atomic.Value(bool).init(false);
var dropped = std.atomic.Value(u32).init(0);
var made_again = std.atomic.Value(u32).init(0);
var notes = std.atomic.Value(u32).init(0);

var message_lock = std.atomic.Value(bool).init(false);
var message_storage: [max_message_bytes]u8 = undefined;
var message_len: usize = 0;

/// The uncaptured-error half of a `WGPUDeviceDescriptor`.
pub fn uncapturedErrorCallbackInfo() wgpu.WGPUUncapturedErrorCallbackInfo {
    return .{ .nextInChain = null, .callback = onError, .userdata1 = null, .userdata2 = null };
}

/// The device-lost half of a `WGPUDeviceDescriptor`.
pub fn deviceLostCallbackInfo() wgpu.WGPUDeviceLostCallbackInfo {
    return .{ .nextInChain = null, .mode = wgpu.WGPUCallbackMode_AllowSpontaneous, .callback = onLost, .userdata1 = null, .userdata2 = null };
}

/// GPU errors no scope caught, and lost devices, since the process started.
pub fn count() u32 {
    return errors.load(.acquire);
}

/// Command buffers `submit.submitEncoder` dropped instead of submitting.
pub fn droppedSubmits() u32 {
    return dropped.load(.acquire);
}

/// The same without those whose work was submitted again at once (`madeAgain`): what
/// is missing somewhere. A still in which this grew is drawn once more (`headless.zig`).
pub fn unmadeSubmits() u32 {
    return dropped.load(.acquire) -% made_again.load(.acquire);
}

/// The caller recorded the work of `buffers` dropped command buffers again, and it was submitted.
pub fn madeAgain(buffers: u32) void {
    _ = made_again.fetchAdd(buffers, .acq_rel);
}

/// Whether a device was lost. Nothing is submitted after that.
pub fn deviceLost() bool {
    return lost.load(.acquire);
}

/// The last error's message (cut to `max_message_bytes`), copied into
/// `buffer`; empty before the first.
pub fn lastMessage(buffer: []u8) []const u8 {
    lock();
    defer unlock();
    const len = @min(buffer.len, message_len);
    @memcpy(buffer[0..len], message_storage[0..len]);
    return buffer[0..len];
}

/// **Whether the work recorded since the last call may be invalid**, and
/// forget it: an error was reported since then (by the encoder's pass, its
/// finish, or a resource it uses), or the device is gone. The caller drops
/// that command buffer — `wgpuQueueSubmit` of an invalid one is fatal in
/// wgpu-native — and counts it (`droppedSubmits`). Conservative: an error
/// from an unrelated encoder also drops this one, which costs one frame.
pub fn takeSuspect() bool {
    if (builtin.is_test and refusedByTest()) report("out-of-memory", "a test's: no memory");
    const was = suspect.swap(false, .acq_rel);
    if (was or deviceLost()) {
        _ = dropped.fetchAdd(1, .acq_rel);
        return true;
    }
    return false;
}

/// Record one error as the callback does: count, keep, log (thinned), mark
/// the recorded work suspect, write a note when crash reports are on. An error
/// that says the device is lost (`lost_words`) also marks the device lost. The
/// callback's body, and the door a test uses to stand in for a driver.
pub fn report(kind: []const u8, message: []const u8) void {
    defer if (std.mem.indexOf(u8, message, lost_words) != null) markLost(lost_words);
    if (Aside.heard(message)) return;
    const number = errors.fetchAdd(1, .acq_rel) + 1;
    suspect.store(true, .release);
    keep(message);
    if (number <= logged_in_full or number % log_every == 0) {
        const format = "GPU {s} error #{d} (the frame's work is dropped; the next frame draws): {s}";
        // A test with no scope that meets a GPU error fails — that test, not
        // the whole binary as the old abort did. `util/log.zig` would print
        // it as a warning in a test build and let the test pass.
        if (builtin.is_test and !test_expects_errors) {
            std.log.scoped(.gpu).err(format, .{ kind, number, message });
        } else {
            log.err(format, .{ kind, number, message });
        }
    }
    note("gpu-error", message);
}

/// **What goes wrong on a thread that records nothing**, but makes a pipeline for later: it
/// spoils no frame's work, so none is dropped for it, and whoever made the pipeline tells of
/// it. For as long as `begin` to `end`, on that thread alone: wgpu calls back on the thread that
/// made the mistake. **No scope may lie open on the device meanwhile** (`pipeline_share.pushScope`):
/// an error goes to that one first, whoever laid it there.
pub const Aside = struct {
    /// The engine's text stands around a project's, so the words may be many.
    storage: [4096]u8 = undefined,
    len: usize = 0,
    before: ?*Aside = null,

    threadlocal var current: ?*Aside = null;

    pub fn begin(self: *Aside) void {
        self.before = current;
        current = self;
    }

    pub fn end(self: *Aside) void {
        current = self.before;
    }

    /// Whether somebody on this thread hears of it: then it is no one else's. For a device's handler.
    pub fn heard(words: []const u8) bool {
        const aside = current orelse return false;
        aside.hear(words);
        return true;
    }

    /// Whoever hears this thread's errors now: for one that works in its place (`lend`).
    pub fn listening() ?*Aside {
        return current;
    }

    /// Have this thread's errors heard by `other`, which stands still meanwhile. What it gives
    /// back is lent again when the work is done.
    pub fn lend(other: ?*Aside) ?*Aside {
        defer current = other;
        return current;
    }

    /// The first thing that went wrong; empty for nothing.
    pub fn message(self: *const Aside) []const u8 {
        return self.storage[0..self.len];
    }

    fn hear(self: *Aside, words: []const u8) void {
        if (self.len > 0) return;
        self.len = @min(words.len, self.storage.len);
        @memcpy(self.storage[0..self.len], words[0..self.len]);
    }
};

/// Set by a test that makes GPU errors on purpose (this module's own), so
/// they are logged as warnings instead of failing it. Test-only.
pub var test_expects_errors = false;

/// Submits since `refuseForTest`, and which of them it refuses.
var test_submits = std.atomic.Value(u32).init(0);
var test_first: u32 = 0;
var test_count: u32 = 0;

/// From now on the graphics card refuses `most` submits, after `first` that it takes:
/// each is dropped as if the driver had no memory for it. Test-only.
pub fn refuseForTest(first: u32, most: u32) void {
    test_expects_errors = true;
    test_first = first;
    test_count = most;
    test_submits.store(0, .release);
}

/// Submits since `refuseForTest`. Test-only.
pub fn submitsForTest() u32 {
    return test_submits.load(.acquire);
}

fn refusedByTest() bool {
    return test_submits.fetchAdd(1, .acq_rel) -% test_first < test_count;
}

/// Put the module back to the state a fresh process starts in. Test-only.
pub fn resetForTest() void {
    refuseForTest(0, 0);
    test_expects_errors = false;
    errors.store(0, .release);
    suspect.store(false, .release);
    lost.store(false, .release);
    dropped.store(0, .release);
    made_again.store(0, .release);
    notes.store(0, .release);
    lock();
    message_len = 0;
    unlock();
}

fn onError(_: [*c]const wgpu.WGPUDevice, kind: wgpu.WGPUErrorType, message: wgpu.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    report(kindName(kind), stringView(message));
}

fn onLost(_: [*c]const wgpu.WGPUDevice, reason: wgpu.WGPUDeviceLostReason, message: wgpu.WGPUStringView, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) void {
    reportLost(reason, stringView(message));
}

/// Record a lost device as the callback does. The callback's body, and the
/// door a test uses to stand in for a driver.
///
/// ⚠ **Only a loss nobody asked for counts.** A device destroyed or released
/// on purpose (`Destroyed`, `CallbackCancelled`) — the editor makes and drops
/// headless devices for screenshots and captures — changes nothing: `lost` is
/// one flag for the process, and setting it would drop every later submit of
/// every device, a preview frozen for good. `Unknown`, `FailedCreation` and
/// any reason this file does not know are a real loss.
pub fn reportLost(reason: wgpu.WGPUDeviceLostReason, message: []const u8) void {
    if (reason == wgpu.WGPUDeviceLostReason_Destroyed or reason == wgpu.WGPUDeviceLostReason_CallbackCancelled) {
        log.debug("A GPU device was released on purpose (reason {d}): {s}", .{ reason, message });
        return;
    }
    _ = errors.fetchAdd(1, .acq_rel);
    keep(message);
    markLost(message);
}

/// Mark the device lost: every later submit is dropped (`takeSuspect`), and
/// the person is told once, plainly.
fn markLost(message: []const u8) void {
    suspect.store(true, .release);
    if (lost.swap(true, .acq_rel)) return;
    log.err("The GPU device was lost ({s}); the preview stops drawing. Save your work and restart zigame.", .{message});
    note("gpu-device-lost", message);
}

fn note(kind: []const u8, message: []const u8) void {
    if (notes.load(.acquire) >= max_notes) return;
    if (!crash_report.isEnabled()) return;
    if (notes.fetchAdd(1, .acq_rel) >= max_notes) return;
    _ = crash_report.writeNote(kind, message);
}

fn keep(message: []const u8) void {
    lock();
    defer unlock();
    message_len = @min(message.len, message_storage.len);
    @memcpy(message_storage[0..message_len], message[0..message_len]);
}

fn lock() void {
    while (message_lock.swap(true, .acquire)) std.atomic.spinLoopHint();
}

fn unlock() void {
    message_lock.store(false, .release);
}

fn kindName(kind: wgpu.WGPUErrorType) []const u8 {
    return switch (kind) {
        wgpu.WGPUErrorType_Validation => "validation",
        wgpu.WGPUErrorType_OutOfMemory => "out-of-memory",
        wgpu.WGPUErrorType_Internal => "internal",
        else => "unknown",
    };
}

fn stringView(view: wgpu.WGPUStringView) []const u8 {
    if (view.length == 0 or view.data == null) return "";
    if (view.length == std.math.maxInt(usize)) return std.mem.span(view.data);
    return view.data[0..view.length];
}

test {
    _ = @import("gpu_errors_tests.zig");
}
