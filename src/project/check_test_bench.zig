//! **A small project for `zigame check`**: the `empty` template in a folder of the test's own, with the engine's components.
//! What a test is about it writes over it. Test code only.
const std = @import("std");
const components = @import("../components/mod.zig");
const validate = @import("validate.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Project = @import("project.zig").Project;
const TestFolder = @import("../util/test_folder.zig").TestFolder;
const test_project = @import("test_project.zig");

const allocator = std.testing.allocator;

pub const Bench = struct {
    folder: TestFolder,
    project: Project,
    registry: ComponentRegistry,

    pub fn init() !Bench {
        var folder: TestFolder = try .init();
        errdefer folder.deinit();
        var project = try test_project.createEmpty(&folder, "Check");
        errdefer project.deinit();
        var registry: ComponentRegistry = .init(allocator);
        errdefer registry.deinit();
        try components.registerBuiltins(&registry);
        return .{ .folder = folder, .project = project, .registry = registry };
    }

    pub fn deinit(self: *Bench) void {
        self.registry.deinit();
        self.project.deinit();
        self.folder.deinit();
    }

    /// What `check` says. The caller frees it (`validate.freeDiagnostics`).
    pub fn check(self: *Bench) ![]validate.Diagnostic {
        return validate.validateProject(allocator, &self.project, &self.registry);
    }
};
