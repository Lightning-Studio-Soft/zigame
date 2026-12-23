//! **A small project on a real graphics card**, for the tests of what a frame
//! costs and what the card holds: a folder of its own, a session, and a
//! renderer on the device every test shares.
const std = @import("std");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const headless = @import("headless.zig");

const testing = std.testing;
const allocator = std.testing.allocator;

pub const Scene = struct {
    tmp: testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    renderer: *headless.SessionRenderer,
    device: *const headless.HeadlessDevice,

    pub fn init() !Scene {
        return of("empty");
    }

    /// The same of any template or example (`project/templates.zig`).
    pub fn of(template: []const u8) !Scene {
        const device = try headless.sharedDevice();
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "measured" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, template, "Measured", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const renderer = try allocator.create(headless.SessionRenderer);
        errdefer allocator.destroy(renderer);
        renderer.* = try .initOn(allocator, device, root);
        session.setRenderer(renderer.renderer());
        return .{ .tmp = tmp, .root = root, .session = session, .renderer = renderer, .device = device };
    }

    pub fn deinit(self: *Scene) void {
        self.session.deinit();
        self.renderer.deinit();
        allocator.destroy(self.renderer);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn write(self: *Scene, relative: []const u8, bytes: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, relative });
        defer allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = bytes });
    }

    pub fn spawn(self: *Scene, name: []const u8, components_json: []const u8) !api.Entity {
        return self.session.ops().spawn(.{ .name = name, .components_json = components_json });
    }
};
