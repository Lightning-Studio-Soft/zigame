//! A converted file in a real project on disk: where it lands, what its sidecar
//! says, and that the same original replaces it.
const std = @import("std");
const converted_import = @import("converted_import.zig");
const import_mod = @import("import.zig");
const import_settings = @import("import_settings.zig");
const project_mod = @import("../project/project.zig");

const testing = std.testing;
const allocator = testing.allocator;

const Host = struct {
    tmp: testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    project: project_mod.Project = undefined,

    fn init(self: *Host) !void {
        self.* = .{ .tmp = testing.tmpDir(.{}) };
        errdefer self.tmp.cleanup();
        try self.tmp.dir.createDirPath(testing.io, "art/old");
        try self.tmp.dir.createDirPath(testing.io, "game");
        self.root = self.buffer[0..try self.tmp.dir.realPath(testing.io, &self.buffer)];
        const game = try std.fs.path.join(allocator, &.{ self.root, "game" });
        defer allocator.free(game);
        self.project = try project_mod.Project.createWithOptions(allocator, game, "empty", "ConvertedTest", .{ .git = false });
    }

    fn deinit(self: *Host) void {
        self.project.deinit();
        self.tmp.cleanup();
    }

    /// `bytes` as if an original at `name` had been converted to them.
    fn place(self: *Host, name: []const u8, bytes: []const u8) !converted_import.Placed {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "the original" });
        const source = try std.fs.path.join(allocator, &.{ self.root, name });
        defer allocator.free(source);
        return converted_import.place(allocator, &self.project, .{ .source_path = source, .bytes = bytes });
    }

    fn expectHolds(self: *Host, path: []const u8, bytes: []const u8) !void {
        const have = try self.project.readFile(allocator, path, 1 << 20);
        defer allocator.free(have);
        try testing.expectEqualStrings(bytes, have);
    }
};

test "converted_import: the file takes its original's name, and its sidecar says what that was" {
    var host: Host = undefined;
    try host.init();
    defer host.deinit();
    const made = try host.place("art/Crate.fbx", "one");
    defer allocator.free(made.path);
    try testing.expectEqualStrings("assets/models/Crate.glb", made.path);
    try testing.expectEqual(converted_import.Outcome.new, made.outcome);
    const settings = import_settings.read(allocator, &host.project, made.path);
    try testing.expectEqualStrings("Crate.fbx", settings.source.text());
    try testing.expect(settings.source_id != 0);
    // The folder it came from is nobody else's business.
    const sidecar = try host.project.readFile(allocator, "assets/models/Crate.glb.import.json", 4096);
    defer allocator.free(sidecar);
    try testing.expect(std.mem.indexOf(u8, sidecar, "art") == null);
    try testing.expect(std.mem.indexOf(u8, sidecar, host.root) == null);
}

test "converted_import: the same original again replaces what it made, and keeps its settings" {
    var host: Host = undefined;
    try host.init();
    defer host.deinit();
    const first = try host.place("art/Crate.fbx", "one");
    defer allocator.free(first.path);
    var settings = import_settings.read(allocator, &host.project, first.path);
    settings.scale = 0.5;
    try import_settings.write(allocator, &host.project, first.path, settings);

    const same = try host.place("art/Crate.fbx", "one");
    defer allocator.free(same.path);
    try testing.expectEqual(converted_import.Outcome.same, same.outcome);

    const again = try host.place("art/Crate.fbx", "two");
    defer allocator.free(again.path);
    try testing.expectEqual(converted_import.Outcome.replaced, again.outcome);
    try testing.expectEqualStrings(first.path, again.path);
    try host.expectHolds(again.path, "two");
    try testing.expectEqual(settings, import_settings.read(allocator, &host.project, again.path));
    try testing.expect(!host.project.exists("assets/models/Crate_2.glb"));
}

test "converted_import: a file moved inside the project is still the one replaced" {
    var host: Host = undefined;
    try host.init();
    defer host.deinit();
    const first = try host.place("art/Crate.fbx", "one");
    defer allocator.free(first.path);
    const settings = import_settings.read(allocator, &host.project, first.path);
    try host.project.writeFile("assets/props/box.glb", "one");
    try import_settings.write(allocator, &host.project, "assets/props/box.glb", settings);
    try host.tmp.dir.deleteFile(testing.io, "game/assets/models/Crate.glb");
    try host.tmp.dir.deleteFile(testing.io, "game/assets/models/Crate.glb.import.json");

    const again = try host.place("art/Crate.fbx", "two");
    defer allocator.free(again.path);
    try testing.expectEqualStrings("assets/props/box.glb", again.path);
    try host.expectHolds("assets/props/box.glb", "two");
}

test "converted_import: another original of the same name replaces nothing" {
    var host: Host = undefined;
    try host.init();
    defer host.deinit();
    const first = try host.place("art/Crate.fbx", "one");
    defer allocator.free(first.path);
    const other = try host.place("art/old/Crate.fbx", "two");
    defer allocator.free(other.path);
    try testing.expectEqual(converted_import.Outcome.new, other.outcome);
    try testing.expectEqualStrings("assets/models/Crate_2.glb", other.path);
    try host.expectHolds(first.path, "one");
}

test "converted_import: a file the person put there by hand is never written over" {
    var host: Host = undefined;
    try host.init();
    defer host.deinit();
    try host.project.writeFile("assets/models/Crate.glb", "mine");
    const made = try host.place("art/Crate.fbx", "one");
    defer allocator.free(made.path);
    try testing.expectEqualStrings("assets/models/Crate_2.glb", made.path);
    try host.expectHolds("assets/models/Crate.glb", "mine");
}

test "converted_import: a source the sidecar can't mean is refused in words" {
    for ([_]struct { json: []const u8, says: []const u8 }{
        .{ .json = "{\"source\": \"../crate.fbx\"}", .says = "file name" },
        .{ .json = "{\"source\": 4}", .says = "file name" },
        .{ .json = "{\"source_id\": \"12\"}", .says = "16" },
        .{ .json = "{\"source_id\": \"zzzzzzzzzzzzzzzz\"}", .says = "16" },
    }) |case| {
        var diag = import_settings.Diag{};
        try testing.expectError(error.InvalidField, import_settings.parse(allocator, case.json, &diag));
        testing.expect(std.mem.indexOf(u8, diag.message(), case.says) != null) catch |err| {
            std.debug.print("{s}: {s}\n", .{ case.json, diag.message() });
            return err;
        };
    }
    // A name no file system should have given us is kept readable.
    try testing.expectEqualStrings("cr_te.fbx", import_settings.SourceName.of("cr\xffte.fbx").text());
    try testing.expect(import_settings.SourceName.of(&@as([400]u8, @splat('a'))).text().len <= import_settings.max_source_name);
}
