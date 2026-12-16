const std = @import("std");
const verify = @import("verify.zig");
const install = @import("install.zig");
const content_hash = @import("content_hash.zig");
const entries = @import("entries.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;
const io = std.testing.io;

const kit_files = [_]content_hash.File{
    .{ .path = "package.json", .contents = "{\"name\":\"kit\",\"version\":\"1.0.0\",\"description\":\"A kit.\"}" },
    .{ .path = "scripts/spin.lua", .contents = "function on_update(self, dt) end\n" },
    .{ .path = "prefabs/crate.json", .contents = "{\"zigame_scene\":1,\"entities\":[]}" },
};

fn manifestValue(arena: std.mem.Allocator, list: []const entries.Entry) !std.json.Value {
    const text = try entries.render(arena, list);
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
}

test "a package whose files match reads ok; an edit, a missing folder, a wrong name and an unrecorded folder do not" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const hash = try install.layDown(allocator, io, root, "kit", .{ .files = &kit_files });
    const recorded = [_]entries.Entry{
        .{ .name = "kit", .url = "zigame:kit", .rev = "0.1.0", .hash = &hash },
        .{ .name = "gone", .url = "zigame:gone", .rev = "0.1.0", .hash = &hash },
    };
    const value = try manifestValue(arena, &recorded);

    {
        var report = try verify.inspect(allocator, io, root, value);
        defer report.deinit();
        try expectEqual(@as(usize, 2), report.packages.len);
        const kit = report.find("kit").?;
        try expectEqual(verify.State.ok, kit.state);
        try expectEqualStrings("1.0.0", kit.version);
        try expectEqualStrings("A kit.", kit.description);
        try expectEqual(@as(usize, 1), kit.scripts.len);
        try expectEqualStrings("packages/kit/scripts/spin.lua", kit.scripts[0]);
        try expectEqualStrings("packages/kit/prefabs/crate.json", kit.prefabs[0]);
        const gone = report.find("gone").?;
        try expectEqual(verify.State.missing, gone.state);
        try expect(std.mem.indexOf(u8, gone.problem, "zigame packages update gone") != null);
        try expect(report.hasErrors());
    }

    // One byte of one script: modified, and the words say what to do instead.
    try tmp.dir.writeFile(io, .{ .sub_path = "packages/kit/scripts/spin.lua", .data = "function on_update(self, dt) print(1) end\n" });
    // A folder nobody recorded, and one whose package.json names another package.
    _ = try install.layDown(allocator, io, root, "stray", .{ .files = &.{.{ .path = "package.json", .contents = "{\"name\":\"stray\",\"version\":\"1\",\"description\":\"\"}" }} });
    _ = try install.layDown(allocator, io, root, "liar", .{ .files = &.{.{ .path = "package.json", .contents = "{\"name\":\"other\",\"version\":\"1\",\"description\":\"\"}" }} });
    {
        var report = try verify.inspect(allocator, io, root, value);
        defer report.deinit();
        const kit = report.find("kit").?;
        try expectEqual(verify.State.modified, kit.state);
        try expect(std.mem.indexOf(u8, kit.problem, "Script fields") != null);
        try expect(!std.mem.eql(u8, kit.actual_hash, &hash));
        try expectEqual(verify.State.unrecorded, report.find("stray").?.state);
        try expect(!verify.State.unrecorded.isError());
        try expectEqual(verify.State.invalid, report.find("liar").?.state);
        // Recorded first, in project.json's order (written sorted); then the
        // strays by name.
        try expectEqualStrings("gone", report.packages[0].name);
        try expectEqualStrings("kit", report.packages[1].name);
        try expectEqualStrings("liar", report.packages[2].name);
        try expectEqualStrings("stray", report.packages[3].name);
    }
}

test "a project with no packages has nothing to report" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var report = try verify.inspect(allocator, io, root, null);
    defer report.deinit();
    try expectEqual(@as(usize, 0), report.packages.len);
    try expect(!report.hasErrors());
}
