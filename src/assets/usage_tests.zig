//! `assets/usage.zig`: the where-used index finds a reference wherever it is
//! written, and does not invent ones that are not there.
const std = @import("std");
const usage = @import("usage.zig");
const project_mod = @import("../project/project.zig");

const allocator = std.testing.allocator;

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    project: project_mod.Project,

    fn init() !Sandbox {
        var host: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .project = undefined };
        errdefer host.tmp.cleanup();
        const length = try host.tmp.dir.realPath(std.testing.io, &host.buffer);
        host.project = try project_mod.Project.createWithOptions(allocator, host.buffer[0..length], "empty", "UsageTest", .{ .git = false });
        return host;
    }

    fn deinit(self: *Sandbox) void {
        self.project.deinit();
        self.tmp.cleanup();
    }
};

test "a scene's mesh, material and texture slots all count as users" {
    var host = try Sandbox.init();
    defer host.deinit();

    try host.project.writeFile("scenes/main.json",
        \\{"entities": [
        \\  {"id": 1, "name": "Crate", "components": {
        \\     "MeshRenderer": {"mesh": "assets/models/crate.glb#Body", "material": "assets/textures/crate.png"},
        \\     "Material": {"normal_texture": "assets/textures/crate_n.png"}}},
        \\  {"id": 2, "name": "Coin", "components": {
        \\     "AudioSource": {"clip": "assets/sounds/coin.wav"}}}
        \\]}
    );

    var index = try usage.ReferenceIndex.build(allocator, &host.project);
    defer index.deinit();

    // The `#Node` selector is not part of the file's identity.
    try std.testing.expectEqual(@as(u32, 1), index.get("assets/models/crate.glb"));
    try std.testing.expectEqual(@as(u32, 1), index.get("assets/textures/crate.png"));
    try std.testing.expectEqual(@as(u32, 1), index.get("assets/textures/crate_n.png"));
    try std.testing.expectEqual(@as(u32, 1), index.get("assets/sounds/coin.wav"));
    // Any spelling of the same path answers the same.
    try std.testing.expectEqual(@as(u32, 1), index.get("models/crate.glb"));
    try std.testing.expectEqual(@as(u32, 0), index.get("assets/textures/unused.png"));
}

test "two scenes naming one file count two users, whatever the spelling" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("scenes/a.json",
        \\{"entities": [{"id": 1, "name": "A", "components": {"Sprite": {"texture": "assets/textures/tile.png"}}}]}
    );
    try host.project.writeFile("scenes/b.json",
        \\{"entities": [{"id": 1, "name": "B", "components": {"Sprite": {"texture": "textures/tile.png"}}}]}
    );

    var index = try usage.ReferenceIndex.build(allocator, &host.project);
    defer index.deinit();
    try std.testing.expectEqual(@as(u32, 2), index.get("assets/textures/tile.png"));
}

test "a material file and a Lua script are users too" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("assets/materials/wood.json",
        \\{"base_color_texture": "assets/textures/wood.png", "roughness": 0.7}
    );
    try host.project.writeFile("scripts/coin.lua",
        \\function update(self, dt)
        \\  zigame.audio.play("assets/sounds/coin.wav")
        \\end
    );

    var index = try usage.ReferenceIndex.build(allocator, &host.project);
    defer index.deinit();
    try std.testing.expectEqual(@as(u32, 1), index.get("assets/textures/wood.png"));
    try std.testing.expectEqual(@as(u32, 1), index.get("assets/sounds/coin.wav"));
}

test "a screen, a theme, a state graph, a moveset, the game's own tables and native code are users too" {
    var host = try Sandbox.init();
    defer host.deinit();
    const named = [_]struct { file: []const u8, text: []const u8, asset: []const u8 }{
        .{ .file = "ui/title.json", .text = "{\"entities\":[{\"components\":{\"Image\":{\"texture\":\"assets/ui/logo.png\"}}}]}", .asset = "assets/ui/logo.png" },
        .{ .file = "ui/theme.json", .text = "{\"fonts\":{\"title\":\"assets/fonts/title.ttf\"}}", .asset = "assets/fonts/title.ttf" },
        .{ .file = "assets/hero/hero.states.json", .text = "{\"states\":[{\"clip\":\"assets/hero/run.glb\"}]}", .asset = "assets/hero/run.glb" },
        .{ .file = "assets/fight/ryu.moves.json", .text = "{\"moves\":[{\"sound\":\"assets/fight/hit.wav\"}]}", .asset = "assets/fight/hit.wav" },
        .{ .file = "data/cards.json", .text = "[{\"art\":\"assets/cards/ace.png\"}]", .asset = "assets/cards/ace.png" },
        .{ .file = "snapshots/late.json", .text = "{\"entities\":[{\"components\":{\"MeshRenderer\":{\"mesh\":\"assets/late.glb\"}}}]}", .asset = "assets/late.glb" },
        .{ .file = "packages/enemies/prefabs/slime.json", .text = "{\"mesh\":\"packages/enemies/assets/slime.glb\"}", .asset = "packages/enemies/assets/slime.glb" },
        .{ .file = "packages/enemies/scripts/slime.lua", .text = "zigame.audio.play('packages/enemies/assets/hop.wav')\n", .asset = "packages/enemies/assets/hop.wav" },
        .{ .file = "src/root.zig", .text = "pub const boss = \"assets/boss.glb\";\n", .asset = "assets/boss.glb" },
        .{ .file = "tests/boss.lua", .text = "zigame.spawn({mesh = \"assets/target.glb\"})\n", .asset = "assets/target.glb" },
        .{ .file = "tools/level.lua", .text = "local tile = 'assets/tile.png' -- the floor's\n", .asset = "assets/tile.png" },
    };
    for (&named) |*one| try host.project.writeFile(one.file, one.text);
    var index = try usage.ReferenceIndex.build(allocator, &host.project);
    defer index.deinit();
    for (&named) |*one| {
        errdefer std.debug.print("{s}, which only {s} names\n", .{ one.asset, one.file });
        try std.testing.expectEqual(1, index.get(one.asset));
    }
}

test "a name the game puts together itself is a user of every file it can be" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("scripts/level.lua",
        \\local map = "assets/levels/level_" .. number .. ".png"
        \\local face = string.format("assets/faces/%s.png", name)
        \\local card = "cards/" .. row.id .. ".png"
        \\local track = ("music/track_%02d.ogg"):format(number)
        \\health.text = hp .. "/" .. most
        \\
    );
    try host.project.writeFile("data/land.json", "{\"heightmap\":\"assets/land/tile_{x}_{y}.png\",\"trees\":\"assets/trees/oak_\"}");
    try host.project.writeFile("src/root.zig", "const path = try std.fmt.bufPrint(&buffer, \"assets/{s}/ship.glb\", .{side});\n");
    var index = try usage.ReferenceIndex.build(allocator, &host.project);
    defer index.deinit();
    for ([_][]const u8{
        "assets/levels/level_3.png", "assets/faces/old man.png", "assets/cards/ace.png", "assets/music/track_07.ogg",
        "assets/land/tile_0_1.png",  "assets/trees/oak_2.glb",   "assets/red/ship.glb",
    }) |path| {
        errdefer std.debug.print("of {s}\n", .{path});
        try std.testing.expectEqual(1, index.get(path));
    }
    for ([_][]const u8{
        "assets/levels/level_3.glb", "assets/levels/other.png",  "assets/faces/old man.glb", "assets/music/theme.ogg",
        "assets/land/sea.png",       "assets/trees/birch_1.glb", "assets/red/shop.glb",
    }) |path| {
        errdefer std.debug.print("of {s}\n", .{path});
        try std.testing.expectEqual(0, index.get(path));
    }
}

test "the credits and a made sound's recipe are no users of the file they are about" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("credits.json", "{\"credits\":[{\"path\":\"assets/sounds/hop.wav\",\"license\":\"own\"}]}");
    try host.project.writeFile("assets/sounds/hop.wav.recipe.json", "{\"kind\":\"sound\",\"file\":\"assets/sounds/hop.wav\"}");
    var index = try usage.ReferenceIndex.build(allocator, &host.project);
    defer index.deinit();
    try std.testing.expectEqual(0, index.get("assets/sounds/hop.wav"));
}

test "an import sidecar is not a user of its own asset" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("assets/materials/steel.json", "{}");
    try host.project.writeFile("assets/materials/steel.json.import.json",
        \\{"mipmaps": false}
    );
    // A sidecar next to a scene-like JSON must not be read at all.
    try host.project.writeFile("assets/textures/tile.png.import.json",
        \\{"sprite_sheet": "auto"}
    );

    var index = try usage.ReferenceIndex.build(allocator, &host.project);
    defer index.deinit();
    try std.testing.expectEqual(@as(u32, 0), index.get("assets/textures/tile.png"));
}

test "a broken scene contributes nothing instead of failing the scan" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("scenes/broken.json", "{not json at all");
    try host.project.writeFile("scenes/good.json",
        \\{"entities": [{"id": 1, "name": "A", "components": {"Sprite": {"texture": "assets/textures/ok.png"}}}]}
    );

    var index = try usage.ReferenceIndex.build(allocator, &host.project);
    defer index.deinit();
    try std.testing.expectEqual(@as(u32, 1), index.get("assets/textures/ok.png"));
}

test "listFiles walks subdirectories and filters by extension" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("assets/textures/a.png", "x");
    try host.project.writeFile("assets/textures/deep/b.png", "y");
    try host.project.writeFile("assets/textures/notes.txt", "z");

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    try usage.listFiles(allocator, &host.project, "assets/textures", ".png", &names);
    try std.testing.expectEqual(@as(usize, 2), names.items.len);
    for (names.items) |name| {
        try std.testing.expect(std.mem.startsWith(u8, name, "assets/textures/"));
        try std.testing.expect(std.mem.indexOfScalar(u8, name, '\\') == null);
    }
}

test "a model's own buffers and textures count as used by the model, so a kit's colour map is never unused" {
    // A Kenney kit: every GLB names `Textures/colormap.png` beside it, and no
    // scene names the colour map itself. Called unused, `/assets` -> Delete
    // unused would take it and every model of the kit would draw untextured.
    var host = try Sandbox.init();
    defer host.deinit();
    const gltf = @import("gltf.zig");
    const json =
        \\{"asset":{"version":"2.0"},"buffers":[{"byteLength":4}],
        \\"images":[{"uri":"Textures/colormap.png"},{"uri":"data:image/png;base64,AAAA"}]}
    ;
    const glb = try gltf.encodeGlb(allocator, json, "abcd");
    defer allocator.free(glb);
    try host.project.writeFile("assets/kit/block.glb", glb);
    try host.project.writeFile("assets/kit/flag.glb", glb);
    try host.project.writeFile("assets/kit/Textures/colormap.png", "stand-in");
    // A two-file glTF names its buffer and a texture in a folder of its own.
    try host.project.writeFile("assets/models/crate.gltf",
        \\{"asset":{"version":"2.0"},"buffers":[{"uri":"crate%20data.bin","byteLength":4}],"images":[{"uri":"maps/../maps/wood.png"},{"uri":"../../secret.png"}]}
    );

    var index = try usage.ReferenceIndex.build(allocator, &host.project);
    defer index.deinit();
    try std.testing.expectEqual(@as(u32, 2), index.get("assets/kit/Textures/colormap.png"));
    try std.testing.expectEqual(@as(u32, 1), index.get("assets/models/crate data.bin"));
    try std.testing.expectEqual(@as(u32, 1), index.get("assets/models/maps/wood.png"));
    // A URI that climbs out of the model's folder names nothing in the project.
    try std.testing.expectEqual(@as(u32, 0), index.get("secret.png"));
    // The models themselves are still unused: nothing names them.
    try std.testing.expectEqual(@as(u32, 0), index.get("assets/kit/block.glb"));
}
