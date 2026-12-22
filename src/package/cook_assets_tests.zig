//! `package/cook_assets.zig`: a packaged game finds its levels and its
//! compressed pictures made.
const std = @import("std");
const cook_assets = @import("cook_assets.zig");
const cooked = @import("../assets/cooked.zig");
const dense_models = @import("../harness/dense_models.zig");
const decode = @import("../assets/decode.zig");
const texture_cook = @import("../assets/texture_cook.zig");
const mip_chain = @import("../assets/mip_chain.zig");
const png = @import("../image/png.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;

test "cook_assets: the maps a scene and a script name, each as what it is worn as" {
    const text =
        \\{"Material": {"base_color_texture": "a.png", "ramp_texture": "ramp.png", "normal_texture" : "n.png", "detail_normal_texture": "grit.png", "height_texture": "h.png"}}
        \\zig.set(e, "Material", { metallic_roughness_texture = 'r.png', ["emissive_texture"] = "glow.png", roughness = 1 })
        \\local normal_texture = pick()   texture: "sprite.png"   normal_texture = "cut
    ;
    var names = cook_assets.MapNames{ .text = text };
    for ([_][2][]const u8{ .{ "color", "a.png" }, .{ "normal", "n.png" }, .{ "detail", "grit.png" }, .{ "single", "h.png" }, .{ "numbers", "r.png" }, .{ "color", "glow.png" } }) |wanted| {
        const found = names.next().?;
        try std.testing.expectEqualStrings(wanted[0], @tagName(found.role.?));
        try std.testing.expectEqualStrings(wanted[1], found.key);
    }
    try std.testing.expect(names.next() == null);
}

test "cook_assets: an occlusion packed with the roughness is made once, one of its own by itself" {
    const text =
        \\{"Material": {"occlusion_texture": "orm.png", "metallic_roughness_texture": "orm.png"}}
        \\{"Material": {"metallic_roughness_texture": "r.png", "occlusion_texture": "orm.png"}}
        \\{"Material": {"occlusion_texture": "o.png"}}
    ;
    var names = cook_assets.MapNames{ .text = text };
    var alone: usize = 0;
    while (names.next()) |found| {
        if (found.role != .single) continue;
        const first = names.at < std.mem.indexOfScalar(u8, text, '\n').?;
        try std.testing.expectEqual(first, names.isRoughness(found.key));
        alone += @intFromBool(!first);
    }
    try std.testing.expectEqual(@as(usize, 2), alone);
}

test "cook_assets: a normal map that gives a surface its depth is made into heights too" {
    const text =
        \\{"Material": {"normal_texture": "a.png", "depth": 0.04}}
        \\{"Material": {"depth_cut": true, "normal_texture": "b.png"}}
        \\{"Material": {"depth": 0.1, "height_texture": "h.png", "normal_texture": "c.png"}}
        \\zig.set(e, "Material", { depth = 0.1, normal_texture = "d.png" })
    ;
    var names = cook_assets.MapNames{ .text = text };
    var made: [4]bool = undefined;
    var count: usize = 0;
    while (names.next()) |found| {
        if (found.role != .normal) continue;
        made[count] = names.makesHeights();
        count += 1;
    }
    try std.testing.expectEqualSlices(bool, &.{ true, false, false, true }, made[0..count]);

    var project = try Project.init("project");
    defer project.deinit();
    var game = try Project.init("game");
    defer game.deinit();
    for ([_]Project{ project, game }) |one| {
        try one.write("scripts/floor.lua", "zig.set(floor, 'Material', { normal_texture = \"assets/bumps.png\", depth = 0.05 })\n");
        try one.writeBumps();
    }
    _ = try cook_assets.cookInto(allocator, io, project.root, game.root);
    try std.testing.expectEqual(mip_chain.Coding.bc4, try game.codingAs("assets/bumps.png", .relief));
    try std.testing.expectEqual(mip_chain.Coding.bc5, try game.codingAs("assets/bumps.png", .normal));
}

test "cook_assets: once something in a game is worn, a normal map in any file is made into heights, and its mask is made" {
    var project = try Project.init("project");
    defer project.deinit();
    var game = try Project.init("game");
    defer game.deinit();
    for ([_]Project{ project, game }) |one| {
        try one.writeBumps();
        try one.write("assets/wall.prefab.json", "{\"Material\": {\"normal_texture\": \"assets/bumps.png\"}}");
    }
    _ = try cook_assets.cookInto(allocator, io, project.root, game.root);
    try std.testing.expectEqual(mip_chain.Coding.bc5, try game.codingAs("assets/bumps.png", .normal));
    try std.testing.expectEqual(mip_chain.Coding.rgba8, try game.codingAs("assets/bumps.png", .relief));
    try std.testing.expectEqual(mip_chain.Coding.rgba8, try game.codingAs("assets/sprite.png", .numbers));

    for ([_]Project{ project, game }) |one| {
        try one.write("assets/street.prefab.json", "{\"SurfaceWear\": {\"dirt\": 0.5, \"mask_texture\": \"assets/sprite.png\"}}");
    }
    _ = try cook_assets.cookInto(allocator, io, project.root, game.root);
    try std.testing.expectEqual(mip_chain.Coding.bc4, try game.codingAs("assets/bumps.png", .relief));
    try std.testing.expectEqual(mip_chain.Coding.bc7, try game.codingAs("assets/sprite.png", .numbers));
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
        for ([_][]const u8{ "assets/wall.png", "assets/sprite.png" }) |path| {
            try dir.writeFile(io, .{ .sub_path = path, .data = bytes });
            // Older than a file that may still be written, as a project's are.
            const file = try dir.openFile(io, path, .{ .mode = .read_write });
            defer file.close(io);
            try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = std.Io.Timestamp.now(io, .real).nanoseconds - std.time.ns_per_hour } } });
        }
        try dir.writeFile(io, .{ .sub_path = "scripts/wall.lua", .data = "zig.set(wall, 'Material', { base_color_texture = \"assets/wall.png\" })\n" });
        return .{ .tmp = tmp, .root = try tmp.dir.realPathFileAlloc(io, name, allocator) };
    }

    fn deinit(self: *Project) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn write(self: *const Project, path: []const u8, data: []const u8) !void {
        var dir = try std.Io.Dir.cwd().openDir(io, self.root, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    /// `assets/bumps.png`, a normal map of four ridges.
    fn writeBumps(self: *const Project) !void {
        var rgba: [128 * 128 * 4]u8 = undefined;
        for (0..128 * 128) |index| {
            const lean = 0.3 * @sin(@as(f32, @floatFromInt(index % 128)) * std.math.tau / 32.0);
            const long = @sqrt(lean * lean + 1);
            for (rgba[index * 4 ..][0..3], [_]f32{ lean / long, 0, 1 / long }) |*byte, value| byte.* = @intFromFloat(@round((value + 1) * 127.5));
            rgba[index * 4 + 3] = 255;
        }
        const bytes = try png.encodeRgba(allocator, 128, 128, &rgba);
        defer allocator.free(bytes);
        try self.write("assets/bumps.png", bytes);
    }

    /// How a packaged game loads.
    fn source() decode.Source {
        return .{ .io = io, .allocator = allocator, .prepare = .{ .levels = true, .textures = .kept, .read_only = true } };
    }

    fn coding(self: *const Project, key: []const u8) !mip_chain.Coding {
        return self.codingAs(key, .color);
    }

    fn codingAs(self: *const Project, key: []const u8, role: texture_cook.Role) !mip_chain.Coding {
        const absolute = try std.fs.path.join(allocator, &.{ self.root, key });
        defer allocator.free(absolute);
        var decoded = decode.decodeMap(source(), key, absolute, .{}, role).?;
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
