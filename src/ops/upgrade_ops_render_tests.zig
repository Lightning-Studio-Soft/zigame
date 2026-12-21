//! **One real picture** for an upgrade's comparison (docs/PACKAGING.md →
//! "Upgrading a project"). The core tier compares fake PNGs
//! (`project/upgrade_tests.zig`); this draws a template's scene through the
//! screenshot op, the path `zigame screenshot` takes on each engine, at the
//! size a try draws its scenes. Drawn twice, it is one picture at the
//! tolerance a project's own pictures have. Drawn with its lights off, the
//! report says it looks different.
const std = @import("std");
const ops_mod = @import("ops.zig");
const upgrade = @import("../project/upgrade.zig");
const components = @import("../components/mod.zig");
const headless = @import("../gpu/headless.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "upgrade compare: a real scene drawn twice is the same picture, and drawn with its lights off it looks different" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "sandbox3d", "Look", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    // The renderer `zigame screenshot` draws with, on the tier's shared device.
    var renderer = headless.SessionRenderer.initOn(allocator, device, root) catch return error.SkipZigTest;
    defer renderer.deinit();
    session.setRenderer(renderer.renderer());
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scene = session.scene_path orelse return error.NoScene;

    const old = try draw(session, arena, "old.png");
    const again = try draw(session, arena, "new.png");
    for (session.world.entitiesWith(components.LightComponent)) |entity| {
        const light = session.world.getComponentMut(entity, components.LightComponent) orelse continue;
        light.intensity = 0;
    }
    const dark = try draw(session, arena, "dark.png");

    const before: upgrade.Record = .{ .engine = "1.0.0", .pictures = &.{.{ .scene = scene, .path = old }} };
    const same = try upgrade.compare(arena, io, "1.0.0", before, .{ .engine = "1.2.0", .pictures = &.{.{ .scene = scene, .path = again }} }, .{});
    try expectEqual(@as(usize, 1), same.compared.pictures);
    try expectEqual(@as(usize, 0), same.real());

    const darker = try upgrade.compare(arena, io, "1.0.0", before, .{ .engine = "1.2.0", .pictures = &.{.{ .scene = scene, .path = dark }} }, .{});
    try expectEqual(@as(usize, 1), darker.real());
    const found = darker.differences[0];
    try expectEqual(upgrade.Severity.looks, found.severity);
    try expectEqualStrings(scene, found.name);
    try expectEqualStrings(old, found.old_path);
    try expectEqualStrings(dark, found.new_path);
}

/// The open scene at the size a try draws it, as an absolute path.
fn draw(session: *ops_mod.Session, arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    const relative = try std.fmt.allocPrint(arena, ".zigame/upgrade/{s}", .{name});
    try session.ops().screenshot(.{ .path = relative, .width = upgrade.picture_size[0], .height = upgrade.picture_size[1] });
    return std.fs.path.join(arena, &.{ session.project.root, ".zigame", "upgrade", name });
}
