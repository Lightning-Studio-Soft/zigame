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
        \\     "Material": {"normal_texture": "assets/textures/crate_n.png", "height_texture": "assets/textures/crate_h.png",
        \\                  "detail_normal_texture": "assets/textures/grain_n.png"},
        \\     "SurfaceWear": {"dirt": 0.5, "mask_texture": "assets/textures/where.png"}}},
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
    for ([_][]const u8{ "crate_h.png", "grain_n.png", "where.png" }) |picture| {
        var path: [64]u8 = undefined;
        try std.testing.expectEqual(@as(u32, 1), index.get(try std.fmt.bufPrint(&path, "assets/textures/{s}", .{picture})));
    }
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

test "what only a time line, a conversation or a screen names is in use" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("timelines/gate.timeline.json",
        \\{ "length": 5, "sounds": [ { "at": 2, "sound": "assets/sfx/gate.wav" } ],
        \\  "lines": [ { "at": 1, "text": "Halt!", "voice": "assets/voice/halt.ogg" } ] }
    );
    try host.project.writeFile("talks/guard.talk.json",
        \\{ "lines": [ { "say": "@guard.hello", "voice": "assets/voice/hello.wav" } ] }
    );
    try host.project.writeFile("ui/title.json",
        \\{"entities": [{"id": 1, "name": "Logo", "components": {"Image": {"texture": "assets/textures/logo.png"}}}]}
    );

    var index = try usage.ReferenceIndex.build(allocator, &host.project);
    defer index.deinit();
    var missed: usize = 0;
    for ([_][]const u8{ "assets/sfx/gate.wav", "assets/voice/halt.ogg", "assets/voice/hello.wav", "assets/textures/logo.png" }) |path| {
        if (index.get(path) == 1) continue;
        std.debug.print("{s} is used by {d} files, not by 1\n", .{ path, index.get(path) });
        missed += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), missed);
    try std.testing.expectEqual(@as(u32, 0), index.get("assets/voice/nobody.wav"));
}

test "a time line, a conversation, a quest or a screen is in use by the short name a game says" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var host = try Sandbox.init();
    defer host.deinit();
    const Naming = struct { file: []const u8, text: []const u8, uses: []const u8 };
    const files = [_][]const u8{ "timelines/gate.timeline.json", "talks/guard.talk.json", "quests/harbour.quest.json", "ui/title.json" };
    for (files) |path| try host.project.writeFile(path, "{}");
    for ([_]Naming{
        .{ .file = "scripts/a.lua", .text = "function on_start(self)\n  zigame.timeline.play(\"gate\")\nend\n", .uses = files[0] },
        .{ .file = "scripts/a.lua", .text = "zigame.talk.start(\"guard\", { from = \"ask\" })\n", .uses = files[1] },
        .{ .file = "scripts/a.lua", .text = "local talk = zigame.talk\ntalk.start(\"guard\")\n", .uses = files[1] },
        .{ .file = "scripts/a.lua", .text = "local WHO = { \"guard\", \"smith\" }\nzigame.talk.start(WHO[1])\n", .uses = files[1] },
        .{ .file = "scripts/a.lua", .text = "zigame.quest.start(\"harbour\")\n", .uses = files[2] },
        .{ .file = "scenes/b.json", .text = "{\"entities\":[{\"id\":0,\"name\":\"Gate\",\"components\":{\"Switch\":{\"reactions\":[{\"on\":\"enter\",\"do\":\"play_timeline\",\"target\":\"gate\"}]}}}]}", .uses = files[0] },
        .{ .file = "scenes/b.json", .text = "{\"entities\":[{\"id\":0,\"name\":\"Gate\",\"components\":{\"Switch\":{\"reactions\":[{\"target\":\"guard\",\"do\":\"start_talk\"}]}}}]}", .uses = files[1] },
        .{ .file = "scenes/b.json", .text = "{\"entities\":[{\"id\":0,\"name\":\"Game\",\"components\":{\"Quests\":{\"quests\":[{\"name\":\"harbour\"}]}}}]}", .uses = files[2] },
        .{ .file = "timelines/night.timeline.json", .text = "{\"timelines\":[{\"at\":0,\"timeline\":\"gate\"}]}", .uses = files[0] },
        .{ .file = "timelines/night.timeline.json", .text = "{\"talks\":[{\"at\":0,\"talk\":\"guard\"}]}", .uses = files[1] },
        .{ .file = "timelines/night.timeline.json", .text = "{\"screens\":[{\"at\":0,\"screen\":\"title\"}]}", .uses = files[3] },
        .{ .file = "talks/smith.talk.json", .text = "{\"lines\":[{\"do\":[\"coins -= 3\",\"play gate\"]}]}", .uses = files[0] },
        .{ .file = "quests/early.quest.json", .text = "{\"title\":\"Early\",\"do\":\"start harbour\"}", .uses = files[2] },
    }) |way| {
        errdefer std.debug.print("{s} in\n{s}\n", .{ way.file, way.text });
        _ = arena_state.reset(.retain_capacity);
        try host.project.writeFile(way.file, way.text);
        for (files, try usage.usesOf(arena_state.allocator(), &host.project, &.{}, &files)) |path, use| {
            const is_it = std.mem.eql(u8, path, way.uses);
            if ((use.times != 0) != is_it) {
                std.debug.print("{s} is {s}\n", .{ path, if (is_it) "not used" else "used" });
                return error.WrongUse;
            }
        }
        try host.project.writeFile(way.file, "");
    }
}

test "a sound only a cue plays is in use" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("cues/hit.cue.json", "{ \"sound\": \"assets/sounds/hit.wav\", \"effect\": \"prefabs/sparks.json\" }");
    var index = try usage.ReferenceIndex.build(allocator, &host.project);
    defer index.deinit();
    try std.testing.expectEqual(@as(u32, 1), index.get("assets/sounds/hit.wav"));
}

test "a # is a letter of a file's name as well as what a model's node comes after" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("scenes/main.json",
        \\{"entities": [
        \\  {"id": 1, "name": "Harp", "components": {"AudioSource": {"clip": "assets/notes/C#4.wav"}}},
        \\  {"id": 2, "name": "Key", "components": {
        \\     "MeshRenderer": {"mesh": "assets/models/key.glb#Top", "material": "textures/F#.png"}}}
        \\]}
    );
    try host.project.writeFile("assets/models/lute.gltf", "{\"images\":[{\"uri\":\"wood%23a.png\"}]}");
    try host.project.writeFile("scripts/song.lua",
        \\zigame.audio.play('assets/notes/D#4.wav')
        \\zigame.audio.play('assets/notes/G#' .. octave .. '.wav')
    );
    var index = try usage.ReferenceIndex.build(allocator, &host.project);
    defer index.deinit();
    for ([_][]const u8{ "assets/notes/C#4.wav", "assets/textures/F#.png", "assets/notes/D#4.wav", "assets/models/key.glb", "assets/models/wood#a.png", "assets/notes/G#3.wav" }) |path| {
        errdefer std.debug.print("{s}\n", .{path});
        try std.testing.expectEqual(@as(u32, 1), index.get(path));
    }
    for ([_][]const u8{ "assets/notes/C.wav", "assets/notes/C#5.wav", "assets/notes/Go.wav" }) |path| {
        errdefer std.debug.print("{s}\n", .{path});
        try std.testing.expectEqual(@as(u32, 0), index.get(path));
    }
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
        .{ .file = "strings.json", .text = "{\"price\":\"[b]{price}[/b] [icon=ui/coin.png]\"}", .asset = "assets/ui/coin.png" },
        .{ .file = "strings.de.json", .text = "{\"price\":\"{price} [icon=assets/ui/taler.png]\"}", .asset = "assets/ui/taler.png" },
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

/// Lines of code that name `assets/a.png` whole, with other texts beside it.
pub const beside_other_texts = [_][]const u8{
    "log(\"picture: \" .. \"assets/a.png\")",
    "print(\"loading \" .. \"assets/a.png\")",
    "local both = \"assets/b.png\" .. \";\" .. \"assets/a.png\"",
    "local all = \"assets/a.png\" .. \" \" .. \"assets/b.png\"",
    "log(\"cannot open \" .. 'assets\\\\a.png' .. \": \" .. why)",
    "log(\"picture \" .. number .. \" is \" .. \"a.png\")",
    "log(\"picture: \" ..\n    \"assets/a.png\")",
    "log(\"picture: \"\n    .. \"assets/a.png\")",
    "log(string.format(\"picture: %s\", \"assets/a.png\"))",
    "log((\"picture: %s\"):format(\"assets/a.png\"))",
    "local all = table.concat({ \"assets/a.png\", \"assets/b.png\" }, \";\")",
    "local all = table.concat({ \"first: \" .. \"assets/a.png\", \"x\" }, \";\")",
    "local page = \"assets/a.png\" .. \"?\" .. number",
    "log(\"loading \" .. (\"assets/%s.png\"):format(letter))",
};

test "a file is used that a line of code names beside another text" {
    for (beside_other_texts) |line| {
        errdefer std.debug.print("of {s}\n", .{line});
        var host = try Sandbox.init();
        defer host.deinit();
        try host.project.writeFile("scripts/a.lua", line);
        var index = try usage.ReferenceIndex.build(allocator, &host.project);
        defer index.deinit();
        try std.testing.expectEqual(1, index.get("assets/a.png"));
        try std.testing.expectEqual(0, index.get("assets/a.glb"));
    }
}

/// Other forms that a file is named in, each in a file of its own.
pub const other_forms = [_]struct { file: []const u8, text: []const u8, asset: []const u8 = "assets/a.png" }{
    .{ .file = "scripts/a.lua", .text = "local picture = [[assets/a.png]]" },
    .{ .file = "scripts/a.lua", .text = "local picture = [=[assets/a.png]=]" },
    .{ .file = "scripts/a.lua", .text = "local picture = \"./assets/a.png\"" },
    .{ .file = "scenes/main.json", .text = "{\"text\": \"./assets/a.png\"}" },
    .{ .file = "scenes/main.json", .text = "{\"text\": \"Take <img src=assets/a.png> along\"}" },
    .{ .file = "scripts/a.lua", .text = "label.text = \"Take <img src=assets/a.png> and \" .. count" },
    .{ .file = "scripts/a.lua", .text = "label.text = \"<img src=assets/icons/\" .. name .. \".png>\"", .asset = "assets/icons/sword.png" },
    .{ .file = "scripts/a.lua", .text = "log(\"loading \" .. folder .. \"/\" .. name .. \".png\")", .asset = "assets/icons/sword.png" },
    .{ .file = "scripts/a.lua", .text = "if path == \"assets/a.png\" then" },
};

test "a file is used that is named in Lua's long brackets, from here, or in a rich text" {
    for (&other_forms) |*form| {
        errdefer std.debug.print("of {s}\n", .{form.text});
        var host = try Sandbox.init();
        defer host.deinit();
        try host.project.writeFile(form.file, form.text);
        var index = try usage.ReferenceIndex.build(allocator, &host.project);
        defer index.deinit();
        try std.testing.expectEqual(1, index.get(form.asset));
        try std.testing.expectEqual(0, index.get("assets/icons/sword.glb"));
    }
}

test "what a path is compared with or searched for is no use of every file" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("scripts/a.lua",
        \\if path:sub(1, 7) == "assets/" then path = path:sub(8) end
        \\if not path:find("assets/", 1, true) then return end
        \\if path:match("^assets/") or path:match "%.png$" then return end
    );
    var index = try usage.ReferenceIndex.build(allocator, &host.project);
    defer index.deinit();
    try std.testing.expectEqual(0, index.get("assets/a.png"));
}

test "who uses a file is told with the place, and with whether that is certain" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { file: []const u8, text: []const u8, says: []const u8 }{
        .{ .file = "scenes/main.json", .text = "{\n \"name\": \"A\",\n \"texture\": \"assets/kit/a.png\"}", .says = "is used: scenes/main.json:3 names it" },
        .{ .file = "scripts/a.lua", .text = "\n\"assets/kit/a.png\"\n'kit/a.png'", .says = "is used 2 times, first in scripts/a.lua:2" },
        .{ .file = "scripts/a.lua", .text = "x = 1\nload(\"assets/\" .. path)", .says = "may be used: scripts/a.lua:2 puts a name together that fits it" },
        // One somebody is still writing.
        .{ .file = "scenes/main.json", .text = "{\"a\": 1,\n\"b\" 2,\n\"c\": \"assets/kit/a.png\"", .says = "is used: scenes/main.json:3 names it" },
        // What the engine reads no names from.
        .{ .file = "data/prices.json", .text = "{\n\"assets/kit/a.png\": 3}", .says = "may be used: data/prices.json:2 has its name" },
        .{ .file = "data/prices.csv", .text = "name,price\na.png,3\n", .says = "may be used: data/prices.csv:2 has its name" },
        .{ .file = "data/list.txt", .text = "The kit has a.png.", .says = "may be used: data/list.txt:1 has its name" },
        .{ .file = "data/list.txt", .text = "kit/a.png", .says = "may be used: data/list.txt:1 has its name" },
        .{ .file = "scripts/a.lua", .text = "\n\nload(\"assets/Kit/A.PNG\")", .says = "may be used: scripts/a.lua:3 has its name" },
        .{ .file = "scripts/a.lua", .text = "local kit = [[\nassets/kit/a.png\n]]", .says = "may be used: scripts/a.lua:2 has its name" },
        // Another file, and no name of this one.
        .{ .file = "data/list.txt", .text = "other/a.png, mykit/a.png, a.png.bak2 and a", .says = "is not used" },
        .{ .file = "credits.json", .text = "{\"credits\":[{\"path\":\"assets/kit/a.png\"}]}", .says = "is not used" },
    };
    for (&cases) |*case| {
        errdefer std.debug.print("of {s}: {s}\n", .{ case.file, case.text });
        var host = try Sandbox.init();
        defer host.deinit();
        try host.project.writeFile("assets/kit/a.png", "a");
        try host.project.writeFile(case.file, case.text);
        // Beside one that a file of the engine names, and in either order.
        try host.project.writeFile("assets/materials/wood.json", "{\"base_color_texture\":\"assets/wood.png\"}");
        const uses = try usage.usesOf(arena, &host.project, &.{}, &.{ "assets/wood.png", "assets/kit/a.png", "assets/b.png" });
        try std.testing.expectEqualStrings("is used: assets/materials/wood.json:1 names it", try uses[0].says(arena));
        try std.testing.expectEqualStrings(case.says, try uses[1].says(arena));
        try std.testing.expectEqual(std.mem.startsWith(u8, case.says, "may be"), uses[1].mayBe());
        try std.testing.expectEqual(!std.mem.eql(u8, case.says, "is not used"), uses[1].times != 0);
    }
}

/// One way that a game names a file.
const Way = struct { file: []const u8 = "scripts/a.lua", text: []const u8, asset: []const u8 };

/// Longer than any path.
const long_list = list: {
    var text: []const u8 = "";
    for (0..40) |_| text = text ++ "assets/levels/one.png ";
    break :list text ++ "assets/levels/two.png";
};

const ways = [_]Way{
    .{ .text = "zigame.audio.play(\"assets/piano/C4.wav\")\n", .asset = "assets/piano/C4.wav" },
    .{ .text = "local path = \"assets/cards\" .. \"/\" .. file\n", .asset = "assets/cards/ace.png" },
    .{ .text = "local DIR = \"assets/sfx/\"\nplay(DIR .. SOUNDS[name])\n", .asset = "assets/sfx/jump.wav" },
    .{ .text = "local path = \"assets/\"\n  .. \"cards/\" .. file\n", .asset = "assets/cards/ace.png" },
    // A file with a `#` in its own name.
    .{ .text = "zigame.audio.play(\"assets/piano/C#4.wav\")\n", .asset = "assets/piano/C#4.wav" },
    .{ .file = "scenes/b.json", .text = "{\"clip\":\"assets/piano/C#4.wav\"}", .asset = "assets/piano/C#4.wav" },
    .{ .text = "zigame.audio.play(\"assets/piano/\" .. note .. \".wav\")\n", .asset = "assets/piano/C#4.wav" },
    .{ .text = "zigame.audio.play(string.format(\"assets/piano/%s.wav\", note))\n", .asset = "assets/piano/C#4.wav" },
    .{ .file = "scenes/b.json", .text = "{\"texture\":\"assets/cards/{name}.png\"}", .asset = "assets/cards/card #1.png" },
    // Its folder is written elsewhere, and `assets/` may be left out.
    .{ .text = "local FOLDER = \"cards\"\nlocal FILES = { \"ace.png\", \"king.png\" }\nsprite:set(\"Sprite\", { texture = FOLDER .. \"/\" .. FILES[n] })\n", .asset = "assets/cards/ace.png" },
    .{ .text = "local FOLDER = \"cards/\"\nlocal FILES = { \"ace.png\", \"king.png\" }\nsprite:set(\"Sprite\", { texture = FOLDER .. FILES[n] })\n", .asset = "assets/cards/ace.png" },
    .{ .text = "local ICONS = { sword = \"sword.png\" }\nsprite:set(\"Sprite\", { texture = \"ui/\" .. ICONS[name] })\n", .asset = "assets/ui/sword.png" },
    .{ .text = "local ROOT = \"assets\"\nlocal ICONS = { sword = \"sword.png\" }\nzigame.ui.set_image(\"shop\", \"icon\", ROOT .. \"/ui/\" .. ICONS[name])\n", .asset = "assets/ui/sword.png" },
    .{ .text = "local path = table.concat({ \"assets\", \"cards\", \"ace.png\" }, \"/\")\n", .asset = "assets/cards/ace.png" },
    // A name that is made out of another one.
    .{ .text = "local normal = path:gsub(\"%.png$\", \"\") .. \"_n.png\"\n", .asset = "assets/hero_n.png" },
    .{ .text = "local normal = path:gsub(\"%.png$\", \"_n.png\")\n", .asset = "assets/hero_n.png" },
    .{ .text = "local normal = path:gsub(\"diffuse\", \"normal\")\n", .asset = "assets/wood_normal.png" },
    .{ .text = "local FOLDER = \"icons/\"\nlocal icon = FOLDER .. name:lower():gsub(\" \", \"_\") .. \".png\"\n", .asset = "assets/icons/iron_sword.png" },
    .{ .text = "local path = (\"assets/cards/SUIT_RANK.png\"):gsub(\"SUIT\", suit):gsub(\"RANK\", rank)\n", .asset = "assets/cards/hearts_ace.png" },
    .{ .text = "local path = (\"assets/cards/$suit.png\"):gsub(\"%$(%w+)\", card)\n", .asset = "assets/cards/hearts.png" },
    // Lua in any folder.
    .{ .file = "lib/sounds.lua", .text = "return { hop = \"assets/hop.wav\" }\n", .asset = "assets/hop.wav" },
    .{ .file = "lib/deep/er/sounds.lua", .text = "return function(name) return \"assets/\" .. name .. \".wav\" end\n", .asset = "assets/hop.wav" },
    .{ .file = "src/game.lua", .text = "return { hop = \"assets/hop.wav\" }\n", .asset = "assets/hop.wav" },
    .{ .file = "assets/cards/cards.lua", .text = "return function(name) return \"cards/\" .. name .. \".png\" end\n", .asset = "assets/cards/ace.png" },
    .{ .file = "sounds.lua", .text = "return function(name) return (\"assets/%s.wav\"):format(name) end\n", .asset = "assets/hop.wav" },
    // Long texts.
    .{ .text = "local LIST = [[\nassets/levels/one.png\nassets/levels/two.png\n]]\nfor path in LIST:gmatch(\"[^\\n]+\") do load(path) end\n", .asset = "assets/levels/two.png" },
    .{ .text = "local LIST = \"" ++ long_list ++ "\"\n", .asset = "assets/levels/two.png" },
    // What the operating system takes for the same file.
    .{ .text = "zigame.audio.play(\"assets//hop.wav\")\n", .asset = "assets/hop.wav" },
    .{ .file = "scenes/b.json", .text = "{\"clip\":\"assets/Hop.wav\"}", .asset = "assets/hop.wav" },
    .{ .text = "\n\nload(\"assets/Kit/A.PNG\")", .asset = "assets/kit/a.png" },
    // Files the engine reads no names from.
    .{ .file = "data/prices.json", .text = "{\n\"assets/kit/a.png\": 3}", .asset = "assets/kit/a.png" },
    .{ .file = "data/prices.csv", .text = "name,price\na.png,3\n", .asset = "assets/kit/a.png" },
    .{ .file = "data/list.txt", .text = "kit/a.png", .asset = "assets/kit/a.png" },
};

test "whatever way a game names a file, it is not called unused" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var host = try Sandbox.init();
    defer host.deinit();
    for (&ways) |*way| {
        errdefer std.debug.print("{s}, which {s} names in\n{s}\n", .{ way.asset, way.file, way.text });
        _ = arena_state.reset(.retain_capacity);
        try host.project.writeFile(way.asset, "x");
        try host.project.writeFile("assets/nobody.png", "x");
        const paths = [_][]const u8{ way.asset, "assets/nobody.png" };
        // Not before it is named.
        for (try usage.usesOf(arena_state.allocator(), &host.project, &.{}, &paths)) |use| try std.testing.expectEqual(0, use.times);
        try host.project.writeFile(way.file, way.text);
        const uses = try usage.usesOf(arena_state.allocator(), &host.project, &.{}, &paths);
        try std.testing.expect(uses[0].times != 0);
        try host.project.writeFile(way.file, "");
    }
}

test "a file that only a scene of more than eight megabytes names is used" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var host = try Sandbox.init();
    defer host.deinit();
    const scene = try arena.alloc(u8, (8 << 20) + 1024);
    @memset(scene, ' ');
    const begins = "{\"zigame_scene\":1,\"entities\":[";
    const ends = "{\"id\":1,\"name\":\"Tree\",\"components\":{\"MeshRenderer\":{\"mesh\":\"assets/models/tree.glb\"}}}]}";
    @memcpy(scene[0..begins.len], begins);
    @memcpy(scene[scene.len - ends.len ..], ends);
    try host.project.writeFile("scenes/big.json", scene);
    const uses = try usage.usesOf(arena, &host.project, &.{}, &.{ "assets/models/tree.glb", "assets/models/rock.glb" });
    try std.testing.expectEqualStrings("is used: scenes/big.json:1 names it", try uses[0].says(arena));
    try std.testing.expectEqual(0, uses[1].times);
}

test "a Blender file is kept: a model may be made from it, and nothing says so" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var host = try Sandbox.init();
    defer host.deinit();
    const paths = [_][]const u8{ "assets/models/hero.blend", "assets/Tree.BLEND", "assets/models/hero.blend1", "assets/models/blend.png" };
    for (paths) |path| try host.project.writeFile(path, "x");
    const uses = try usage.usesOf(arena, &host.project, &.{}, &paths);
    for (uses[0..2]) |use| {
        try std.testing.expectEqual(1, use.times);
        try std.testing.expectEqualStrings("is a Blender file, which a model can be made from", try use.says(arena));
    }
    // Blender's own copy of the one before, and a picture.
    for (uses[2..]) |use| try std.testing.expectEqual(0, use.times);
}

test "a licence is kept as long as a file is there that it can be about" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var host = try Sandbox.init();
    defer host.deinit();
    const licences = [_][]const u8{ "assets/fonts/Monoton/OFL.txt", "assets/kit/License.txt", "assets/kit/README.md", "assets/voice/COPYING" };
    for (licences) |licence| try host.project.writeFile(licence, "x");
    // Alone, with another of its kind, or as a word in a name.
    for (try usage.usesOf(arena, &host.project, &.{}, &licences)) |use| try std.testing.expectEqual(0, use.times);
    try host.project.writeFile("assets/fonts/Monoton/Monoton-Regular.ttf", "x");
    try host.project.writeFile("assets/kit/parts/b.png", "x");
    try host.project.writeFile("assets/kit/a.png", "x");
    try host.project.writeFile("assets/voice/licensed.wav", "x");
    try host.project.writeFile("assets/voice/notice.wav", "x");
    const uses = try usage.usesOf(arena, &host.project, &.{}, &(licences ++ .{ "assets/kit/a.png", "assets/voice/notice.wav" }));
    try std.testing.expectEqualStrings("goes with assets/fonts/Monoton/Monoton-Regular.ttf", try uses[0].says(arena));
    try std.testing.expectEqualStrings("goes with assets/kit/a.png", try uses[1].says(arena));
    try std.testing.expectEqualStrings("goes with assets/kit/a.png", try uses[2].says(arena));
    try std.testing.expectEqualStrings("goes with assets/voice/licensed.wav", try uses[3].says(arena));
    for (uses[0..4]) |*use| try std.testing.expect(use.times == 1 and !use.mayBe());
    for (uses[4..]) |use| try std.testing.expectEqual(0, use.times);
}

test "a file that a model or an unreadable one may name is told so" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("assets/crate.gltf", "{\"asset\":{\"version\":\"2.0\"},\"images\":[{\"uri\":\"wood.png\"}]}");
    try host.tmp.dir.symLink(std.testing.io, "nowhere", "shared", .{});
    const uses = try usage.usesOf(arena, &host.project, &.{}, &.{ "assets/wood.png", "assets/b.png" });
    try std.testing.expectEqualStrings("is used: assets/crate.gltf names it", try uses[0].says(arena));
    try std.testing.expectEqualStrings("may be used: shared could not be read", try uses[1].says(arena));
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

test "listFiles leaves out the .git of a repository inside assets/, and what else a dot hides" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("assets/kit/.git/objects/ab/cdef", "x");
    try host.project.writeFile("assets/kit/.cache/wall.png", "x");
    try host.project.writeFile("assets/kit/wall.png", "x");

    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    try usage.listFiles(allocator, &host.project, "assets/kit", "", &names);
    try std.testing.expectEqual(@as(usize, 1), names.items.len);
    try std.testing.expectEqualStrings("assets/kit/wall.png", names.items[0]);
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
