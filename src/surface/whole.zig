//! This engine's whole public surface, Lua's names included: `surface.whole`
//! over a script runtime made for the purpose, in an empty world.
const std = @import("std");
const component_registry = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const lua_names = @import("../scripting/lua_names.zig");
const runtime_mod = @import("../scripting/runtime.zig");
const surface = @import("surface.zig");
const world_mod = @import("../ecs/world.zig");

/// Sorted lines in `surface.zig`'s format. Caller frees.
pub fn text(allocator: std.mem.Allocator) ![]u8 {
    var world = world_mod.World.init(allocator);
    defer world.deinit();
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    // It loads no script, so the folder it would load them from is never opened.
    const runtime = try runtime_mod.ScriptRuntime.init(allocator, &world, &registry, ".", .{});
    defer runtime.deinit();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    lua_names.write(runtime, &out.writer) catch return error.OutOfMemory;
    return surface.whole(allocator, out.written());
}
