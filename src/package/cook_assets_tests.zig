//! `package/cook_assets.zig`: a packaged game finds its levels and its
//! compressed pictures made.
const std = @import("std");
const cook_assets = @import("cook_assets.zig");
const cooked = @import("../assets/cooked.zig");
const dense_models = @import("../harness/dense_models.zig");
const decode = @import("../assets/decode.zig");
const mip_chain = @import("../assets/mip_chain.zig");
const png = @import("../image/png.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;

test "cook_assets: the maps a scene and a script name, each as what it is worn as" {
    const text =
        \\{"Material": {"base_color_texture": "a.png", "ramp_texture": "ramp.png", "normal_texture" : "n.png"}}
        \\zig.set(e, "Material", { metallic_roughness_texture = 'r.png', ["emissive_texture"] = "glow.png", roughness = 1 })
        \\local normal_texture = pick()   texture: "sprite.png"   normal_texture = "cut
    ;
    var names = cook_assets.MapNames{ .text = text };
    for ([_][2][]const u8{ .{ "color", "a.png" }, .{ "normal", "n.png" }, .{ "numbers", "r.png" }, .{ "color", "glow.png" } }) |wanted| {
        const found = names.next().?;
        try std.testing.expectEqualStrings(wanted[0], @tagName(found.role.?));
        try std.testing.expectEqualStrings(wanted[1], found.key);
    }
    try std.testing.expect(names.next() == null);
}

/// A project with a model that wears a picture of its own, a picture a script
/// names, and one nobody wears.
const Project = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,

    fn init(name: []const u8) !Project {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var dir = try tmp.dir.createDirPathOpen(io, name, .{});
        defer dir.close(io);
        try dir.createDirPath(io, "assets");
        try dir.createDirPath(io, "scripts");
        for (dense_models.models) |entry| {
            if (entry.family != .barrel) continue;
            const bytes = try dense_models.glb(allocator, entry, 128);
            defer allocator.free(bytes);
            try dir.writeFile(io, .{ .sub_path = "assets/barrel.glb", .data = bytes });
            break;
        }
        var rgba: [128 * 128 * 4]u8 = undefined;
        for (0..128 * 128) |index| rgba[index * 4 ..][0..4].* = .{ @intCast(index % 128), @intCast(index / 128), 90, 255 };
        const bytes = try png.encodeRgba(allocator, 128, 128, &rgba);
        defer allocator.free(bytes);
        for ([_][]const u8{ "assets/wall.png", "assets/sprite.png" }) |path| try dir.writeFile(io, .{ .sub_path = path, .data = bytes });
        try dir.writeFile(io, .{ .sub_path = "scripts/wall.lua", .data = "zig.set(wall, 'Material', { base_color_texture = \"assets/wall.png\" })\n" });
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(io, name, allocator) };
    }

    fn deinit(self: *Project) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn source() decode.Source {
        return .{ .io = io, .allocator = allocator, .prepare = .{ .levels = true, .textures = .kept } };
    }

    fn coding(self: *const Project, key: []const u8) !mip_chain.Coding {
        const absolute = try std.fs.path.join(allocator, &.{ self.root, key });
        defer allocator.free(absolute);
        var decoded = decode.decodeMap(source(), key, absolute, .{}, .color).?;
        defer decoded.deinit(allocator);
        return decoded.chain.coding;
    }
};

test "cook_assets: a packaged game's first load makes nothing, and its project's next build neither" {
    var project = try Project.init("project");
    defer project.deinit();
    // What the bundle copied: the same files.
    var game = try Project.init("game");
    defer game.deinit();

    const report = try cook_assets.cookInto(allocator, io, project.root, game.root);
    const absolute = try std.fs.path.join(allocator, &.{ game.root, "assets/barrel.glb" });
    defer allocator.free(absolute);
    var barrel = decode.decodeModel(Project.source(), "assets/barrel.glb", absolute, .{}).?;
    defer barrel.deinit(allocator);
    try std.testing.expect(!barrel.uncooked);
    try std.testing.expect(barrel.model.primitives[0].levels.len > 0);
    try std.testing.expectEqual(mip_chain.Coding.bc7, barrel.images[0].?.coding);
    try std.testing.expectEqual(mip_chain.Coding.bc7, try game.coding("assets/wall.png"));
    // The very same picture, so the same blocks: what is kept goes by content.
    try std.testing.expectEqual(mip_chain.Coding.bc7, try game.coding("assets/sprite.png"));

    // Those loads added nothing, and the project kept as much as it handed on.
    const in_game = try folderOf(game.root);
    try std.testing.expectEqual(report, in_game);
    try std.testing.expectEqual(report, try folderOf(project.root));
    try std.testing.expect(report.files >= 3 and report.bytes > 0);

    // The next build takes them from the project without writing it again.
    var second = try Project.init("second");
    defer second.deinit();
    try std.testing.expectEqual(report, try cook_assets.cookInto(allocator, io, project.root, second.root));
}

fn folderOf(root: []const u8) !cook_assets.Report {
    const path = try std.fs.path.join(allocator, &.{ root, cooked.folder });
    defer allocator.free(path);
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var report = cook_assets.Report{};
    var files = dir.iterate();
    while (try files.next(io)) |entry| {
        report.files += 1;
        report.bytes += (try dir.statFile(io, entry.name, .{})).size;
    }
    return report;
}
