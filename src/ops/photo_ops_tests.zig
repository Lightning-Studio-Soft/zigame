//! `zigame.photo` in a session where nothing draws (`photo_ops.zig`), as in
//! `zigame-server`. What a photo shows is `gpu/player_photo_tests.zig`'s.
const std = @import("std");
const components = @import("../components/mod.zig");
const Project = @import("../project/project.zig").Project;
const Session = @import("ops.zig").Session;

const testing = std.testing;

test "player photo: where nothing draws, the script is told so in words" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    const root = try std.fs.path.join(testing.allocator, &.{ buffer[0..len], "server" });
    defer testing.allocator.free(root);
    var project = try Project.createWithOptions(testing.allocator, root, "empty", "Server", .{ .git = false });
    project.deinit();
    const session = try Session.open(testing.allocator, testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    try testing.expectEqual(null, session.renderer);
    try testing.expectEqual(null, session.photos.camera);

    try tmp.dir.createDirPath(testing.io, "server/scripts");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "server/scripts/photo.lua", .data =
        \\function on_start(self)
        \\  zigame.on("photo_ready", function() error("there is no picture") end)
        \\  zigame.on("photo", function(p)
        \\    assert(p.error:find("There is nothing here to take the photo with", 1, true), p.error)
        \\    self:set_position(7, 0)
        \\  end)
        \\  assert(zigame.photo.take({width=64, height=64}))
        \\end
    });
    const actor = try session.ops().spawn(.{ .name = "Camera", .components_json =
        \\{"Transform":{},"Script":{"path":"scripts/photo.lua"}}
    });
    try session.ops().setPlayState(.playing);
    try session.ops().step(3);
    for (session.script_errors.items) |failure| std.debug.print("{s}\n", .{failure.message});
    try testing.expectEqual(0, session.script_errors.items.len);
    try testing.expectEqual(7, session.world.getComponent(actor, components.Transform).?.position[0]);
}
