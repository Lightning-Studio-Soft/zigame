//! **Has the compositor drawn this window's last frame?** — the Wayland half
//! of `gpu/frame_gate.zig`.
//!
//! A `wl_surface.frame` callback asked for just before a present rides on the
//! present's commit, and the compositor answers it when it draws that commit:
//! at the next refresh for a window on screen, never for one on a hidden
//! workspace. The callback lives on a queue of our own (a wrapper of SDL's
//! `wl_surface`), so SDL's event pump and the driver's present never dispatch
//! it, and the wait reads the display the thread-safe way
//! (`prepare_read`/`read_events`, as `corner_radius.zig` does) with a
//! timeout, so it cannot block for longer than it is told.
//!
//! libwayland-client is the one SDL loaded (`RTLD_NOLOAD` first); nothing here
//! links it. Linux only: elsewhere `init` returns null.
const std = @import("std");
const builtin = @import("builtin");
const log = @import("../util/log.zig").scoped(.gpu);

const Proxy = anyopaque;

const Fns = struct {
    create_queue: *const fn (*Proxy) callconv(.c) ?*anyopaque,
    event_queue_destroy: *const fn (*anyopaque) callconv(.c) void,
    proxy_create_wrapper: *const fn (*Proxy) callconv(.c) ?*Proxy,
    proxy_wrapper_destroy: *const fn (*Proxy) callconv(.c) void,
    proxy_set_queue: *const fn (*Proxy, ?*anyopaque) callconv(.c) void,
    proxy_marshal_flags: *const fn (*Proxy, u32, ?*const anyopaque, u32, u32, ...) callconv(.c) ?*Proxy,
    proxy_add_listener: *const fn (*Proxy, *const anyopaque, ?*anyopaque) callconv(.c) c_int,
    proxy_get_version: *const fn (*Proxy) callconv(.c) u32,
    proxy_destroy: *const fn (*Proxy) callconv(.c) void,
    display_flush: *const fn (*Proxy) callconv(.c) c_int,
    display_get_fd: *const fn (*Proxy) callconv(.c) c_int,
    prepare_read_queue: *const fn (*Proxy, *anyopaque) callconv(.c) c_int,
    read_events: *const fn (*Proxy) callconv(.c) c_int,
    cancel_read: *const fn (*Proxy) callconv(.c) void,
    dispatch_queue_pending: *const fn (*Proxy, *anyopaque) callconv(.c) c_int,
    /// `wl_callback_interface`, the library's own descriptor.
    callback_interface: *const anyopaque,

    fn load() ?Fns {
        const lib = std.c.dlopen("libwayland-client.so.0", .{ .NOW = true, .NOLOAD = true }) orelse
            std.c.dlopen("libwayland-client.so.0", .{ .NOW = true }) orelse return null;
        var fns: Fns = undefined;
        inline for (symbols) |pair| {
            @field(fns, pair[0]) = @ptrCast(std.c.dlsym(lib, pair[1]) orelse return null);
        }
        return fns;
    }

    /// Each field and the library's name for it.
    const symbols = [_]struct { []const u8, [:0]const u8 }{
        .{ "create_queue", "wl_display_create_queue" },
        .{ "event_queue_destroy", "wl_event_queue_destroy" },
        .{ "proxy_create_wrapper", "wl_proxy_create_wrapper" },
        .{ "proxy_wrapper_destroy", "wl_proxy_wrapper_destroy" },
        .{ "proxy_set_queue", "wl_proxy_set_queue" },
        .{ "proxy_marshal_flags", "wl_proxy_marshal_flags" },
        .{ "proxy_add_listener", "wl_proxy_add_listener" },
        .{ "proxy_get_version", "wl_proxy_get_version" },
        .{ "proxy_destroy", "wl_proxy_destroy" },
        .{ "display_flush", "wl_display_flush" },
        .{ "display_get_fd", "wl_display_get_fd" },
        .{ "prepare_read_queue", "wl_display_prepare_read_queue" },
        .{ "read_events", "wl_display_read_events" },
        .{ "cancel_read", "wl_display_cancel_read" },
        .{ "dispatch_queue_pending", "wl_display_dispatch_queue_pending" },
        .{ "callback_interface", "wl_callback_interface" },
    };
};

// wl_surface requests: destroy 0, attach 1, damage 2, frame 3.
const surface_frame_opcode: u32 = 3;

/// One window's frame callbacks. Heap-allocated: the callback's listener
/// holds its address, and `GpuDevice` moves.
pub const FrameCallbacks = struct {
    fns: Fns,
    display: *Proxy,
    queue: *anyopaque,
    /// SDL's `wl_surface`, wrapped so what it makes lands on `queue`.
    surface: *Proxy,
    /// The callback asked for and not answered yet.
    callback: ?*Proxy = null,
    drawn: bool = false,

    /// Null off Linux, or when libwayland-client or the wrapper is missing
    /// (the gate then stays open, as before).
    pub fn init(display: *anyopaque, wl_surface: *anyopaque) ?*FrameCallbacks {
        if (comptime builtin.os.tag != .linux) return null;
        const fns = Fns.load() orelse {
            log.warn("libwayland-client not found: a window on a hidden workspace may stop the frame loop", .{});
            return null;
        };
        const queue = fns.create_queue(display) orelse return null;
        const surface = fns.proxy_create_wrapper(wl_surface) orelse {
            fns.event_queue_destroy(queue);
            return null;
        };
        fns.proxy_set_queue(surface, queue);
        const self = std.heap.c_allocator.create(FrameCallbacks) catch {
            fns.proxy_wrapper_destroy(surface);
            fns.event_queue_destroy(queue);
            return null;
        };
        self.* = .{ .fns = fns, .display = display, .queue = queue, .surface = surface };
        return self;
    }

    pub fn deinit(self: *FrameCallbacks) void {
        if (self.callback) |callback| self.fns.proxy_destroy(callback);
        self.fns.proxy_wrapper_destroy(self.surface);
        self.fns.event_queue_destroy(self.queue);
        std.heap.c_allocator.destroy(self);
    }

    /// Ask to be told when the next commit is drawn. Sent ahead of the
    /// present's commit on the same connection, so it rides on it.
    pub fn request(self: *FrameCallbacks) bool {
        if (self.callback != null) return true;
        const callback = self.fns.proxy_marshal_flags(
            self.surface,
            surface_frame_opcode,
            self.fns.callback_interface,
            self.fns.proxy_get_version(self.surface),
            0,
            @as(?*anyopaque, null),
        ) orelse return false;
        if (self.fns.proxy_add_listener(callback, @ptrCast(&listener), self) != 0) {
            self.fns.proxy_destroy(callback);
            return false;
        }
        self.callback = callback;
        self.drawn = false;
        return true;
    }

    /// Wait at most `timeout_ms` for the answer; true once it came.
    pub fn wait(self: *FrameCallbacks, timeout_ms: u32) bool {
        const io = @import("../util/blocking_io.zig").io();
        const start = std.Io.Timestamp.now(io, .awake).nanoseconds;
        const limit: i96 = @as(i96, timeout_ms) * std.time.ns_per_ms;
        while (true) {
            // What already arrived for our queue first; `prepare_read_queue`
            // refuses while any is waiting.
            while (self.fns.prepare_read_queue(self.display, self.queue) != 0) {
                if (self.fns.dispatch_queue_pending(self.display, self.queue) < 0) return self.drawn;
            }
            if (self.drawn) {
                self.fns.cancel_read(self.display);
                return true;
            }
            _ = self.fns.display_flush(self.display);
            const elapsed = std.Io.Timestamp.now(io, .awake).nanoseconds - start;
            if (elapsed >= limit) {
                self.fns.cancel_read(self.display);
                return false;
            }
            const left_ms: i32 = @intCast(@divFloor(limit - elapsed + std.time.ns_per_ms - 1, std.time.ns_per_ms));
            var fds = [_]std.posix.pollfd{.{ .fd = self.fns.display_get_fd(self.display), .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, left_ms) catch 0;
            if (ready > 0) {
                if (self.fns.read_events(self.display) < 0) return self.drawn;
            } else {
                self.fns.cancel_read(self.display);
            }
            if (self.fns.dispatch_queue_pending(self.display, self.queue) < 0) return self.drawn;
            if (self.drawn) return true;
        }
    }

    fn done(data: ?*anyopaque, callback: *Proxy, _: u32) callconv(.c) void {
        const self: *FrameCallbacks = @ptrCast(@alignCast(data orelse return));
        self.fns.proxy_destroy(callback);
        if (self.callback == callback) self.callback = null;
        self.drawn = true;
    }

    const listener = [1]*const anyopaque{@ptrCast(&done)};
};
