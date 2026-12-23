//! What a view tells somebody to do names things they can find: every name in
//! backticks is a component, a component's field, an import setting or a
//! setting of project.json.
const std = @import("std");
const views = @import("views.zig");
const components = @import("../components/mod.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Rendering = @import("../project/rendering_settings.zig").Settings;
const Settings = @import("../assets/import_settings.zig").Settings;

pub fn known(registry: *const ComponentRegistry, name: []const u8) bool {
    if (isOfProject(name)) return true;
    if (registry.getMetaByName(name) != null) return true;
    for (registry.allMetas()) |meta| {
        for (meta.fields) |field| if (std.mem.eql(u8, field.name, name)) return true;
    }
    inline for (comptime std.meta.fieldNames(Settings)) |setting| if (std.mem.eql(u8, setting, name)) return true;
    return false;
}

/// Whether project.json has it, by the way to it: `rendering.textures.streaming`.
fn isOfProject(path: []const u8) bool {
    inline for (comptime std.meta.fieldNames(Rendering)) |part| {
        const Part = @typeInfo(@FieldType(Rendering, part)).optional.child;
        inline for (comptime std.meta.fieldNames(Part)) |setting| {
            if (std.mem.eql(u8, path, "rendering." ++ part ++ "." ++ setting)) return true;
        }
    }
    return false;
}

test "views: every name in a view's advice is one the project has" {
    var registry: ComponentRegistry = .init(std.testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var looked_up: usize = 0;
    inline for (comptime std.meta.declarations(views.advice)) |decl| {
        var parts = std.mem.splitScalar(u8, @field(views.advice, decl), '`');
        _ = parts.next();
        while (parts.next()) |name| {
            errdefer std.debug.print("`{s}` in: {s}\n", .{ name, @field(views.advice, decl) });
            try std.testing.expect(known(&registry, name));
            looked_up += 1;
            _ = parts.next() orelse return error.OpenBacktick;
        }
    }
    try std.testing.expect(looked_up >= 8);
}
