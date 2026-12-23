//! **The Session's half of native code** (docs/PROJECT_FORMAT.md
//! -> "Native code"): opening a project's library with the session, ticking it
//! in the fixed step, the watcher's "src/ changed" (which only marks the build
//! stale — a file change never builds, D30 (7)), what `check` adds, and the
//! `build_native` op behind the CLI, the MCP tool and `/native`.
//!
//! Kept out of `ops.zig` so the Session changes by one call per seam: `open`
//! in `openWith`, `tick` in `tickSystems`, `diagnose` in `check`,
//! `onSourceChanged` in the hot-reload switch, `clearFault` on Stop.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const native_mod = @import("../native/native.zig");
const perf_ops = @import("perf_ops.zig");
const trust_ops = @import("trust_ops.zig");
const watcher_mod = @import("../project/watcher.zig");
const serialization = @import("../scene/serialization.zig");
const World = @import("../ecs/world.zig").World;

const Session = ops_mod.Session;
const Native = native_mod.Native;
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Open the project's native code with the session, per the host's `mode`:
/// build `src/` (reusing a build of the same source) and register what it
/// declares, or load a packaged library. `library`, when given, is loaded as
/// it is and nothing is compiled (a session an op opens, `OpenOptions`). Null
/// when the project has none.
pub fn open(session: *Session, mode: native_mod.Mode, library: ?[]const u8) ?*Native {
    if (library) |path| {
        const native = Native.createFor(session.allocator, session.io, session.project.root, .prebuilt) catch return null;
        native.swap(&session.world, &session.registry, path, null) catch |err| {
            log.warn("native library {s} not loaded ({s})", .{ path, @errorName(err) });
        };
        return native;
    }
    const native = (Native.create(session.allocator, session.io, session.project.root, mode) catch |err| {
        log.warn("native code not opened ({s})", .{@errorName(err)});
        return null;
    }) orelse return null;
    native.startIn(&session.world, &session.registry);
    exportSchema(session, native);
    return native;
}

/// The exported schema in `.zigame/schema/` follows the registry, so a project
/// read by a terminal agent sees its native components there too.
fn exportSchema(session: *Session, native: *const Native) void {
    if (native.components().len == 0 or !session.project.side_files) return;
    session.project.exportSchema(&session.registry) catch |err| {
        log.warn("schema export with the native components failed ({s})", .{@errorName(err)});
    };
}

/// One fixed step of every native system (`Session.tickSystems`, after the
/// behaviours and before the scripts).
pub fn tick(session: *Session, dt: f32) void {
    const native = session.native orelse return;
    native.tick(.{
        .world = &session.world,
        .registry = &session.registry,
        .bus = &session.bus,
        .frame = session.frame,
        .dt = dt,
        .time = session.elapsed,
        .timing = perf_ops.partTiming(session),
    });
}

/// Stop (and every harness reset): the next Play runs a faulted module again.
pub fn clearFault(session: *Session) void {
    if (session.native) |native| native.clearFault();
}

/// A file under `src/` changed on disk. Only a `.zig` file matters, and it
/// only marks the loaded build stale: building runs code outside the Lua
/// sandbox, so it waits for a person's action (D30 (7)). A project that
/// grew its first `src/root.zig` since it was opened gets a `Native` that has
/// built nothing yet, so `check` can say so.
pub fn onSourceChanged(session: *Session, path: []const u8, kind: watcher_mod.Kind) void {
    if (!std.mem.endsWith(u8, path, ".zig")) return;
    if (session.native == null) {
        if (!native_mod.compiler.hasSource(session.io, session.project.root)) return;
        session.native = Native.createFor(session.allocator, session.io, session.project.root, .build) catch return;
    }
    session.native.?.noteSourceChanged();
    log.info("native source {s}: {s} (build_native, /native or `zigame native` builds and loads it)", .{ @tagName(kind), path });
}

/// What `check` adds for native code; empty for a project with none.
pub fn diagnose(session: *const Session, allocator: Allocator) Allocator.Error![]api.Diagnostic {
    const native = session.native orelse return &.{};
    return native.diagnose(allocator);
}

/// `build_native`: build `src/` when it changed (or `force`) and load
/// it, the world kept.
pub fn opBuildNative(ctx: *anyopaque, allocator: Allocator, request: api.NativeBuildRequest) api.Error!api.NativeBuildResult {
    const session = from(ctx);
    // A project the person has not trusted builds nothing, whoever asks
    // (docs/PRIVACY.md → "Trusting a project").
    if (!session.trusted) return untrusted(allocator, session);
    if (session.native == null) {
        session.native = Native.create(session.allocator, session.io, session.project.root, .build) catch return error.OutOfMemory;
    }
    const native = session.native orelse return describe(allocator, null, .{ .compiled = false, .reloaded = false });
    // While playing, the play snapshot is carried across too: it was written
    // with the OLD layout, and a field or a component the new build dropped
    // would leave Stop unable to read it back.
    var snapshot_world: ?World = null;
    defer if (snapshot_world) |*held| held.deinit();
    if (session.snapshot) |json| {
        var held = World.init(session.allocator);
        if (serialization.worldFromJson(session.allocator, &held, &session.registry, json)) |_| {
            snapshot_world = held;
        } else |err| {
            held.deinit();
            log.warn("build_native: the play snapshot did not load ({s}); Stop may not restore it", .{@errorName(err)});
        }
    }
    var worlds_buffer: [2]*World = .{ &session.world, undefined };
    var world_count: usize = 1;
    if (snapshot_world) |*held| {
        worlds_buffer[1] = held;
        world_count = 2;
    }
    const rebuilt = native.rebuildCarrying(worlds_buffer[0..world_count], &session.registry, request.force) catch |err| {
        log.err("build_native: {s}", .{@errorName(err)});
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.IoFailed,
        };
    };
    if (rebuilt.reloaded) {
        if (snapshot_world) |*held| {
            const carried = try serialization.worldToJson(session.allocator, held, &session.registry);
            if (session.snapshot) |old| session.allocator.free(old);
            session.snapshot = carried;
        }
    }
    if (rebuilt.reloaded or rebuilt.compiled) exportSchema(session, native);
    return describe(allocator, native, rebuilt);
}

/// The answer in an untrusted Session: nothing built or loaded, and one error
/// that says why and who can change it (`trust_ops.untrusted_native_sentence`).
fn untrusted(allocator: Allocator, session: *const Session) Allocator.Error!api.NativeBuildResult {
    var result = try describe(allocator, null, .{ .compiled = false, .reloaded = false });
    errdefer freeResult(allocator, result);
    result.present = native_mod.compiler.hasSource(session.io, session.project.root);
    const diagnostics = try allocator.alloc(api.Diagnostic, 1);
    errdefer allocator.free(diagnostics);
    const message = try allocator.dupe(u8, trust_ops.untrusted_native_sentence);
    errdefer allocator.free(message);
    const path: ?[]const u8 = if (result.present) try allocator.dupe(u8, native_mod.compiler.root_file) else null;
    diagnostics[0] = .{ .severity = .err, .message = message, .path = path };
    result.diagnostics = diagnostics;
    return result;
}

/// The answer for a project with no native code (`present = false`).
pub fn absent(allocator: Allocator) Allocator.Error!api.NativeBuildResult {
    return describe(allocator, null, .{ .compiled = false, .reloaded = false });
}

fn describe(allocator: Allocator, maybe_native: ?*const Native, rebuilt: Native.Rebuilt) Allocator.Error!api.NativeBuildResult {
    const native = maybe_native orelse return .{
        .present = false,
        .ok = false,
        .compiled = false,
        .reloaded = false,
        .library = try allocator.dupe(u8, ""),
        .compiler = try allocator.dupe(u8, ""),
        .milliseconds = 0,
        .components = &.{},
        .systems = &.{},
        .diagnostics = &.{},
        .fault = try allocator.dupe(u8, ""),
    };
    var result: api.NativeBuildResult = .{
        .present = true,
        .ok = native.lib != null and !native.buildFailed(),
        .compiled = rebuilt.compiled,
        .reloaded = rebuilt.reloaded,
        .library = &.{},
        .compiler = &.{},
        .milliseconds = native.last_build_ms,
        .components = &.{},
        .systems = &.{},
        .diagnostics = &.{},
        .fault = &.{},
    };
    errdefer freeResult(allocator, result);
    const library = try allocator.dupe(u8, relativeTo(native.project_root, native.library_path orelse ""));
    std.mem.replaceScalar(u8, library, '\\', '/');
    result.library = library;
    result.compiler = try allocator.dupe(u8, native.compiler_path orelse "");
    const declared_components = native.components();
    const list = try allocator.alloc(api.NativeComponent, declared_components.len);
    for (list) |*entry| entry.* = .{ .name = &.{}, .fields = &.{} };
    result.components = list;
    for (declared_components, list) |meta, *entry| {
        entry.name = try allocator.dupe(u8, meta.name);
        const fields = try allocator.alloc([]const u8, meta.fields.len);
        for (fields) |*name| name.* = &.{};
        entry.fields = fields;
        for (meta.fields, fields) |descriptor, *name| name.* = try allocator.dupe(u8, descriptor.name);
    }
    const declared_systems = native.systems();
    const systems = try allocator.alloc([]const u8, declared_systems.len);
    for (systems) |*name| name.* = &.{};
    result.systems = systems;
    for (declared_systems, systems) |system, *name| name.* = try allocator.dupe(u8, system.name);
    result.diagnostics = try native.diagnose(allocator);
    result.fault = if (native.fault) |*fault|
        try std.fmt.allocPrint(allocator, "system \"{s}\" on frame {d}: {s}", .{ fault.system(), fault.frame, fault.message() })
    else
        try allocator.dupe(u8, "");
    return result;
}

/// `path` relative to `root` (forward slashes) when it is inside it.
fn relativeTo(root: []const u8, path: []const u8) []const u8 {
    if (path.len > root.len + 1 and std.mem.startsWith(u8, path, root) and (path[root.len] == '/' or path[root.len] == '\\')) return path[root.len + 1 ..];
    return path;
}

/// Release a `build_native` answer.
pub fn freeResult(allocator: Allocator, result: api.NativeBuildResult) void {
    allocator.free(result.library);
    allocator.free(result.compiler);
    for (result.components) |entry| {
        allocator.free(entry.name);
        for (entry.fields) |name| allocator.free(name);
        allocator.free(entry.fields);
    }
    allocator.free(result.components);
    for (result.systems) |name| allocator.free(name);
    allocator.free(result.systems);
    native_mod.diagnostics.free(allocator, @constCast(result.diagnostics));
    allocator.free(result.fault);
}

test {
    // The Phase 20 "Native components in Zig" scenario, through every door.
    _ = @import("gate20_native_tests.zig");
}
