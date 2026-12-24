//! `zigame check` on what pictures cost (`texture_check.zig`), through the real
//! `validateProject`: each finding names the picture, who shows it and what to
//! do about it, once, and a picture as large as it is seen raises nothing.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const png = @import("../image/png.zig");
const texture_check = @import("texture_check.zig");

const Diagnostic = validate.Diagnostic;
const Project = project_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A project whose one scene is a camera and what a test puts beside it.
const Folder = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    project: Project,
    registry: registry_mod.ComponentRegistry,

    fn init(self: *Folder) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const base = buffer[0..try self.tmp.dir.realPath(std.testing.io, &buffer)];
        self.root = try std.fs.path.join(allocator, &.{ base, "proj" });
        errdefer allocator.free(self.root);
        self.project = try Project.createWithOptions(allocator, self.root, "empty", "Check", .{ .git = false });
        errdefer self.project.deinit();
        self.registry = .init(allocator);
        errdefer self.registry.deinit();
        try components.registerBuiltins(&self.registry);
    }

    fn deinit(self: *Folder) void {
        self.registry.deinit();
        self.project.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn scene(self: *Folder, entities: []const u8) !void {
        const text = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\": 1, \"entities\": [{{\"id\": 0, \"name\": \"Camera\", \"components\": {{\"Transform\": {{}}, \"Camera\": {{}}}}}}, {s}]}}", .{entities});
        defer allocator.free(text);
        try self.project.writeFile("scenes/main.json", text);
    }

    /// A PNG that says it has this size, and holds no texel: a check reads no
    /// more of a map than that.
    fn map(self: *Folder, name: []const u8, width: u32, height: u32) !void {
        try self.project.writeFile(name, &hollow(width, height, 8));
    }

    /// A PNG all of one color.
    fn plain(self: *Folder, name: []const u8, side: u32, color: [3]u8) !void {
        const rgba = try allocator.alloc(u8, side * side * 4);
        defer allocator.free(rgba);
        for (0..side * side) |texel| rgba[texel * 4 ..][0..4].* = .{ color[0], color[1], color[2], 255 };
        const bytes = try png.encodeRgba(allocator, side, side, rgba);
        defer allocator.free(bytes);
        try self.project.writeFile(name, bytes);
    }

    fn check(self: *Folder) ![]Diagnostic {
        return validate.validateProject(allocator, &self.project, &self.registry);
    }

    /// How many findings of a check hold `fragment`, each of them a warning.
    fn count(self: *Folder, fragment: []const u8) !usize {
        const found = try self.check();
        defer validate.freeDiagnostics(allocator, found);
        return mentions(found, fragment);
    }
};

fn mentions(found: []const Diagnostic, fragment: []const u8) usize {
    var times: usize = 0;
    for (found) |one| {
        if (std.mem.indexOf(u8, one.message, fragment) == null) continue;
        std.debug.assert(one.severity == .warn);
        times += 1;
    }
    return times;
}

/// The one finding that holds `fragment`.
fn only(found: []const Diagnostic, fragment: []const u8) !*const Diagnostic {
    var out: ?*const Diagnostic = null;
    for (found) |*one| {
        if (std.mem.indexOf(u8, one.message, fragment) == null) continue;
        if (out != null) return error.SaidTwice;
        out = one;
    }
    return out orelse {
        for (found) |*one| std.debug.print("{t} {s}: {s}\n", .{ one.severity, one.path orelse "-", one.message });
        return error.NotSaid;
    };
}

/// A PNG's signature, header, an empty body and its end.
fn hollow(width: u32, height: u32, depth: u8) [57]u8 {
    var out: [57]u8 = undefined;
    out[0..8].* = png.signature;
    std.mem.writeInt(u32, out[8..12], 13, .big);
    out[12..16].* = "IHDR".*;
    std.mem.writeInt(u32, out[16..20], width, .big);
    std.mem.writeInt(u32, out[20..24], height, .big);
    out[24..29].* = .{ depth, 6, 0, 0, 0 };
    std.mem.writeInt(u32, out[29..33], std.hash.Crc32.hash(out[12..29]), .big);
    for ([_][4]u8{ "IDAT".*, "IEND".* }, [_]usize{ 33, 45 }) |kind, at| {
        std.mem.writeInt(u32, out[at..][0..4], 0, .big);
        out[at + 4 ..][0..4].* = kind;
        std.mem.writeInt(u32, out[at + 8 ..][0..4], std.hash.Crc32.hash(&kind), .big);
    }
    return out;
}

const too_large = "is more than is ever seen of it";
const dice =
    \\{"id": 1, "name": "Dice", "components": {"Transform": {"scale": [0.2, 0.2, 0.2]}, "MeshRenderer": {"mesh": "cube"}, "Material": {"normal_texture": "assets/dice_n.png"}}}
;

test "texture check: a picture far larger than anything shows is named, with who shows it the largest and the size that does" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.deinit();
    try folder.map("assets/dice_n.png", 4096, 4096);
    try folder.scene(dice ++
        \\, {"id": 2, "name": "Tiny", "components": {"Transform": {"scale": [0.05, 0.05, 0.05]}, "MeshRenderer": {"mesh": "sphere"}, "Material": {"normal_texture": "assets/dice_n.png"}}}
    );
    const found = try folder.check();
    defer validate.freeDiagnostics(allocator, found);
    const said = try only(found, too_large);
    try expectEqual(.warn, said.severity);
    try std.testing.expectEqualStrings("assets/dice_n.png", said.path.?);
    // 0.2 m of a cube show all of it: 20480 texels to a metre, five times as
    // many as a screen half a metre away.
    try std.testing.expectEqualStrings("4096x4096 is more than is ever seen of it: \"Dice\" (id 1) in scenes/main.json shows it the largest, 20480 of its texels to a metre, and a 4K screen shows 3741 of what is half a metre away. At 1024x1024 it looks the same and takes 1.4 MB instead of 22.4 MB", said.message);
    // The size it names is one that is right.
    try folder.map("assets/dice_n.png", 1024, 1024);
    try expectEqual(@as(usize, 0), try folder.count(too_large));
}

test "texture check: a picture is judged by whatever shows it the largest, in any scene or prefab" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.deinit();
    try folder.map("assets/dice_n.png", 4096, 4096);
    const Case = struct { more: []const u8, large: bool };
    for ([_]Case{
        // A wall of 3 m with the same picture once over it.
        .{ .more = ", {\"id\": 2, \"name\": \"Wall\", \"components\": {\"Transform\": {\"scale\": [3, 3, 3]}, \"MeshRenderer\": {\"mesh\": \"cube\"}, \"Material\": {\"normal_texture\": \"assets/dice_n.png\"}}}", .large = false },
        // The same wall with it thirty times over: 40960 texels to a metre.
        .{ .more = ", {\"id\": 2, \"name\": \"Wall\", \"components\": {\"Transform\": {\"scale\": [3, 3, 3]}, \"MeshRenderer\": {\"mesh\": \"cube\"}, \"Material\": {\"normal_texture\": \"assets/dice_n.png\", \"uv_scale\": [30, 30]}}}", .large = true },
        // Small, and under something that makes it large.
        .{ .more = ", {\"id\": 2, \"name\": \"Hall\", \"components\": {\"Transform\": {\"scale\": [15, 15, 15]}}}, {\"id\": 3, \"name\": \"Pillar\", \"parent\": 2, \"components\": {\"Transform\": {\"scale\": [0.2, 0.2, 0.2]}, \"MeshRenderer\": {\"mesh\": \"cube\"}, \"Material\": {\"normal_texture\": \"assets/dice_n.png\"}}}", .large = false },
        // Laid in metres, a picture to a metre, however small the thing is.
        .{ .more = ", {\"id\": 2, \"name\": \"Pebble\", \"components\": {\"Transform\": {\"scale\": [0.1, 0.1, 0.1]}, \"MeshRenderer\": {\"mesh\": \"cube\"}, \"Material\": {\"normal_texture\": \"assets/dice_n.png\", \"mapping\": \"world\"}}}", .large = false },
        // On the ground: nobody knows how large.
        .{ .more = ", {\"id\": 2, \"name\": \"Hills\", \"components\": {\"Transform\": {}, \"Terrain\": {}, \"Material\": {\"normal_texture\": \"assets/dice_n.png\"}}}", .large = false },
        // On a sprite.
        .{ .more = ", {\"id\": 2, \"name\": \"Card\", \"components\": {\"Transform\": {}, \"Sprite\": {\"texture\": \"assets/dice_n.png\"}}}", .large = false },
    }, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        const entities = try std.mem.concat(allocator, u8, &.{ dice, case.more });
        defer allocator.free(entities);
        try folder.scene(entities);
        try expectEqual(@as(usize, if (case.large) 1 else 0), try folder.count(too_large));
    }
    // In another scene, and in a prefab no scene has.
    try folder.scene(dice);
    try expectEqual(@as(usize, 1), try folder.count(too_large));
    const wall = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"Wall\", \"parent\": null, \"components\": {\"Transform\": {\"scale\": [3, 3, 3]}, \"MeshRenderer\": {\"mesh\": \"cube\"}, \"Material\": {\"normal_texture\": \"assets/dice_n.png\"}}}]}";
    for ([_][]const u8{ "scenes/hall.json", "prefabs/wall.json" }) |name| {
        try folder.project.writeFile(name, wall);
        try expectEqual(@as(usize, 0), try folder.count(too_large));
        try folder.project.writeFile(name, "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"Nothing\", \"parent\": null, \"components\": {}}]}");
        try expectEqual(@as(usize, 1), try folder.count(too_large));
    }
}

test "texture check: a prefab alone is spoken of by its own name" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.deinit();
    try folder.map("assets/coin_n.png", 4096, 4096);
    try folder.scene("{\"id\": 1, \"name\": \"Nothing\", \"components\": {}}");
    try folder.project.writeFile("prefabs/coin.json", "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"Coin\", \"parent\": null, \"components\": {\"Transform\": {\"scale\": [0.1, 0.1, 0.1]}, \"MeshRenderer\": {\"mesh\": \"cylinder\"}, \"Material\": {\"normal_texture\": \"assets/coin_n.png\"}}}]}");
    try expectEqual(@as(usize, 1), try folder.count("\"Coin\" (id 0) in prefabs/coin.json shows it the largest"));
}

test "texture check: a picture that a script, a screen or the manifest names may be shown at any size" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.deinit();
    try folder.map("assets/dice_n.png", 4096, 4096);
    try folder.scene(dice);
    const Case = struct { file: []const u8, text: []const u8, large: bool };
    for ([_]Case{
        .{ .file = "scripts/zoom.lua", .text = "local shown = \"assets/dice_n.png\"\n", .large = false },
        .{ .file = "scripts/zoom.lua", .text = "local shown = 'assets/' .. 'dice_n' .. '.png'\n", .large = false },
        // A script may lie in any folder.
        .{ .file = "levels/one/zoom.lua", .text = "local shown = \"assets/dice_n.png\"\n", .large = false },
        // A name that only holds it, and one that is no file's.
        .{ .file = "scripts/zoom.lua", .text = "local shown = \"assets/big_dice_n.png\"\nlocal dice_n = 1\n", .large = true },
        .{ .file = "ui/shop.json", .text = "{\"image\": \"assets/dice_n.png\"}", .large = false },
        // A screen's own words are no file's name.
        .{ .file = "ui/shop.json", .text = "{\"dice_n\": \"dice_n\"}", .large = true },
    }, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        try folder.project.writeFile(case.file, case.text);
        try expectEqual(@as(usize, if (case.large) 1 else 0), try folder.count(too_large));
        try folder.project.writeFile(case.file, if (std.mem.endsWith(u8, case.file, ".json")) "{}" else "");
    }
    try expectEqual(@as(usize, 1), try folder.count(too_large));
}

test "texture check: a model's pictures are judged by what draws it, each by its own name" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.deinit();
    // A square of 10 cm that shows all of two pictures: one in the file, one
    // beside it.
    var body: [8 * 12 + 4 * 8 + 57]u8 = undefined;
    const corners = [4][3]f32{ .{ 0, 0, 0 }, .{ 0.1, 0, 0 }, .{ 0.1, 0.1, 0 }, .{ 0, 0.1, 0 } };
    const layout = [4][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } };
    for (corners, 0..) |corner, index| for (corner, 0..) |value, axis| std.mem.writeInt(u32, body[index * 12 + axis * 4 ..][0..4], @bitCast(value), .little);
    for (layout, 0..) |corner, index| for (corner, 0..) |value, axis| std.mem.writeInt(u32, body[48 + index * 8 + axis * 4 ..][0..4], @bitCast(value), .little);
    for ([_]u16{ 0, 1, 2, 0, 2, 3 }, 0..) |value, index| std.mem.writeInt(u16, body[80 + index * 2 ..][0..2], value, .little);
    body[92..][0..57].* = hollow(4096, 4096, 8);
    const json =
        \\{"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0]}],"nodes":[{"mesh":0,"name":"Label"}],
        \\"buffers":[{"byteLength":149}],
        \\"bufferViews":[{"buffer":0,"byteLength":48},{"buffer":0,"byteOffset":48,"byteLength":32},{"buffer":0,"byteOffset":80,"byteLength":12},{"buffer":0,"byteOffset":92,"byteLength":57}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3","min":[0,0,0],"max":[0.1,0.1,0]},{"bufferView":1,"componentType":5126,"count":4,"type":"VEC2"},{"bufferView":2,"componentType":5123,"count":6,"type":"SCALAR"}],
        \\"images":[{"bufferView":3,"mimeType":"image/png","name":"grooves"},{"uri":"label_ao.png"}],
        \\"textures":[{"source":0},{"source":1}],
        \\"materials":[{"normalTexture":{"index":0},"occlusionTexture":{"index":1}}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0,"TEXCOORD_0":1},"indices":2,"material":0}]}]}
    ;
    const glb = try gltf.encodeGlb(allocator, json, body[0..149]);
    defer allocator.free(glb);
    try folder.project.writeFile("assets/label.glb", glb);
    try folder.map("assets/label_ao.png", 4096, 4096);
    const one = "{\"id\": 1, \"name\": \"Bottle\", \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"assets/label.glb\"}}}";
    try folder.scene(one);
    {
        const found = try folder.check();
        defer validate.freeDiagnostics(allocator, found);
        // Ten times over a metre, which is told to a quarter of a level: an
        // eighth of each side does.
        const inside = try only(found, "its picture \"grooves\" 4096x4096 is more");
        try std.testing.expectEqualStrings("assets/label.glb", inside.path.?);
        try expect(std.mem.indexOf(u8, inside.message, "\"Bottle\" (id 1) in scenes/main.json shows it the largest, 38968 of its texels to a metre") != null);
        try expect(std.mem.indexOf(u8, inside.message, "At 512x512 it looks the same and takes 0.3 MB instead of 22.4 MB") != null);
        var beside: usize = 0;
        for (found) |*said| {
            if (!std.mem.eql(u8, said.path orelse "", "assets/label_ao.png")) continue;
            beside += 1;
            // An occlusion map takes half as much.
            try expect(std.mem.indexOf(u8, said.message, "At 512x512 it looks the same and takes 0.2 MB instead of 11.2 MB") != null);
        }
        try expectEqual(@as(usize, 1), beside);
    }
    // The same model four metres high.
    try folder.scene(one ++ ", {\"id\": 2, \"name\": \"Poster\", \"components\": {\"Transform\": {\"scale\": [40, 40, 40]}, \"MeshRenderer\": {\"mesh\": \"assets/label.glb\"}}}");
    try expectEqual(@as(usize, 0), try folder.count(too_large));
}

test "texture check: a picture worn without its smaller sizes is named, and a crisp one is not" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.deinit();
    try folder.map("assets/wall_n.png", 1024, 1024);
    try folder.scene("{\"id\": 1, \"name\": \"Wall\", \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"cube\"}, \"Material\": {\"normal_texture\": \"assets/wall_n.png\"}}}");
    try expectEqual(@as(usize, 0), try folder.count("smaller sizes"));
    try folder.project.writeFile("assets/wall_n.png.import.json", "{\"mipmaps\": false}");
    const found = try folder.check();
    defer validate.freeDiagnostics(allocator, found);
    const said = try only(found, "smaller sizes");
    try std.testing.expectEqualStrings("assets/wall_n.png.import.json", said.path.?);
    try expect(std.mem.indexOf(u8, said.message, "\"mipmaps\": false on a picture that a mesh wears (\"Wall\" (id 1) in scenes/main.json)") != null);
    try expect(std.mem.indexOf(u8, said.message, "all 1.0 MB of it") != null);
    try folder.project.writeFile("assets/wall_n.png.import.json", "{\"mipmaps\": false, \"filter\": \"nearest\"}");
    try expectEqual(@as(usize, 0), try folder.count("smaller sizes"));
}

test "texture check: numbers read as colors are named, and colors read as numbers" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.deinit();
    try folder.map("assets/wall_n.png", 256, 256);
    try folder.plain("assets/wall.png", 8, .{ 120, 90, 60 });
    try folder.scene("{\"id\": 1, \"name\": \"Wall\", \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"cube\", \"material\": \"assets/wall.png\"}, \"Material\": {\"normal_texture\": \"assets/wall_n.png\"}}}");
    try expectEqual(@as(usize, 0), try folder.count("color_space"));
    const Case = struct { file: []const u8, space: []const u8, says: ?[]const u8 };
    for ([_]Case{
        .{ .file = "assets/wall_n.png", .space = "srgb", .says = "\"color_space\": \"srgb\" on a picture of numbers (\"Wall\" (id 1) in scenes/main.json wears it as Material.normal_texture)" },
        .{ .file = "assets/wall_n.png", .space = "linear", .says = null },
        .{ .file = "assets/wall.png", .space = "linear", .says = "\"color_space\": \"linear\" on a picture of colors (\"Wall\" (id 1) in scenes/main.json wears it as MeshRenderer.material)" },
        .{ .file = "assets/wall.png", .space = "srgb", .says = null },
    }) |case| {
        errdefer std.debug.print("{s} as {s}\n", .{ case.file, case.space });
        const settings = try std.fmt.allocPrint(allocator, "{{\"color_space\": \"{s}\"}}", .{case.space});
        defer allocator.free(settings);
        const sidecar = try std.fmt.allocPrint(allocator, "{s}.import.json", .{case.file});
        defer allocator.free(sidecar);
        try folder.project.writeFile(sidecar, settings);
        const found = try folder.check();
        defer validate.freeDiagnostics(allocator, found);
        if (case.says) |fragment| {
            const said = try only(found, "\"color_space\"");
            try std.testing.expectEqualStrings(sidecar, said.path.?);
            try expect(std.mem.startsWith(u8, said.message, fragment));
        } else try expectEqual(@as(usize, 0), mentions(found, "color_space"));
        try folder.project.writeFile(sidecar, "{}");
    }
}

test "texture check: a normal map somebody saved as colors is named by its own texels" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.deinit();
    try folder.scene("{\"id\": 1, \"name\": \"Wall\", \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"cube\"}, \"Material\": {\"normal_texture\": \"assets/wall_n.png\"}}}");
    // Flat, as it is and as a color; all of it leaning one way is right too.
    for ([_][3]u8{ .{ 128, 128, 255 }, .{ 188, 188, 255 }, .{ 188, 128, 240 }, .{ 128, 188, 240 } }, [_]usize{ 0, 1, 0, 0 }) |color, times| {
        errdefer std.debug.print("{any}\n", .{color});
        try folder.plain("assets/wall_n.png", 64, color);
        const found = try folder.check();
        defer validate.freeDiagnostics(allocator, found);
        try expectEqual(times, mentions(found, "was saved as colors, and a normal map is numbers: its red and green are 188 and 188 on average instead of 128, so all of \"Wall\" (id 1) in scenes/main.json"));
        try expectEqual(times, mentions(found, "saved as colors"));
    }
}

test "texture check: a large picture whose sides no block fits is named with the nearest that does" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.deinit();
    try folder.scene("{\"id\": 1, \"name\": \"Wall\", \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"cube\"}, \"Material\": {\"normal_texture\": \"assets/wall_n.png\"}}}");
    try folder.map("assets/wall_n.png", 1026, 1023);
    try expectEqual(@as(usize, 1), try folder.count("1026x1023 cannot be compressed, for that takes sides that are multiples of 4: it takes 5.6 MB instead of 1.4 MB. Save it as 1028x1024"));
    // Too small to matter, and one that is kept as it is on purpose.
    try folder.map("assets/wall_n.png", 514, 510);
    try expectEqual(@as(usize, 0), try folder.count("cannot be compressed"));
    try folder.map("assets/wall_n.png", 1026, 1023);
    try folder.project.writeFile("assets/wall_n.png.import.json", "{\"compress\": false}");
    try expectEqual(@as(usize, 0), try folder.count("cannot be compressed"));
}

test "texture check: a picture no texture can hold is judged by the copy it is drawn from" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.deinit();
    try folder.scene(dice ++
        \\, {"id": 2, "name": "Wall", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube"}, "Material": {"normal_texture": "assets/wall_n.png"}}}
    );
    // 8192 on a side is the most: its memory is that of the copy, and not four times it.
    try folder.map("assets/dice_n.png", 16384, 16384);
    try folder.map("assets/wall_n.png", 12000, 9000);
    const found = try folder.check();
    defer validate.freeDiagnostics(allocator, found);
    const said = try only(found, too_large);
    try std.testing.expectEqualStrings("16384x16384 is more than is ever seen of it: \"Dice\" (id 1) in scenes/main.json shows it the largest, 40960 of its texels to a metre, and a 4K screen shows 3741 of what is half a metre away. At 1024x1024 it looks the same and takes 1.4 MB instead of 89.5 MB", said.message);
    try expectEqual(@as(usize, 0), mentions(found, "cannot be compressed"));
    // Sides that no block fits once they are halved, and what it says to do about them.
    try folder.map("assets/wall_n.png", 12002, 9002);
    try expectEqual(@as(usize, 1), try folder.count("12002x9002 cannot be compressed, for that takes sides that are multiples of 4: it takes 144.1 MB instead of 36.0 MB. Save it as 6000x4500"));
    try folder.map("assets/wall_n.png", 6000, 4500);
    try expectEqual(@as(usize, 0), try folder.count("cannot be compressed"));
}

test "texture check: a map that is not there or that nobody can read is named once, with who would wear it" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.deinit();
    try folder.project.writeFile("assets/deep_h.png", &hollow(64, 64, 16));
    try folder.project.writeFile("assets/words.png", "these are only words");
    try folder.scene(
        \\{"id": 1, "name": "Wall", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube"}, "Material": {"normal_texture": "assets/gone.png", "height_texture": "assets/deep_h.png", "occlusion_texture": "assets/words.png"}}},
        \\{"id": 2, "name": "Other", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube"}, "Material": {"normal_texture": "assets/gone.png", "height_texture": "assets/deep_h.png"}}}
    );
    const found = try folder.check();
    defer validate.freeDiagnostics(allocator, found);
    const gone = try only(found, "gone.png");
    try std.testing.expectEqualStrings("scenes/main.json", gone.path.?);
    try std.testing.expectEqualStrings("\"Wall\" (id 1): Material.normal_texture \"assets/gone.png\" does not exist, so it is drawn without it", gone.message);
    var deep: usize = 0;
    var words: usize = 0;
    for (found) |*said| {
        const path = said.path orelse continue;
        if (std.mem.eql(u8, path, "assets/deep_h.png")) {
            deep += 1;
            try expect(std.mem.indexOf(u8, said.message, "save it as 8-bit RGB or RGBA") != null);
            try expect(std.mem.endsWith(u8, said.message, "so \"Wall\" (id 1) in scenes/main.json (Material.height_texture) is drawn without it"));
        } else if (std.mem.eql(u8, path, "assets/words.png")) {
            words += 1;
            try std.testing.expectEqualStrings("not a PNG or JPEG file, so \"Wall\" (id 1) in scenes/main.json (Material.occlusion_texture) is drawn without it", said.message["is ".len..]);
        }
    }
    try expectEqual(@as(usize, 1), deep);
    try expectEqual(@as(usize, 1), words);
}

test "texture check: after a dozen of a kind the rest are counted" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.deinit();
    var entities: std.ArrayList(u8) = .empty;
    defer entities.deinit(allocator);
    for (1..21) |id| {
        const name = try std.fmt.allocPrint(allocator, "assets/part{d}_n.png", .{id});
        defer allocator.free(name);
        try folder.map(name, 4096, 4096);
        const entity = try std.fmt.allocPrint(allocator, "{s}{{\"id\": {d}, \"name\": \"Part{d}\", \"components\": {{\"Transform\": {{\"scale\": [0.1, 0.1, 0.1]}}, \"MeshRenderer\": {{\"mesh\": \"cube\"}}, \"Material\": {{\"normal_texture\": \"{s}\"}}}}}}", .{ if (id > 1) ", " else "", id, id, name });
        defer allocator.free(entity);
        try entities.appendSlice(allocator, entity);
    }
    try folder.scene(entities.items);
    const found = try folder.check();
    defer validate.freeDiagnostics(allocator, found);
    try expectEqual(@as(usize, texture_check.most_lines), mentions(found, too_large));
    _ = try only(found, "8 more pictures are larger than is ever seen of them");
}

test "texture check: a picture laid more often is seen smaller, however its material says so" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.deinit();
    try folder.map("assets/wall_n.png", 4096, 4096);
    // On a box of 4 metres.
    const Case = struct { look: []const u8, texels: ?u32 };
    for ([_]Case{
        .{ .look = "\"normal_texture\": \"assets/wall_n.png\"", .texels = null },
        .{ .look = "\"normal_texture\": \"assets/wall_n.png\", \"uv_scale\": [16, 32]", .texels = 16384 },
        .{ .look = "\"detail_normal_texture\": \"assets/wall_n.png\", \"detail_scale\": 16", .texels = 16384 },
        .{ .look = "\"normal_texture\": \"assets/wall_n.png\", \"mapping\": \"world\"", .texels = null },
        .{ .look = "\"normal_texture\": \"assets/wall_n.png\", \"mapping\": \"world\", \"uv_scale\": [2, 2]", .texels = 8192 },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.look});
        const wall = try std.fmt.allocPrint(allocator, "{{\"id\": 1, \"name\": \"Wall\", \"components\": {{\"Transform\": {{\"scale\": [4, 4, 4]}}, \"MeshRenderer\": {{\"mesh\": \"cube\"}}, \"Material\": {{{s}}}}}}}", .{case.look});
        defer allocator.free(wall);
        try folder.scene(wall);
        const texels = case.texels orelse {
            try expectEqual(@as(usize, 0), try folder.count(too_large));
            continue;
        };
        const words = try std.fmt.allocPrint(allocator, "shows it the largest, {d} of its texels to a metre", .{texels});
        defer allocator.free(words);
        try expectEqual(@as(usize, 1), try folder.count(words));
    }
}

test "texture check: what lies in a box of a decal, and what a mask is laid over, are measured too" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.deinit();
    try folder.map("assets/mark_n.png", 4096, 4096);
    try folder.map("assets/mark_mask.png", 4096, 4096);
    try folder.scene(
        \\{"id": 1, "name": "Bolt", "components": {"Transform": {}, "Decal": {"lit": true, "size": [0.1, 0.2, 0.1]}, "Material": {"normal_texture": "assets/mark_n.png"}}},
        \\{"id": 2, "name": "Stone", "components": {"Transform": {"scale": [0.2, 0.2, 0.2]}, "MeshRenderer": {"mesh": "cube"}, "SurfaceWear": {"dirt": 1, "mask_texture": "assets/mark_mask.png"}}}
    );
    {
        const found = try folder.check();
        defer validate.freeDiagnostics(allocator, found);
        try expectEqual(@as(usize, 1), mentions(found, "\"Bolt\" (id 1) in scenes/main.json shows it the largest, 40960 of its texels"));
        try expectEqual(@as(usize, 1), mentions(found, "\"Stone\" (id 2) in scenes/main.json shows it the largest, 20480 of its texels"));
    }
    // A decal of 5 m, and a mask for all that hangs under something.
    try folder.scene(
        \\{"id": 1, "name": "Road", "components": {"Transform": {}, "Decal": {"lit": true, "size": [5, 0.2, 5]}, "Material": {"normal_texture": "assets/mark_n.png"}}},
        \\{"id": 2, "name": "Street", "components": {"Transform": {}, "SurfaceWear": {"dirt": 1, "mask_texture": "assets/mark_mask.png"}}},
        \\{"id": 3, "name": "Stone", "parent": 2, "components": {"Transform": {"scale": [0.2, 0.2, 0.2]}, "MeshRenderer": {"mesh": "cube"}}}
    );
    try expectEqual(@as(usize, 0), try folder.count(too_large));
}
