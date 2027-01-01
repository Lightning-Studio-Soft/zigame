//! **Native code**: a project's `src/` compiled by the pinned Zig into a
//! shared library, registered through the engine's own registry and ticked in
//! the fixed step (docs/PROJECT_FORMAT.md -> "Native code").
//!
//! A `Native` is one project's library in one session: the Session opens it
//! (`create` + `start`), ticks it (`tick`), rebuilds and reloads it
//! (`rebuild`), reports on it (`diagnose`, `status`) and closes it (`destroy`).
//! Everything below is core tier: the compiler is a child process, the library
//! is loaded with the OS's own loader, and the one piece of C is the panic
//! guard.
//!
//! The rules, each a test in `native_tests.zig`:
//! - **Same registry.** A native component is a `ComponentMeta` registered
//!   after the built-ins, so the inspector, the scene file, `check`, the schema,
//!   Lua, the digest and the MCP tools take it with no case of their own.
//! - **The game was there first.** A component of the project keeps its name
//!   when a later zigame has a built-in called the same: that built-in is out
//!   of reach in this project (`shadowed`), and `diagnose` says so. The names
//!   1.0.0 had are the engine's, as they were then.
//! - **A broken `src/` costs nothing.** A failed build keeps the library that
//!   is loaded — or loads the last good one — and answers `path:line: error:`
//!   diagnostics.
//! - **A rebuild keeps the world** (`swap`): an unchanged struct keeps every
//!   byte in its store; a changed one keeps every described field by name.
//! - **A panic is not a crash** (`guard.zig`): the module faults, stops
//!   ticking, and says which system and why; Stop or a rebuild clears it.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("../ops/api.zig");
const builtins = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const component_meta = @import("../ecs/component_meta.zig");
const serialization = @import("../scene/serialization.zig");
const event_bus = @import("../components/event_bus.zig");
const parts = @import("../harness/parts.zig");
const log = @import("../util/log.zig").scoped(.native);

pub const sdk = @import("sdk.zig");
pub const compiler = @import("compiler.zig");
pub const diagnostics = @import("diagnostics.zig");
pub const library = @import("library.zig");
pub const module = @import("module.zig");
pub const guard = @import("guard.zig");
pub const web_link = @import("web_link.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const ComponentRegistry = registry_mod.ComponentRegistry;
const ComponentMeta = component_meta.ComponentMeta;
const Library = library.Library;

/// Where a packaged game carries its library, project-relative (`zigame build`
/// writes it; D30 (9)).
pub const prebuilt_dir = ".native";

/// How a host treats a project's native code.
pub const Mode = enum {
    /// Build `src/` when it changed, then load it: every host a person starts.
    build,
    /// Never compile: load `.native/<library>` when it is there (a packaged
    /// game, which has no compiler and must not look for one).
    prebuilt,
    /// No native code at all.
    off,
};

/// One project's native library in one session.
pub const Native = struct {
    allocator: Allocator,
    io: std.Io,
    /// Absolute, owned.
    project_root: []u8,
    mode: Mode,
    /// The engine's half of the boundary; the library keeps a pointer to it,
    /// which is why a `Native` lives on the heap.
    host: sdk.Host,

    lib: ?Library = null,
    declared: ?module.Declared = null,
    /// Absolute path of the loaded library, owned.
    library_path: ?[]u8 = null,
    /// The content hash of the loaded build (null for a prebuilt library).
    build_hash: ?u64 = null,
    /// The content hash of the last build that failed, until one succeeds.
    failed_hash: ?u64 = null,
    /// The registry's length before this module registered: natives come after
    /// every built-in, so dropping them is a truncation.
    registry_base: ?usize = null,
    /// The built-ins whose names this project's own components have, out of the
    /// registry for as long, in the order they were taken out.
    shadowed: std.ArrayList(Shadowed) = .empty,

    /// What the last build (or load) said; owned. Errors mean it failed.
    build_diagnostics: []api.Diagnostic = &.{},
    /// The compiler the last build ran, owned.
    compiler_path: ?[]u8 = null,
    /// Where the compiler is looked for (every place, unless a test narrows it).
    search: compiler.Search = .{},
    /// `src/` changed since the loaded build (the watcher said so, D30 (7)).
    stale: bool = false,
    /// The last system failure, until Stop or a rebuild.
    fault: ?Fault = null,
    /// The last build: whether the compiler ran, and how long it all took.
    last_rebuilt: bool = false,
    last_build_ms: u64 = 0,
    /// Set by `Host.fail` inside a guarded call.
    pending_fault: Fault = .{},
    pending: bool = false,
    /// The module linked into this binary (`linkedEntry`), which `start`
    /// installs in place of loading a library: the browser build.
    linked: ?Entry = null,

    /// A built-in out of reach here, and the place it had in the registry.
    pub const Shadowed = struct { place: usize, meta: ComponentMeta };

    /// A system that panicked or returned an error.
    pub const Fault = struct {
        system_buffer: [64]u8 = undefined,
        system_len: usize = 0,
        message_buffer: [256]u8 = undefined,
        message_len: usize = 0,
        frame: u64 = 0,

        pub fn system(self: *const Fault) []const u8 {
            return self.system_buffer[0..self.system_len];
        }

        pub fn message(self: *const Fault) []const u8 {
            return self.message_buffer[0..self.message_len];
        }
    };

    /// A `Native` for `project_root` when the project has native code for
    /// `mode` (`src/root.zig`, or a packaged `.native/` library); null when it
    /// has none, which is every project that never asked for it.
    pub fn create(allocator: Allocator, io: std.Io, project_root: []const u8, mode: Mode) Allocator.Error!?*Native {
        if (mode == .off) return null;
        // A target that loads no library (the browser) builds nothing either:
        // its route is link time — the project's module is part of this
        // binary when `zigame build --web` linked one in (`linkedEntry`,
        // docs/WEB.md -> "Native code"), and `start` installs it.
        if (comptime !library.supported) {
            const entry = linkedEntry() orelse return null;
            const self = try createFor(allocator, io, project_root, .prebuilt);
            self.linked = entry;
            return self;
        }
        const has_source = mode == .build and compiler.hasSource(io, project_root);
        if (!has_source and !hasPrebuilt(allocator, io, project_root)) return null;
        return try createFor(allocator, io, project_root, if (has_source) .build else .prebuilt);
    }

    /// A `Native` for `project_root` in `mode`, whatever the project holds —
    /// what `create` makes once it knows, and what a linked module
    /// (`installLinked`) starts from.
    pub fn createFor(allocator: Allocator, io: std.Io, project_root: []const u8, mode: Mode) Allocator.Error!*Native {
        const self = try allocator.create(Native);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .project_root = try allocator.dupe(u8, project_root),
            .mode = mode,
            .host = .{ .abi_version = sdk.abi_version, .ctx = undefined, .fail = hostFail },
        };
        self.host.ctx = self;
        return self;
    }

    /// Unload the library and free everything. The registry keeps its
    /// registrations (a Session frees the registry itself); call `unregister`
    /// first for a registry that outlives this.
    pub fn destroy(self: *Native) void {
        const allocator = self.allocator;
        self.dropLoaded();
        self.shadowed.deinit(allocator);
        diagnostics.free(allocator, self.build_diagnostics);
        if (self.compiler_path) |path| allocator.free(path);
        allocator.free(self.project_root);
        allocator.destroy(self);
    }

    /// The first load: build when the project has source (reusing a build of
    /// the same source), else load the packaged library. A failure is recorded
    /// in the diagnostics; the session opens either way.
    pub fn start(self: *Native, registry: *ComponentRegistry) void {
        self.startIn(null, registry);
    }

    /// `start` for a session whose `world` may hold a scene already: a project
    /// that is trusted only now.
    pub fn startIn(self: *Native, world: ?*World, registry: *ComponentRegistry) void {
        const one = [_]*World{world orelse undefined};
        const worlds: []const *World = if (world != null) &one else &.{};
        if (self.linked) |entry| {
            self.install(worlds, registry, entry, null, "(linked)", null) catch |err| {
                self.setSingleDiagnostic("the native code linked into this build was refused ({s})", .{@errorName(err)});
            };
            return;
        }
        switch (self.mode) {
            .build => _ = self.buildAndSwap(worlds, registry, false) catch |err| {
                self.setSingleDiagnostic("native build failed: {s}", .{@errorName(err)});
            },
            .prebuilt => {
                const path = prebuiltPath(self.allocator, self.project_root) catch return;
                defer self.allocator.free(path);
                self.swapCarrying(worlds, registry, path, null) catch |err| {
                    self.setSingleDiagnostic("{s}/{s}: not loaded ({s})", .{ prebuilt_dir, library.host_file_name, @errorName(err) });
                };
            },
            .off => {},
        }
    }

    /// What a rebuild did (`build_native`).
    pub const Rebuilt = struct {
        /// The compiler ran (false: this source was already built).
        compiled: bool,
        /// A different library is loaded now.
        reloaded: bool,
    };

    /// Build `src/` again (only when it changed, unless `force`) and, when the
    /// build succeeds and differs from what is loaded, swap it in with `world`
    /// kept. A failed build keeps the loaded library.
    pub fn rebuild(self: *Native, world: *World, registry: *ComponentRegistry, force: bool) !Rebuilt {
        const one = [_]*World{world};
        return self.rebuildCarrying(&one, registry, force);
    }

    /// `rebuild`, carrying every world in `worlds` across a swap — the live
    /// one and, while playing, the play snapshot's, so Stop can still read it
    /// after the layout changed (`native_ops.opBuildNative`).
    pub fn rebuildCarrying(self: *Native, worlds: []const *World, registry: *ComponentRegistry, force: bool) !Rebuilt {
        if (self.mode != .build) return .{ .compiled = false, .reloaded = false };
        return self.buildAndSwap(worlds, registry, force);
    }

    fn buildAndSwap(self: *Native, worlds: []const *World, registry: *ComponentRegistry, force: bool) !Rebuilt {
        const allocator = self.allocator;
        const started = std.Io.Timestamp.now(self.io, .awake);
        defer self.last_build_ms = @intCast(@max(0, started.durationTo(std.Io.Timestamp.now(self.io, .awake)).toMilliseconds()));
        self.last_rebuilt = false;

        const hash = try compiler.sourceHash(allocator, self.io, self.project_root, .host);
        if (!force and self.build_hash == hash and self.lib != null) {
            self.stale = false;
            return .{ .compiled = false, .reloaded = false };
        }
        // The same source failed a moment ago: its diagnostics still stand,
        // and compiling it again would say the same thing slower.
        if (!force and self.failed_hash == hash) return .{ .compiled = false, .reloaded = false };
        const cached = try compiler.libraryPath(allocator, self.project_root, hash, .host);
        defer allocator.free(cached);
        const already_built = if (std.Io.Dir.cwd().access(self.io, cached, .{})) |_| true else |_| false;

        var outcome: compiler.Outcome = undefined;
        if (already_built and !force) {
            outcome = .{ .ok = true, .diagnostics = &.{}, .library_path = try allocator.dupe(u8, cached) };
        } else {
            const found = try compiler.find(allocator, self.io, self.search);
            switch (found) {
                .missing => |missing| {
                    defer allocator.free(missing.report);
                    self.setSingleDiagnostic("native code needs Zig {s} and none was found (set ZIGAME_ZIG, or put it in zig/ beside zigame):\n{s}", .{ compiler.pinned_version, missing.report });
                    self.loadLastGood(worlds, registry);
                    return .{ .compiled = false, .reloaded = false };
                },
                .found => |compiler_found| {
                    if (self.compiler_path) |old| allocator.free(old);
                    self.compiler_path = compiler_found.path;
                },
            }
            // A forced build really runs the compiler, and throws nothing away:
            // the folder of the same hash may be the library that is loaded.
            outcome = try compiler.build(.{
                .allocator = allocator,
                .io = self.io,
                .project_root = self.project_root,
                .compiler = self.compiler_path.?,
                .hash = hash,
                .force = force,
            });
            self.last_rebuilt = true;
        }
        defer outcome.deinit(allocator);
        self.replaceDiagnostics(outcome.diagnostics);
        outcome.diagnostics = &.{};
        if (!outcome.ok) {
            self.failed_hash = hash;
            log.err("native build failed; {s}", .{if (self.lib != null) "the loaded library stays" else "loading the last good build"});
            if (self.lib == null) self.loadLastGood(worlds, registry);
            return .{ .compiled = self.last_rebuilt, .reloaded = false };
        }
        self.failed_hash = null;
        compiler.rememberGood(self.io, self.project_root, hash);
        if (self.build_hash == hash and self.lib != null) {
            self.stale = false;
            return .{ .compiled = self.last_rebuilt, .reloaded = false };
        }
        const had_library = self.lib != null;
        try self.swapCarrying(worlds, registry, outcome.library_path.?, hash);
        self.stale = false;
        compiler.prune(allocator, self.io, self.project_root, &.{hash});
        return .{ .compiled = self.last_rebuilt, .reloaded = had_library };
    }

    fn loadLastGood(self: *Native, worlds: []const *World, registry: *ComponentRegistry) void {
        if (self.lib != null) return;
        const hash = compiler.lastGood(self.allocator, self.io, self.project_root) orelse return;
        const path = compiler.libraryPath(self.allocator, self.project_root, hash, .host) catch return;
        defer self.allocator.free(path);
        self.swapCarrying(worlds, registry, path, hash) catch |err| {
            log.warn("the last good native build did not load ({s})", .{@errorName(err)});
            return;
        };
        log.warn("playing the last good native build; src/ does not build (see check)", .{});
    }

    /// Load the library at `path` and put it in place of the loaded one:
    /// register its components (after every built-in), carry each existing
    /// native component instance across, and unload the old library. On any
    /// refusal nothing changes and the error says why (in the diagnostics).
    pub fn swap(self: *Native, world: ?*World, registry: *ComponentRegistry, path: []const u8, hash: ?u64) !void {
        const one = [_]*World{world orelse return self.swapCarrying(&.{}, registry, path, hash)};
        return self.swapCarrying(&one, registry, path, hash);
    }

    /// `swap`, carrying every world in `worlds`.
    fn swapCarrying(self: *Native, worlds: []const *World, registry: *ComponentRegistry, path: []const u8, hash: ?u64) !void {
        var next_lib = Library.open(path) catch |err| {
            self.setSingleDiagnostic("{s}: the library did not load ({s})", .{ path, @errorName(err) });
            return err;
        };
        const entry = next_lib.lookup(Entry, sdk.entry_symbol) orelse {
            next_lib.close();
            self.setSingleDiagnostic("{s}: not a zigame native library (no {s})", .{ path, sdk.entry_symbol });
            return error.NotANativeLibrary;
        };
        self.install(worlds, registry, entry, next_lib, path, hash) catch |err| {
            next_lib.close();
            return err;
        };
    }

    /// **The link-time route** (the browser, D30 (9); the engine's tests): put
    /// a module that is part of this binary in place, exactly as `swap` puts a
    /// loaded one — `entry` is `sdk.moduleEntry(project)`.
    pub fn installLinked(self: *Native, world: ?*World, registry: *ComponentRegistry, entry: Entry) !void {
        const one = [_]*World{world orelse return self.install(&.{}, registry, entry, null, "(linked)", null)};
        return self.install(&one, registry, entry, null, "(linked)", null);
    }

    /// What a library exports under `sdk.entry_symbol`.
    pub const Entry = *const fn () callconv(.c) *const sdk.Module;

    /// `swap`'s second half: `next_lib` (null when linked) is taken over on
    /// success and left to the caller on an error.
    fn install(self: *Native, worlds: []const *World, registry: *ComponentRegistry, entry: Entry, next_lib: ?Library, path: []const u8, hash: ?u64) !void {
        const allocator = self.allocator;
        const transform = registry.getMetaByName("Transform") orelse return error.NoTransform;
        var refusal: module.Refusal = .{};
        var next = module.read(allocator, entry(), module.transformLayout(transform), &refusal) catch |err| switch (err) {
            error.Refused => {
                self.setSingleDiagnostic("{s}: {s}", .{ compiler.root_file, refusal.message() });
                return error.Refused;
            },
            else => |other| return other,
        };
        var keep_declared = false;
        defer if (!keep_declared) next.deinit();

        // No component of a project ever had one of the names 1.0.0 had: it
        // refused them, and "Transform" meaning two things breaks every tool.
        // A built-in that came later makes way (`shadow`).
        const base = self.registry_base orelse registry.count();
        for (next.metas) |*meta| {
            const index = builtinNamed(registry, base, meta.name) orelse continue;
            if (index >= builtins.first_release_count) continue;
            self.setSingleDiagnostic("{s}: native component \"{s}\" has the name of a built-in component", .{ compiler.root_file, meta.name });
            return error.Refused;
        }

        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);
        try self.shadowed.ensureTotalCapacity(allocator, next.metas.len);
        for (worlds) |carried| {
            try self.carryWorld(carried, &next);
            try self.carryBuiltins(carried, registry.allMetas()[0..base], &next);
        }

        // Registrations: drop the old natives, add the new ones.
        registry.truncate(base);
        try self.unshadow(registry);
        for (next.metas) |*meta| self.shadow(registry, meta.name);
        self.registry_base = registry.count();
        for (next.metas, next.id_slots) |*meta, slot| {
            try registry.register(meta.*);
            slot.* = meta.type_id;
        }

        // Only now is the old library unused: its metas left the registry
        // above and nothing ticks it any more.
        self.dropLoaded();
        self.lib = next_lib;
        self.declared = next;
        keep_declared = true;
        self.library_path = owned_path;
        self.build_hash = hash;
        self.fault = null;
        log.info("native code loaded: {d} components, {d} systems ({s})", .{ next.metas.len, next.systems.len, path });
    }

    /// Carry every instance of the loaded natives into `next`'s layout: an
    /// unchanged struct (same type id) stays in its store untouched; a changed
    /// one is re-written field by field by name; one `next` no longer declares
    /// is removed (and named).
    fn carryWorld(self: *Native, world: *World, next: *const module.Declared) !void {
        const current = if (self.declared) |*declared| declared else return;
        const allocator = self.allocator;
        for (current.metas) |*old| {
            const store = world.getStore(old.type_id) orelse continue;
            if (store.entities().len == 0) continue;
            const replacement = next.meta(old.name) orelse {
                const entities = try allocator.dupe(world_mod.Entity, store.entities());
                defer allocator.free(entities);
                for (entities) |entity| world.removeComponentByMeta(entity, old);
                log.warn("native component \"{s}\" is no longer declared: removed from {d} entities", .{ old.name, entities.len });
                continue;
            };
            if (replacement.type_id == old.type_id) continue;
            const carried = try self.carry(world, old, replacement);
            log.info("native component \"{s}\" changed shape: {d} entities carried across{s}", .{ old.name, carried.entities, carried.remark() });
        }
    }

    /// Everything in `world` that has a built-in whose name is one of `next`'s
    /// gets that one instead: a scene was read before the project's own code
    /// was there.
    fn carryBuiltins(self: *Native, world: *World, known: []const ComponentMeta, next: *const module.Declared) !void {
        for (next.metas) |*own| {
            for (known) |*built_in| {
                if (!std.mem.eql(u8, built_in.name, own.name)) continue;
                const carried = try self.carry(world, built_in, own);
                if (carried.entities > 0) log.info("\"{s}\" is the project's own from now on: {d} entities carried across{s}", .{ own.name, carried.entities, carried.remark() });
            }
        }
    }

    const Carried = struct {
        entities: usize = 0,
        skipped: usize = 0,

        fn remark(self: Carried) []const u8 {
            return if (self.skipped > 0) " (some fields no longer fit and took their defaults)" else "";
        }
    };

    /// Every `old` in `world` becomes a `replacement`, field by field by name.
    fn carry(self: *Native, world: *World, old: *const ComponentMeta, replacement: *const ComponentMeta) !Carried {
        const allocator = self.allocator;
        const store = world.getStore(old.type_id) orelse return .{};
        if (store.entities().len == 0) return .{};
        const entities = try allocator.dupe(world_mod.Entity, store.entities());
        defer allocator.free(entities);
        var carried = Carried{ .entities = entities.len };
        for (entities) |entity| {
            const bytes = world.getComponentByMeta(entity, old) orelse continue;
            const json = try serialization.componentToJson(allocator, old, bytes);
            defer allocator.free(json);
            const target = try world.ensureComponentByMeta(entity, replacement);
            carried.skipped += try applyByName(allocator, replacement, target, json);
            world.removeComponentByMeta(entity, old);
        }
        return carried;
    }

    /// Take the built-in called `name`, if there is one, out of reach. (Room
    /// for it was made before.)
    fn shadow(self: *Native, registry: *ComponentRegistry, name: []const u8) void {
        const place = builtinNamed(registry, registry.count(), name) orelse return;
        self.shadowed.appendAssumeCapacity(.{ .place = place, .meta = registry.takeOut(place) });
    }

    /// Every built-in is in reach again, where it was.
    fn unshadow(self: *Native, registry: *ComponentRegistry) !void {
        while (self.shadowed.getLastOrNull()) |last| {
            try registry.putBack(last.place, last.meta);
            _ = self.shadowed.pop();
        }
    }

    fn dropLoaded(self: *Native) void {
        if (self.declared) |*declared| declared.deinit();
        self.declared = null;
        if (self.lib) |*loaded| loaded.close();
        self.lib = null;
        if (self.library_path) |path| self.allocator.free(path);
        self.library_path = null;
    }

    /// Drop this module's registrations from `registry` (natives only).
    pub fn unregister(self: *Native, registry: *ComponentRegistry) void {
        const base = self.registry_base orelse return;
        registry.truncate(base);
        self.unshadow(registry) catch |err| log.warn("a built-in component stays out of reach ({s})", .{@errorName(err)});
        self.registry_base = registry.count();
    }

    /// `src/` changed on disk: the loaded build is stale until someone builds
    /// (the watcher never builds, D30 (7)).
    pub fn noteSourceChanged(self: *Native) void {
        if (self.mode == .build) self.stale = true;
    }

    /// Forget the last fault (Stop): the next Play runs the systems again.
    pub fn clearFault(self: *Native) void {
        self.fault = null;
    }

    /// The components the loaded library declares.
    pub fn components(self: *const Native) []const ComponentMeta {
        const declared = self.declared orelse return &.{};
        return declared.metas;
    }

    /// The systems the loaded library declares, in the order they run.
    pub fn systems(self: *const Native) []const module.System {
        const declared = self.declared orelse return &.{};
        return declared.systems;
    }

    /// One step of every system, in order (D30 (5)). Nothing runs while the
    /// module is faulted; a system that fails faults it for the rest of the
    /// step and every step after, until Stop or a rebuild.
    pub fn tick(self: *Native, context: TickContext) void {
        if (self.fault != null) return;
        const declared = self.declared orelse return;
        const transform = context.registry.getMetaByName("Transform") orelse return;
        var frame: TickFrame = .{ .native = self, .world = context.world, .registry = context.registry, .bus = context.bus };
        const raw: sdk.RawContext = .{
            .dt = context.dt,
            .frame = context.frame,
            .time = context.time,
            .transform_id = transform.type_id,
            .world = &frame,
            .api = &world_api,
            .host = &self.host,
        };
        for (declared.systems) |system| {
            self.pending = false;
            const began = if (context.timing) |timing| timing.begin(true) else null;
            // A failure reported with no guard to jump back to (the browser
            // build has none) still faults the module: `pending` says so.
            const done = guard.call(system.run, &raw) and !self.pending;
            if (context.timing) |timing| timing.end(.native, system.name, began);
            if (done) continue;
            var fault = if (self.pending) self.pending_fault else Fault{};
            if (!self.pending) {
                const unexplained = "the system stopped without saying why";
                @memcpy(fault.message_buffer[0..unexplained.len], unexplained);
                fault.message_len = unexplained.len;
            }
            fault.system_len = @min(system.name.len, fault.system_buffer.len);
            @memcpy(fault.system_buffer[0..fault.system_len], system.name[0..fault.system_len]);
            fault.frame = context.frame;
            self.fault = fault;
            log.err("{s}: native system \"{s}\" failed on frame {d}: {s} (it stops until Stop or a rebuild)", .{ compiler.root_file, fault.system(), fault.frame, fault.message() });
            return;
        }
    }

    /// The diagnostics `check` adds: the last build's, the fault, and a
    /// warning when `src/` changed since the loaded build. Allocated with
    /// `allocator` (free with `diagnostics.free`).
    pub fn diagnose(self: *const Native, allocator: Allocator) Allocator.Error![]api.Diagnostic {
        var list: std.ArrayList(api.Diagnostic) = .empty;
        errdefer {
            for (list.items) |item| {
                allocator.free(item.message);
                if (item.path) |path| allocator.free(path);
            }
            list.deinit(allocator);
        }
        for (self.build_diagnostics) |item| {
            const message = try allocator.dupe(u8, item.message);
            errdefer allocator.free(message);
            const path: ?[]u8 = if (item.path) |text| try allocator.dupe(u8, text) else null;
            errdefer if (path) |owned| allocator.free(owned);
            try list.append(allocator, .{ .severity = item.severity, .message = message, .path = path, .line = item.line });
        }
        if (self.fault) |*fault| {
            const message = try std.fmt.allocPrint(allocator, "native system \"{s}\" failed on frame {d}: {s}", .{ fault.system(), fault.frame, fault.message() });
            errdefer allocator.free(message);
            const path = try allocator.dupe(u8, compiler.root_file);
            errdefer allocator.free(path);
            try list.append(allocator, .{ .severity = .err, .message = message, .path = path });
        }
        for (self.shadowed.items) |*one| {
            const message = try std.fmt.allocPrint(allocator, "this project's own component \"{s}\" has the name of a newer built-in one, which is out of reach here. It works as before; to use zigame's {s} too, rename yours in src/, the scenes, the prefabs and the scripts", .{ one.meta.name, one.meta.name });
            errdefer allocator.free(message);
            const path = try allocator.dupe(u8, compiler.root_file);
            errdefer allocator.free(path);
            try list.append(allocator, .{ .severity = .info, .message = message, .path = path });
        }
        if (self.stale) {
            const message = try allocator.dupe(u8, "src/ changed since the loaded native build; build_native (zigame native <dir>, /native) compiles and loads it");
            errdefer allocator.free(message);
            const path = try allocator.dupe(u8, compiler.root_file);
            errdefer allocator.free(path);
            try list.append(allocator, .{ .severity = .warn, .message = message, .path = path });
        }
        return list.toOwnedSlice(allocator);
    }

    /// Whether the last build failed (its diagnostics hold an error).
    pub fn buildFailed(self: *const Native) bool {
        for (self.build_diagnostics) |item| {
            if (item.severity == .err) return true;
        }
        return false;
    }

    fn replaceDiagnostics(self: *Native, fresh: []api.Diagnostic) void {
        diagnostics.free(self.allocator, self.build_diagnostics);
        self.build_diagnostics = fresh;
    }

    /// Replace the diagnostics with one error (pointing at `src/root.zig` when
    /// the project has source) and log it.
    fn setSingleDiagnostic(self: *Native, comptime format: []const u8, args: anytype) void {
        const allocator = self.allocator;
        const message = std.fmt.allocPrint(allocator, format, args) catch return;
        const list = allocator.alloc(api.Diagnostic, 1) catch {
            allocator.free(message);
            return;
        };
        const path: ?[]u8 = if (self.mode == .build) allocator.dupe(u8, compiler.root_file) catch null else null;
        list[0] = .{ .severity = .err, .message = message, .path = path };
        self.replaceDiagnostics(list);
        log.err("{s}", .{message});
    }
};

/// What one tick needs from the session.
pub const TickContext = struct {
    world: *World,
    registry: *const ComponentRegistry,
    bus: ?*event_bus.Bus = null,
    frame: u64,
    dt: f32,
    time: f64,
    /// Where each system's time goes (docs/TESTING.md → "Why is it slow?").
    timing: ?parts.Timing = null,
};

/// The world a system call reaches through `WorldApi` (`sdk.RawContext.world`).
const TickFrame = struct {
    native: *Native,
    world: *World,
    registry: *const ComponentRegistry,
    bus: ?*event_bus.Bus,
    stores: StoreCache = .{},

    fn store(self: *TickFrame, type_id: u64) ?*world_mod.ErasedStore {
        return self.stores.get(self.world, self.registry, type_id);
    }
};

/// The stores a system's `get` found last: a system reads the same two or
/// three kinds of component for every entity it moves, and looking each up
/// by type id cost two hash lookups a call (2026-12-08). A system cannot add
/// a kind or drop one, so a store found stays the frame's.
pub const StoreCache = struct {
    found: [2]?*world_mod.ErasedStore = .{ null, null },
    /// Lookups that went to the registry and the world.
    misses: u64 = 0,

    pub fn get(self: *StoreCache, world: *World, registry: *const ComponentRegistry, type_id: u64) ?*world_mod.ErasedStore {
        for (self.found) |kept| {
            if (kept) |known| if (known.type_id == type_id) return known;
        }
        self.misses += 1;
        _ = registry.getMeta(type_id) orelse return null;
        const store_found = world.getStore(type_id) orelse return null;
        // Through a local: `self.found = .{ store_found, self.found[0] }`
        // writes slot 0 before it reads it, and kept one store twice.
        const previous = self.found[0];
        self.found = .{ store_found, previous };
        return store_found;
    }
};

const world_api: sdk.WorldApi = .{
    .entities = apiEntities,
    .get = apiGet,
    .find = apiFind,
    .log = apiLog,
    .emit = apiEmit,
};

const no_entities = [_]sdk.Entity{0};

fn frameOf(world: *anyopaque) *TickFrame {
    return @ptrCast(@alignCast(world));
}

fn apiEntities(world: *anyopaque, type_id: u64, len: *usize) callconv(.c) [*]const sdk.Entity {
    const frame = frameOf(world);
    const store = frame.world.getStore(type_id) orelse {
        len.* = 0;
        return &no_entities;
    };
    const entities = store.entities();
    len.* = entities.len;
    return if (entities.len == 0) &no_entities else entities.ptr;
}

fn apiGet(world: *anyopaque, entity: sdk.Entity, type_id: u64) callconv(.c) ?*anyopaque {
    const frame = frameOf(world);
    const found = frame.store(type_id) orelse return null;
    const bytes = frame.world.getInStoreMut(found, entity) orelse return null;
    return @ptrCast(bytes);
}

fn apiFind(world: *anyopaque, name: sdk.Str) callconv(.c) u64 {
    const frame = frameOf(world);
    const meta = frame.registry.getMetaByName(name.slice()) orelse return 0;
    return meta.type_id;
}

fn apiLog(world: *anyopaque, level: u32, message: sdk.Str) callconv(.c) void {
    _ = world;
    switch (level) {
        0 => log.info("{s}", .{message.slice()}),
        1 => log.warn("{s}", .{message.slice()}),
        else => log.err("{s}", .{message.slice()}),
    }
}

fn apiEmit(world: *anyopaque, name: sdk.Str, entity: sdk.Entity, number: f32) callconv(.c) void {
    const frame = frameOf(world);
    const bus = frame.bus orelse return;
    var event = event_bus.Event{ .kind = .custom, .source = entity, .number = number };
    event.setName(name.slice());
    bus.emitNextFrame(event);
}

fn hostFail(ctx: *anyopaque, message: sdk.Str) callconv(.c) void {
    const self: *Native = @ptrCast(@alignCast(ctx));
    const text = message.slice();
    self.pending_fault = .{};
    self.pending_fault.message_len = @min(text.len, self.pending_fault.message_buffer.len);
    @memcpy(self.pending_fault.message_buffer[0..self.pending_fault.message_len], text[0..self.pending_fault.message_len]);
    self.pending = true;
    guard.bail();
}

/// Apply the fields of `json` (one component object written through the old
/// metadata) that `meta` still has and still accepts; the number skipped.
fn applyByName(allocator: Allocator, meta: *const ComponentMeta, target: [*]u8, json: []const u8) !usize {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, json, .{}) catch return 0;
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |object| object,
        else => return 0,
    };
    var skipped: usize = 0;
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        if (meta.field(entry.key_ptr.*) == null) {
            skipped += 1;
            continue;
        }
        var single: std.json.ObjectMap = .empty;
        defer single.deinit(allocator);
        try single.put(allocator, entry.key_ptr.*, entry.value_ptr.*);
        serialization.applyComponentJson(meta, target, .{ .object = single }) catch {
            skipped += 1;
        };
    }
    return skipped;
}

/// The place of the component called `name` among the first `count` of
/// `registry`.
fn builtinNamed(registry: *const ComponentRegistry, count: usize, name: []const u8) ?usize {
    for (registry.allMetas()[0..count], 0..) |*meta, index| {
        if (std.mem.eql(u8, meta.name, name)) return index;
    }
    return null;
}

/// **The project's module linked into this binary** (the browser, D30 (9)):
/// `zigame build --web` links a native project's object, which exports
/// `sdk.entry_symbol`, with the engine archive. The engine names the symbol
/// WEAK, so a module with nothing linked in (every other game, the plain
/// `zig build web`) leaves it undefined and this answers null. Every target
/// that loads libraries answers null: their route is `swap`.
pub fn linkedEntry() ?Native.Entry {
    if (comptime library.supported or !builtin.cpu.arch.isWasm()) return null;
    const entry = @extern(?Native.Entry, .{ .name = sdk.entry_symbol, .linkage = .weak });
    return entry;
}

/// The packaged library's path in `project_root`.
pub fn prebuiltPath(allocator: Allocator, project_root: []const u8) Allocator.Error![]u8 {
    return std.fs.path.join(allocator, &.{ project_root, prebuilt_dir, library.host_file_name });
}

fn hasPrebuilt(allocator: Allocator, io: std.Io, project_root: []const u8) bool {
    const path = prebuiltPath(allocator, project_root) catch return false;
    defer allocator.free(path);
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

test {
    _ = @import("native_tests.zig");
    _ = @import("steam_tests.zig");
    _ = @import("steam_scan_tests.zig");
    // Reached only through `native.library`, so referenced here or its
    // tests never run (AGENTS.md -> conventions).
    _ = @import("library_tests.zig");
}
