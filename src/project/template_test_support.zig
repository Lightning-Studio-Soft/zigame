//! **A registry that loads a template's scene** — for tests. A template's
//! scripts are packages whose knobs are `zigame.fields`, so its scene
//! stores Script field values a bare registry does not know. This lays the
//! template down in a temporary folder (exactly as `zigame new` does) and
//! reads every declaration there (`scripting/fields_registry.zig`); the
//! registry it hands out is the one `check` and the editor load with.
const std = @import("std");
const project_mod = @import("project.zig");
const fields_registry = @import("../scripting/fields_registry.zig");
const registry_mod = @import("../ecs/component_registry.zig");

/// A template's scenes loadable outside a Session: the registry knows the
/// fields its packages' scripts declare.
pub const TemplateRegistry = struct {
    allocator: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    /// The created project's folder.
    dir: []u8,
    /// Heap: it holds pointers into itself and must not move.
    fields: *fields_registry.FieldsRegistry,

    /// Create `template_name` (a template or an example) in a temporary
    /// folder and read its scripts' declarations.
    pub fn init(allocator: std.mem.Allocator, template_name: []const u8) !TemplateRegistry {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const dir = try std.fs.path.join(allocator, &.{ buffer[0..length], template_name });
        errdefer allocator.free(dir);
        var project = try project_mod.Project.createWithOptions(allocator, dir, template_name, "Template", .{ .git = false });
        project.deinit();
        const fields = try allocator.create(fields_registry.FieldsRegistry);
        errdefer allocator.destroy(fields);
        try fields.init(allocator, dir);
        return .{ .allocator = allocator, .tmp = tmp, .dir = dir, .fields = fields };
    }

    /// The registry a template's scene loads with.
    pub fn registry(self: *const TemplateRegistry) *const registry_mod.ComponentRegistry {
        return &self.fields.registry;
    }

    /// Free the registry, its world and the files it read.
    pub fn deinit(self: *TemplateRegistry) void {
        self.fields.deinit();
        self.allocator.destroy(self.fields);
        self.allocator.free(self.dir);
        self.tmp.cleanup();
    }
};
