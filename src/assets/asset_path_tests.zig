const std = @import("std");
const asset_path = @import("asset_path.zig");

test "parseRef splits the node fragment off" {
    const whole = asset_path.parseRef("assets/x.glb");
    try std.testing.expectEqualStrings("assets/x.glb", whole.path);
    try std.testing.expect(whole.fragment == null);

    const one = asset_path.parseRef("assets/x.glb#Crate");
    try std.testing.expectEqualStrings("assets/x.glb", one.path);
    try std.testing.expectEqualStrings("Crate", one.fragment.?);

    const empty = asset_path.parseRef("assets/x.glb#");
    try std.testing.expect(empty.fragment == null);
}

test "kindOf reads the extension case-insensitively" {
    try std.testing.expectEqual(asset_path.Kind.gltf, asset_path.kindOf("assets/a.glb"));
    try std.testing.expectEqual(asset_path.Kind.gltf, asset_path.kindOf("assets/A.GLTF"));
    for ([_][]const u8{ "assets/t.png", "assets/t.jpg", "assets/T.JPEG" }) |path| {
        try std.testing.expectEqual(asset_path.Kind.picture, asset_path.kindOf(path));
    }
    try std.testing.expectEqual(asset_path.Kind.unknown, asset_path.kindOf("assets/t.webp"));
    try std.testing.expectEqual(asset_path.Kind.unknown, asset_path.kindOf("cube"));
    // Phase 22: a custom material shader and a colour grading LUT.
    try std.testing.expectEqual(asset_path.Kind.shader, asset_path.kindOf("assets/shaders/stripes.wgsl"));
    try std.testing.expectEqual(asset_path.Kind.shader, asset_path.kindOf("assets/shaders/X.WGSL"));
    try std.testing.expectEqual(asset_path.Kind.lut, asset_path.kindOf("assets/looks/warm.cube"));
    try std.testing.expect(asset_path.isAssetRef("shaders/stripes.wgsl"));
}

test "isAssetRef tells files from primitive and material names" {
    try std.testing.expect(asset_path.isAssetRef("assets/cube.glb"));
    try std.testing.expect(asset_path.isAssetRef("assets\\cube.glb"));
    try std.testing.expect(asset_path.isAssetRef("cube.glb#Node"));
    try std.testing.expect(asset_path.isAssetRef("checker.png"));
    try std.testing.expect(!asset_path.isAssetRef("cube"));
    try std.testing.expect(!asset_path.isAssetRef("#ff0000"));
    try std.testing.expect(!asset_path.isAssetRef(""));
}

test "normalize adds the assets/ prefix and forward slashes" {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    try std.testing.expectEqualStrings("assets/cube.glb", asset_path.normalize(&buffer, "cube.glb").?);
    try std.testing.expectEqualStrings("assets/cube.glb", asset_path.normalize(&buffer, "assets/cube.glb").?);
    try std.testing.expectEqualStrings("assets/models/a.glb", asset_path.normalize(&buffer, "assets\\models\\a.glb").?);
    try std.testing.expect(asset_path.normalize(&buffer, "") == null);
    var tiny: [4]u8 = undefined;
    try std.testing.expect(asset_path.normalize(&tiny, "cube.glb") == null);
}

test "escapesProject spots .. components" {
    try std.testing.expect(asset_path.escapesProject("assets/../secret.glb"));
    try std.testing.expect(asset_path.escapesProject("..\\x.glb"));
    try std.testing.expect(!asset_path.escapesProject("assets/a..b/x.glb"));
}

test "escapesProject also refuses what a join would not keep under the root" {
    // Joined under a root, each of these names a file somewhere else (or,
    // with a NUL, a shorter path than the one that was checked).
    try std.testing.expect(asset_path.escapesProject("/etc/passwd"));
    try std.testing.expect(asset_path.escapesProject("\\Windows\\win.ini"));
    try std.testing.expect(asset_path.escapesProject("\\\\server\\share\\x.png"));
    try std.testing.expect(asset_path.escapesProject("C:\\Windows\\win.ini"));
    try std.testing.expect(asset_path.escapesProject("C:x.png"));
    try std.testing.expect(asset_path.escapesProject("assets/x.png\x00/../../y"));
    try std.testing.expect(!asset_path.escapesProject("assets/textures/wood.png"));
    try std.testing.expect(!asset_path.escapesProject("./assets/x.png"));
}

test "joinUnder joins a path that stays inside the root, and refuses one that does not" {
    const allocator = std.testing.allocator;
    const inside = (try asset_path.joinUnder(allocator, "root", "assets/ui/logo.png")).?;
    defer allocator.free(inside);
    try std.testing.expect(std.mem.startsWith(u8, inside, "root"));
    try std.testing.expect(std.mem.endsWith(u8, inside, "logo.png"));
    for ([_][]const u8{ "../outside.png", "assets/../../outside.png", "..\\outside.png", "/etc/passwd", "C:\\x.png", "", "x\x00.png" }) |rel| {
        if (try asset_path.joinUnder(allocator, "root", rel)) |joined| {
            defer allocator.free(joined);
            std.debug.print("\njoinUnder kept \"{f}\" as \"{s}\"\n", .{ std.zig.fmtString(rel), joined });
            return error.TestExpectedEqual;
        }
    }
}
