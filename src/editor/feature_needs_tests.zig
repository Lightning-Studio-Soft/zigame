//! What the sheet "What zigame can do" says of the things a feature needs, over a
//! session whose Blender and Tripo key are sandbox files.
const std = @import("std");
const features = @import("../project/features.zig");
const feature_needs = @import("feature_needs.zig");
const ops = @import("../ops/ops.zig");
const discover = @import("../blender/discover.zig");
const tripo_key = @import("../tripo/key.zig");
const blocking_io = @import("../util/blocking_io.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Known = feature_needs.Known;

test "feature_needs: Blender and Tripo are there once their files are, and nothing else is claimed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops.Project.createWithOptions(allocator, root, "sandbox3d", "Needs", .{ .git = false });
    project.deinit();
    const session = try ops.Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();

    const key_file = try std.fs.path.join(allocator, &.{ buffer[0..length], "tripo.json" });
    defer allocator.free(key_file);
    const blender = try std.fs.path.join(allocator, &.{ buffer[0..length], discover.candidate_names[0] });
    defer allocator.free(blender);
    session.tripo_host.key_file = key_file;
    session.blender_host.env = .{ .explicit = blender };

    var known: Known = .{};
    try expectEqual(.unknown, known.of(.blender));
    known.look(session);
    try expectEqual(.missing, known.of(.blender));
    try expectEqual(.missing, known.of(.tripo));
    // What no test named a sandbox for is not looked at, and not claimed.
    try expectEqual(.unknown, known.of(.certificate));
    try expectEqual(.unknown, known.of(.itch));
    try expect(!known.enough(features.find("tripo").?));
    try expect(known.enough(features.find("signing").?));

    try tmp.dir.writeFile(io, .{ .sub_path = std.fs.path.basename(blender), .data = "" });
    try tripo_key.save(allocator, io, key_file, "tsk_0123456789abcdef0123456789abcdef");
    known.look(session);
    try expectEqual(.there, known.of(.blender));
    try expectEqual(.there, known.of(.tripo));
    try expect(known.enough(features.find("tripo").?));

    // What the agent offered here, and what was said to it, is in the design.
    try expectEqual(0, known.offered.count());
    try session.project.writeFile("DESIGN.md", "# Needs\n\n## Decisions\n\n- Tripo: no\n");
    known.look(session);
    try expect(known.askedAbout(features.find("tripo").?));
    try expect(!known.askedAbout(features.find("blender").?));
}

test "feature_needs: the agent's two are the chat's to say, and every line says it plainly" {
    var known: Known = .{};
    known.setAgent(true, false);
    try expectEqual(.there, known.of(.agent));
    try expectEqual(.missing, known.of(.claude_code));
    const with_claude = for (features.all) |*feature| {
        if (std.mem.indexOfScalar(features.Need, feature.needs, .claude_code) != null) break feature;
    } else return error.NothingNeedsClaudeCode;
    try expect(!known.enough(with_claude));
    // ffmpeg is a help, never a need.
    known.states.set(.ffmpeg, .missing);
    known.setAgent(true, true);
    try expect(known.enough(features.find("record").?));
    try expect(known.enough(with_claude));

    for (std.enums.values(features.Need)) |need| {
        for (std.enums.values(feature_needs.State)) |state| {
            const line = feature_needs.says(need, state);
            try expect(line.len > 0 and line.len <= 90);
            // What costs money says whose account it is, and never asks for it.
            if (need == .tripo and state != .there) try expect(std.mem.indexOf(u8, line, "own") != null and std.mem.indexOf(u8, line, "costs credits") != null);
        }
    }
}
