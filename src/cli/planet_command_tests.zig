//! `zigame planet <dir> dig` on a real Session: an edit that is saved says where, and one
//! that could not be saved says why and exits 1, in words and as JSON.
const std = @import("std");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const planet_command = @import("planet_command.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "zigame planet dig: an edit that could not be saved says why and exits 1" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    const cave = try session.ops().spawn(.{ .name = "Cave", .components_json = "{\"Transform\":{},\"TerrainVolume\":{\"size\":[16,16,16],\"resolution\":8,\"detail\":1}}" });
    const request = api.EditPlanetRequest{ .entity = cave, .op = .dig, .center = .{ 0, 0, 0 }, .radius = 1 };
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try expectEqual(planet_command.exit_ok, try planet_command.edit(session.ops(), request, false, &output.writer));
    try expect(std.mem.indexOf(u8, output.written(), "1 edit(s) in assets/cave.edits.json (saved)") != null);

    // Something that is no log of edits is there now.
    try session.project.writeFile("assets/cave.edits.json", "{\"version\":2,\"edits\":[]}");
    for ([_]bool{ false, true }) |json| {
        output.clearRetainingCapacity();
        try expectEqual(planet_command.exit_failure, try planet_command.edit(session.ops(), request, json, &output.writer));
        try expect(std.mem.indexOf(u8, output.written(), "assets/cave.edits.json is no edit log, and was left as it is") != null);
    }
}
