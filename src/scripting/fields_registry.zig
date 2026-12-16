//! **A registry that knows every script's declared fields** — for a caller
//! with no `Session`: `zigame build`'s check before it packages a game, and
//! tests that load a scene file on their own.
//!
//! A `Script` component carries the fields its file declares with
//! `zigame.fields` (`script_fields.zig`), and a scene stores their values next
//! to `path` and `enabled`. A bare `ComponentRegistry` has never heard of them,
//! so it reads `"speed": 2` as a field `Script` does not have and refuses the
//! whole scene — which is what `zigame build` did to any project whose scripts
//! declare fields, the templates' packages first among them. This is the
//! Session's own arrangement in miniature: a world, a registry with the
//! built-ins, and a script runtime over the project whose declaration table is
//! the registry's `dynamic` source. Nothing runs: declarations are read
//! without executing a script.
const std = @import("std");
const core = @import("../core.zig");
const runtime_mod = @import("runtime.zig");

const Allocator = std.mem.Allocator;

/// The built-in components plus every script's declared fields, for one project.
pub const FieldsRegistry = struct {
    registry: core.ecs.ComponentRegistry,
    world: core.ecs.World,
    /// Null when the Lua state could not be made; the registry then knows the
    /// built-ins only, exactly what a caller had before.
    runtime: ?*runtime_mod.ScriptRuntime,

    /// Build it in place (the runtime keeps pointers to the world and the
    /// registry, which must not move): `var fields: FieldsRegistry = undefined;
    /// try fields.init(allocator, project.root);`.
    pub fn init(self: *FieldsRegistry, allocator: Allocator, project_dir: []const u8) error{OutOfMemory}!void {
        self.registry = core.ecs.ComponentRegistry.init(allocator);
        errdefer self.registry.deinit();
        // The built-ins register once into an empty registry: only memory can fail.
        core.components.registerBuiltins(&self.registry) catch return error.OutOfMemory;
        self.world = core.ecs.World.init(allocator);
        errdefer self.world.deinit();
        self.runtime = runtime_mod.ScriptRuntime.init(allocator, &self.world, &self.registry, project_dir, .{ .log_failures = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LuaStateFailed => null,
        };
        if (self.runtime) |runtime| self.registry.dynamic = runtime.fields.source();
    }

    /// Free the runtime, the world and the registry (in that order).
    pub fn deinit(self: *FieldsRegistry) void {
        if (self.runtime) |runtime| runtime.deinit();
        self.registry.dynamic = null;
        self.world.deinit();
        self.registry.deinit();
        self.* = undefined;
    }
};

test {
    _ = @import("fields_registry_tests.zig");
}
