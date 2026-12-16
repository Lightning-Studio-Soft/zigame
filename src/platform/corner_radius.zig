/// Cosmic corner radius protocol client.
///
/// Uses the `cosmic_corner_radius_manager_v1` Wayland protocol to tell
/// cosmic-comp what corner radius the app wants. This avoids the compositor's
/// default 22px rounding on borderless windows.
///
/// Requires: wl_display pointer and xdg_toplevel pointer from SDL3 window properties.
const std = @import("std");

// ─── libwayland-client function types (loaded via dlsym) ─────────────────────

const WlInterface = extern struct {
    name: [*:0]const u8,
    version: c_int,
    method_count: c_int,
    methods: ?*const anyopaque,
    event_count: c_int,
    events: ?*const anyopaque,
};

const RoundtripQueueFn = *const fn (*anyopaque, *anyopaque) callconv(.c) c_int;
const CreateQueueFn = *const fn (*anyopaque) callconv(.c) ?*anyopaque;
const ProxyMarshalFlagsFn = *const fn (*anyopaque, u32, ?*const WlInterface, u32, u32, ...) callconv(.c) ?*anyopaque;
const ProxyAddListenerFn = *const fn (*anyopaque, *const anyopaque, ?*anyopaque) callconv(.c) c_int;
const ProxyGetVersionFn = *const fn (*anyopaque) callconv(.c) u32;
const ProxyDestroyFn = *const fn (*anyopaque) callconv(.c) void;
const ProxySetQueueFn = *const fn (*anyopaque, ?*anyopaque) callconv(.c) void;
const EventQueueDestroyFn = *const fn (*anyopaque) callconv(.c) void;
const ProxyCreateWrapperFn = *const fn (*anyopaque) callconv(.c) ?*anyopaque;
const ProxyWrapperDestroyFn = *const fn (*anyopaque) callconv(.c) void;
const DisplayFlushFn = *const fn (*anyopaque) callconv(.c) c_int;
const DispatchQueuePendingFn = *const fn (*anyopaque, *anyopaque) callconv(.c) c_int;
const PrepareReadQueueFn = *const fn (*anyopaque, *anyopaque) callconv(.c) c_int;
const ReadEventsFn = *const fn (*anyopaque) callconv(.c) c_int;
const CancelReadFn = *const fn (*anyopaque) callconv(.c) void;

/// Lazily-loaded libwayland-client functions.
const WaylandFns = struct {
    roundtrip_queue: RoundtripQueueFn,
    create_queue: CreateQueueFn,
    proxy_marshal_flags: ProxyMarshalFlagsFn,
    proxy_add_listener: ProxyAddListenerFn,
    proxy_get_version: ProxyGetVersionFn,
    proxy_destroy: ProxyDestroyFn,
    proxy_set_queue: ProxySetQueueFn,
    event_queue_destroy: EventQueueDestroyFn,
    proxy_create_wrapper: ProxyCreateWrapperFn,
    proxy_wrapper_destroy: ProxyWrapperDestroyFn,
    display_flush: DisplayFlushFn,
    dispatch_queue_pending: DispatchQueuePendingFn,
    prepare_read_queue: PrepareReadQueueFn,
    read_events: ReadEventsFn,
    cancel_read: CancelReadFn,
};

fn loadWaylandFns() ?WaylandFns {
    // SDL3 loaded libwayland-client with RTLD_LOCAL, so symbols aren't in the global namespace.
    // Use RTLD_NOLOAD to get a handle to the already-loaded library without loading it again.
    const lib = std.c.dlopen("libwayland-client.so.0", .{ .NOW = true, .NOLOAD = true }) orelse
        std.c.dlopen("libwayland-client.so.0", .{ .NOW = true }) orelse
        return null;
    // Note: wl_display_get_registry is an inline in headers — we call proxy_marshal_flags directly.
    // We use a display wrapper + private queue to avoid conflicting with SDL3's event loop.
    return .{
        .roundtrip_queue = @ptrCast(std.c.dlsym(lib, "wl_display_roundtrip_queue") orelse return null),
        .create_queue = @ptrCast(std.c.dlsym(lib, "wl_display_create_queue") orelse return null),
        .proxy_marshal_flags = @ptrCast(std.c.dlsym(lib, "wl_proxy_marshal_flags") orelse return null),
        .proxy_add_listener = @ptrCast(std.c.dlsym(lib, "wl_proxy_add_listener") orelse return null),
        .proxy_get_version = @ptrCast(std.c.dlsym(lib, "wl_proxy_get_version") orelse return null),
        .proxy_destroy = @ptrCast(std.c.dlsym(lib, "wl_proxy_destroy") orelse return null),
        .proxy_set_queue = @ptrCast(std.c.dlsym(lib, "wl_proxy_set_queue") orelse return null),
        .event_queue_destroy = @ptrCast(std.c.dlsym(lib, "wl_event_queue_destroy") orelse return null),
        .proxy_create_wrapper = @ptrCast(std.c.dlsym(lib, "wl_proxy_create_wrapper") orelse return null),
        .proxy_wrapper_destroy = @ptrCast(std.c.dlsym(lib, "wl_proxy_wrapper_destroy") orelse return null),
        .display_flush = @ptrCast(std.c.dlsym(lib, "wl_display_flush") orelse return null),
        .dispatch_queue_pending = @ptrCast(std.c.dlsym(lib, "wl_display_dispatch_queue_pending") orelse return null),
        .prepare_read_queue = @ptrCast(std.c.dlsym(lib, "wl_display_prepare_read_queue") orelse return null),
        .read_events = @ptrCast(std.c.dlsym(lib, "wl_display_read_events") orelse return null),
        .cancel_read = @ptrCast(std.c.dlsym(lib, "wl_display_cancel_read") orelse return null),
    };
}

// ─── Protocol interface descriptors ──────────────────────────────────────────

// wl_message struct matches libwayland's layout
const WlMessage = extern struct {
    name: [*:0]const u8,
    signature: [*:0]const u8,
    types: ?[*]const ?*const WlInterface,
};

// Types array for wl_registry::bind (the 4th arg references the bound interface — NULL = dynamic)
const registry_bind_types = [_]?*const WlInterface{ null, null, null, null };

// wl_registry methods: bind(uint name, string interface, uint version, new_id object)
const registry_methods = [_]WlMessage{
    .{ .name = "bind", .signature = "usun", .types = &registry_bind_types },
};

// wl_registry events: global(uint name, string interface, uint version), global_remove(uint name)
const registry_event_types = [_]?*const WlInterface{ null, null, null };
const registry_events = [_]WlMessage{
    .{ .name = "global", .signature = "usu", .types = &registry_event_types },
    .{ .name = "global_remove", .signature = "u", .types = null },
};

const wl_registry_interface = WlInterface{
    .name = "wl_registry",
    .version = 1,
    .method_count = 1,
    .methods = @ptrCast(&registry_methods),
    .event_count = 2,
    .events = @ptrCast(&registry_events),
};

const cosmic_corner_radius_manager_interface = WlInterface{
    .name = "cosmic_corner_radius_manager_v1",
    .version = 1,
    .method_count = 2,
    .methods = @ptrCast(&cosmic_manager_methods),
    .event_count = 0,
    .events = null,
};

const cosmic_corner_radius_toplevel_interface = WlInterface{
    .name = "cosmic_corner_radius_toplevel_v1",
    .version = 1,
    .method_count = 3,
    .methods = @ptrCast(&cosmic_toplevel_methods),
    .event_count = 0,
    .events = null,
};

// cosmic_corner_radius_manager_v1 methods:
//   opcode 0: destroy() — destructor
//   opcode 1: get_corner_radius(new_id<toplevel>, object<xdg_toplevel>)
const manager_get_corner_radius_types = [_]?*const WlInterface{
    &cosmic_corner_radius_toplevel_interface, // new_id
    null, // xdg_toplevel (existing object, type check not needed)
};
const cosmic_manager_methods = [_]WlMessage{
    .{ .name = "destroy", .signature = "", .types = null },
    .{ .name = "get_corner_radius", .signature = "no", .types = &manager_get_corner_radius_types },
};

// cosmic_corner_radius_toplevel_v1 methods:
//   opcode 0: destroy() — destructor
//   opcode 1: set_radius(uint, uint, uint, uint)
//   opcode 2: unset_radius()
const cosmic_toplevel_methods = [_]WlMessage{
    .{ .name = "destroy", .signature = "", .types = null },
    .{ .name = "set_radius", .signature = "uuuu", .types = null },
    .{ .name = "unset_radius", .signature = "", .types = null },
};

// ─── Registry listener ───────────────────────────────────────────────────────

const RegistryListenerData = struct {
    manager: ?*anyopaque = null,
    wl: *const WaylandFns = undefined,
};

fn registryGlobal(data: ?*anyopaque, registry: *anyopaque, name: u32, interface_name: [*:0]const u8, _: u32) callconv(.c) void {
    const state: *RegistryListenerData = @ptrCast(@alignCast(data));
    const target = "cosmic_corner_radius_manager_v1";
    if (std.mem.orderZ(u8, interface_name, target) == .eq) {
        // wl_registry::bind — opcode 0
        state.manager = state.wl.proxy_marshal_flags(
            registry,
            0,
            &cosmic_corner_radius_manager_interface,
            1,
            0,
            name,
            @as([*:0]const u8, target),
            @as(u32, 1),
            @as(?*anyopaque, null),
        );
    }
}

fn registryGlobalRemove(_: ?*anyopaque, _: *anyopaque, _: u32) callconv(.c) void {}

const registry_listener = [2]*const anyopaque{
    @ptrCast(&registryGlobal),
    @ptrCast(&registryGlobalRemove),
};

// ─── Public API ──────────────────────────────────────────────────────────────

/// Thread-safe roundtrip: flush requests, then use the prepare_read/read_events protocol
/// to safely coordinate with SDL3's cursor thread which also reads from the display socket.
fn displayRoundtrip(wl_fns: *const WaylandFns, display: *anyopaque, queue: *anyopaque) bool {
    // Dispatch any already-pending events on our queue first
    while (wl_fns.prepare_read_queue(display, queue) != 0) {
        _ = wl_fns.dispatch_queue_pending(display, queue);
    }
    // Flush outgoing requests
    if (wl_fns.display_flush(display) < 0) {
        wl_fns.cancel_read(display);
        return false;
    }
    // Read events from the socket — coordinates with other readers via reader_count
    if (wl_fns.read_events(display) < 0) {
        return false;
    }
    // Dispatch events that arrived for our queue
    _ = wl_fns.dispatch_queue_pending(display, queue);
    return true;
}

/// Set the corner radius on a Wayland toplevel window via cosmic-comp's protocol.
/// `display_ptr`: raw `wl_display*` from SDL3 window properties
/// `toplevel_ptr`: raw `xdg_toplevel*` from SDL3 window properties
/// `surface_ptr`: raw `wl_surface*` from SDL3 window properties
/// `radius`: corner radius in logical pixels (e.g., 6)
pub fn setCornerRadius(display_ptr: *anyopaque, toplevel_ptr: *anyopaque, surface_ptr: *anyopaque, radius: u32) bool {
    // Wayland is Linux-only; keep std.c.dlopen out of every other target's analysis.
    if (comptime @import("builtin").os.tag != .linux) return false;
    const wl_fns = loadWaylandFns() orelse {
        const err = std.c.dlerror();
        if (err) |e| {
            std.log.warn("Failed to load wayland functions: {s}", .{e});
        } else {
            std.log.warn("Failed to load wayland functions (dlsym returned null)", .{});
        }
        return false;
    };

    // Create our own event queue to avoid conflicting with SDL3's Wayland event loop.
    const queue = wl_fns.create_queue(display_ptr) orelse return false;
    defer wl_fns.event_queue_destroy(queue);

    // Create a display wrapper — this is the standard wayland mechanism for safely sharing
    // a connection between threads. Objects created via the wrapper inherit our private queue.
    const display_wrapper = wl_fns.proxy_create_wrapper(display_ptr) orelse return false;
    defer wl_fns.proxy_wrapper_destroy(display_wrapper);
    wl_fns.proxy_set_queue(display_wrapper, queue);

    // Get the registry via the wrapper — it will be assigned to our private queue automatically.
    // wl_display::get_registry is opcode 1, creates a new wl_registry object.
    const registry = wl_fns.proxy_marshal_flags(
        display_wrapper,
        1, // WL_DISPLAY_GET_REGISTRY opcode
        &wl_registry_interface,
        1, // version
        0, // no destroy flag
        @as(?*anyopaque, null), // new_id placeholder
    ) orelse return false;
    defer wl_fns.proxy_destroy(registry);

    // Listen for globals to find cosmic_corner_radius_manager_v1
    var listener_data = RegistryListenerData{ .wl = &wl_fns };
    _ = wl_fns.proxy_add_listener(registry, @ptrCast(&registry_listener), @ptrCast(&listener_data));

    // Manual roundtrip using prepare_read/read_events — the thread-safe pattern.
    // This coordinates properly with SDL3's cursor thread via wayland-client's reader_count.
    if (!displayRoundtrip(&wl_fns, display_ptr, queue)) return false;

    const manager = listener_data.manager orelse {
        std.log.warn("cosmic_corner_radius_manager_v1 not available", .{});
        return false;
    };
    defer {
        // Destroy manager (opcode 0, flags=1 = WL_MARSHAL_FLAG_DESTROY)
        _ = wl_fns.proxy_marshal_flags(manager, 0, null, 1, 1);
    }

    // get_corner_radius(new_id, toplevel) — opcode 1
    const corner_radius_obj = wl_fns.proxy_marshal_flags(
        manager,
        1,
        &cosmic_corner_radius_toplevel_interface,
        1,
        0,
        @as(?*anyopaque, null),
        toplevel_ptr,
    ) orelse {
        std.log.warn("Failed to create corner_radius toplevel object", .{});
        return false;
    };
    // NOTE: Do NOT destroy corner_radius_obj — per the protocol spec,
    // "destroy" unsets the corner radius on the next commit.
    // The object must live for the lifetime of the window.
    // Move it off our private queue to the default queue so it survives queue cleanup.
    wl_fns.proxy_set_queue(corner_radius_obj, null);

    // set_radius(top_left, top_right, bottom_right, bottom_left) — opcode 1
    _ = wl_fns.proxy_marshal_flags(corner_radius_obj, 1, null, 1, 0, radius, radius, radius, radius);

    // Commit the surface to apply double-buffered state (wl_surface::commit = opcode 6)
    _ = wl_fns.proxy_marshal_flags(surface_ptr, 6, null, wl_fns.proxy_get_version(surface_ptr), 0);

    // Flush to send all requests to the compositor (no roundtrip needed for fire-and-forget)
    _ = wl_fns.display_flush(display_ptr);

    std.log.info("Set corner radius to {d}px", .{radius});
    return true;
}
