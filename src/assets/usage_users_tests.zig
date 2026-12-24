//! `assets/usage.zig`: the users of any file of a project are found however
//! they name it, and told in words a person can check; and what is no use of
//! it is not taken for one.
const std = @import("std");
const usage = @import("usage.zig");
const Project = @import("../project/project.zig").Project;

const allocator = std.testing.allocator;

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    project: Project,
    arena: std.heap.ArenaAllocator,

    fn init() !Sandbox {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project.json", .data = "{\"name\": \"Users\"}" });
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        // Without the files the engine keeps in one: there are many projects here.
        var project = try Project.openWith(allocator, buffer[0..length], .{ .side_files = false });
        project.side_files = true;
        return .{ .tmp = tmp, .project = project, .arena = .init(allocator) };
    }

    fn deinit(self: *Sandbox) void {
        self.arena.deinit();
        self.project.deinit();
        self.tmp.cleanup();
    }

    /// Who uses `path`, a line for each file.
    fn users(self: *Sandbox, open: []const usage.Open, path: []const u8) ![]const []const u8 {
        const arena = self.arena.allocator();
        const use = try usage.useOf(arena, &self.project, open, path);
        const lines = try use.lines(arena);
        try std.testing.expectEqual(use.times != 0, lines.len != 0);
        return lines;
    }

    fn expectUsers(self: *Sandbox, open: []const usage.Open, path: []const u8, said: []const []const u8) !void {
        errdefer std.debug.print("of {s}\n", .{path});
        const found = try self.users(open, path);
        for (said, 0..) |line, index| try std.testing.expectEqualStrings(line, if (index < found.len) found[index] else "nobody");
        try std.testing.expectEqual(said.len, found.len);
    }
};

/// One file of a project, and what is said of its use of `path` ("" for none).
const Case = struct { file: []const u8, text: []const u8, path: []const u8, says: []const u8 = "" };

/// Each in a project that has nothing else in it.
fn expectCases(cases: []const Case) !void {
    var wrong: usize = 0;
    for (cases) |case| {
        var host = try Sandbox.init();
        defer host.deinit();
        try host.project.writeFile(case.file, case.text);
        const found = try host.users(&.{}, case.path);
        const says = if (found.len == 0) "" else found[0];
        if (found.len < 2 and std.mem.eql(u8, says, case.says)) continue;
        wrong += 1;
        std.debug.print("{s} in {s}\n  {s}\n  expected \"{s}\", found {d}: \"{s}\"\n", .{ case.path, case.file, case.text, case.says, found.len, says });
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

fn entity(comptime name: []const u8, comptime components: []const u8) []const u8 {
    return "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"name\": \"" ++ name ++ "\", \"components\": {" ++ components ++ "}}]}";
}

/// What stands after a line of code that puts a name together.
const fits = " (a name put together there fits it)";

test "a scene names a file by its path, however the path is written" {
    try expectCases(&.{
        .{ .file = "scenes/a.json", .path = "assets/models/fox.glb", .says = "scenes/a.json (Fox)", .text = entity("Fox", "\"MeshRenderer\": {\"mesh\": \"assets/models/fox.glb\"}") },
        .{ .file = "scenes/b.json", .path = "assets/models/fox.glb", .says = "scenes/b.json (Tail)", .text = entity("Tail", "\"MeshRenderer\": {\"mesh\": \"assets/models/fox.glb#Tail\"}") },
        .{ .file = "scenes/c.json", .path = "assets/models/fox.glb", .says = "scenes/c.json (Fox)", .text = entity("Fox", "\"MeshRenderer\": {\"mesh\": \"models\\\\fox.glb\"}") },
        .{ .file = "scenes/d.json", .path = "assets/models/fox.glb", .says = "scenes/d.json:1 (has its name)", .text = entity("Fox", "\"MeshRenderer\": {\"mesh\": \"Assets\\\\Models\\\\Fox.glb\"}") },
        .{ .file = "scenes/e.json", .path = "scripts/coin.lua", .says = "scenes/e.json (Coin)", .text = entity("Coin", "\"Script\": {\"path\": \"scripts/coin.lua\"}") },
        .{ .file = "scenes/f.json", .path = "prefabs/enemy.json", .says = "scenes/f.json (Enemy 2)", .text = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 1, \"name\": \"Enemy 2\", \"prefab\": \"prefabs/enemy.json\"}]}" },
        // The name may come last, and an entity may have none.
        .{ .file = "scenes/g.json", .path = "assets/fox.png", .says = "scenes/g.json (Fox)", .text = "{\"entities\": [{\"components\": {\"Sprite\": {\"texture\": \"assets\\/f\\u006fx.png\"}}, \"name\": \"Fox\"}]}" },
        .{ .file = "scenes/h.json", .path = "assets/fox.png", .says = "scenes/h.json:2", .text = "{\"entities\": [\n{\"components\": {\"Sprite\": {\"texture\": \"assets/fox.png\"}}}]}" },
        .{ .file = "assets/materials/wood.json", .path = "assets/textures/wood.png", .says = "assets/materials/wood.json:1", .text = "{\"base_color_texture\": \"assets/textures/wood.png\"}" },
        .{ .file = "assets/hero/sheet.json", .path = "assets/hero/hero.png", .says = "assets/hero/sheet.json:1 (has its name)", .text = "{\"image\": \"hero.png\"}" },
        .{ .file = "project.json", .path = "assets/icon.png", .says = "project.json (icon)", .text = "{\"name\": \"Users\", \"icon\": \"assets/icon.png\"}" },
        // Another file's name, or the end of another file's path.
        .{ .file = "scenes/i.json", .path = "assets/models/fox.glb", .text = entity("Fox", "\"MeshRenderer\": {\"mesh\": \"assets/models/arctic_fox.glb\"}") },
        .{ .file = "scenes/j.json", .path = "assets/coin.wav", .text = entity("Coin", "\"AudioSource\": {\"clip\": \"packages/coins/assets/coin.wav\"}") },
        .{ .file = "scenes/k.json", .path = "assets/models/fox.glb", .text = entity("Fox", "\"Text\": {\"text\": \"The fox\"}") },
    });
}

test "a file with a # in its name is named by the whole of it, and a model still by what stands before one" {
    const note = "assets/notes/C#4.wav";
    try expectCases(&.{
        .{ .file = "scenes/a.json", .path = note, .says = "scenes/a.json (Harp)", .text = entity("Harp", "\"AudioSource\": {\"clip\": \"assets/notes/C#4.wav\"}") },
        .{ .file = "scenes/b.json", .path = note, .says = "scenes/b.json:1 (has its name)", .text = entity("Harp", "\"AudioSource\": {\"clip\": \"notes\\\\c#4.wav\"}") },
        .{ .file = "data/song.json", .path = note, .says = "data/song.json:1", .text = "{\"notes\": [\"assets/notes/A4.wav\", \"assets/notes/C#4.wav\"]}" },
        .{ .file = "scripts/a.lua", .path = note, .says = "scripts/a.lua:1", .text = "zigame.audio.play('notes/C#4.wav')\n" },
        .{ .file = "scripts/b.lua", .path = note, .says = "scripts/b.lua:1" ++ fits, .text = "zigame.audio.play('assets/notes/C#' .. octave .. '.wav')\n" },
        .{ .file = "scenes/c.json", .path = "assets/keys/C#.glb", .says = "scenes/c.json:1 (has its name)", .text = entity("Key", "\"MeshRenderer\": {\"mesh\": \"assets/keys/C#.glb#Top\"}") },
        .{ .file = "scenes/d.json", .path = "assets/models/fox.glb", .says = "scenes/d.json (Tail)", .text = entity("Tail", "\"MeshRenderer\": {\"mesh\": \"models/fox.glb#Tail\"}") },
        // The note beside it, and one an octave higher.
        .{ .file = "scenes/e.json", .path = note, .text = entity("Harp", "\"AudioSource\": {\"clip\": \"assets/notes/C.wav\"}") },
        .{ .file = "scenes/f.json", .path = note, .text = entity("Harp", "\"AudioSource\": {\"clip\": \"assets/notes/C#5.wav\"}") },
    });
}

test "a file named by many says every file that names it, and the first three places in each" {
    var host = try Sandbox.init();
    defer host.deinit();
    var text: std.Io.Writer.Allocating = .init(host.arena.allocator());
    try text.writer.writeAll("{\"zigame_scene\": 1, \"entities\": [");
    for ([_][]const u8{ "Lantern", "Lantern", "Post", "Gate", "Well", "Barn" }, 0..) |name, index| {
        if (index > 0) try text.writer.writeAll(",");
        try text.writer.print("{{\"id\": {d}, \"name\": \"{s}\", \"components\": {{\"MeshRenderer\": {{\"mesh\": \"assets/lantern.glb\"}}}}}}", .{ index, name });
    }
    try text.writer.writeAll("]}");
    try host.project.writeFile("scenes/main.json", text.written());
    try host.project.writeFile("scripts/b.lua", "local mesh = \"assets/lantern.glb\"\n\nreturn { \"assets/lantern.glb\" }\n");
    try host.project.writeFile("scripts/a.lua", "return { \"assets/\" .. name, \"assets/lantern.glb\" }\n");
    try host.project.writeFile("prefabs/post.json", entity("Light", "\"MeshRenderer\": {\"mesh\": \"assets/lantern.glb\"}"));
    try host.expectUsers(&.{}, "assets/lantern.glb", &.{
        "scenes/main.json (Lantern, Post, Gate and 2 more)",
        "prefabs/post.json (Light)",
        "scripts/a.lua:1",
        "scripts/b.lua:1, 3",
    });
    // What names it for certain is said first.
    const use = try usage.useOf(host.arena.allocator(), &host.project, &.{}, "assets/lantern.glb");
    try std.testing.expectEqualStrings("is used 10 times, first in scenes/main.json:1", try use.says(host.arena.allocator()));
}

test "a script names a file whole, in pieces or beside its own folder" {
    const dash = "assets/sounds/dash.wav";
    try expectCases(&.{
        .{ .file = "scripts/a.lua", .path = dash, .says = "scripts/a.lua:2", .text = "local a = 1\nzigame.audio.play('assets/sounds/dash.wav')\n" },
        .{ .file = "scripts/b.lua", .path = dash, .says = "scripts/b.lua:1, 2" ++ fits, .text = "local SFX = \"assets/sounds/\"\nzigame.audio.play(SFX .. name .. \".wav\")\n" },
        .{ .file = "scripts/c.lua", .path = dash, .says = "scripts/c.lua:1" ++ fits, .text = "zigame.audio.play((\"assets/sounds/%s.wav\"):format(name))\n" },
        .{ .file = "scripts/d.lua", .path = dash, .says = "scripts/d.lua:1" ++ fits, .text = "local folder = \"assets/sounds\"\nzigame.audio.play(folder .. \"/\" .. name)\n" },
        .{ .file = "scripts/e.lua", .path = dash, .says = "scripts/e.lua:1" ++ fits, .text = "zigame.audio.play(folder .. \"/dash.wav\")\n" },
        .{ .file = "scripts/f.lua", .path = dash, .says = "scripts/f.lua:1", .text = "zigame.audio.play([[assets/sounds/dash.wav]])\n" },
        // Not told apart: what is said of it in a comment.
        .{ .file = "scripts/g.lua", .path = dash, .says = "scripts/g.lua:1", .text = "-- was \"assets/sounds/dash.wav\"\nzigame.audio.play(\"assets/music/dash.wav\")\n" },
        .{ .file = "scripts/h.lua", .path = "prefabs/wave3.json", .says = "scripts/h.lua:1" ++ fits, .text = "zigame.spawn(\"prefabs/wave\" .. n .. \".json\")\n" },
        .{ .file = "scripts/i.lua", .path = "prefabs/enemies/orc.json", .says = "scripts/i.lua:1, 2" ++ fits, .text = "local DIR = \"prefabs/\"\nzigame.spawn(DIR .. kind .. \".json\")\n" },
        .{ .file = "scripts/j.lua", .path = "prefabs/orc.json", .text = "zigame.spawn(\"assets/\" .. kind)\n" },
        // The folder can be any other, and what follows it is all that is sure.
        .{ .file = "scripts/k.lua", .path = dash, .says = "scripts/k.lua:1" ++ fits, .text = "zigame.audio.play((self.folder or \"assets/foes\") .. \"/dash.wav\")\n" },
        .{ .file = "scripts/l.lua", .path = dash, .text = "zigame.audio.play((self.folder or \"assets/sounds\") .. \"/jump.wav\")\n" },
        .{ .file = "scripts/m.lua", .path = dash, .text = "local path = (self.folder or \"assets/foes\") .. \"/\" .. name\nzigame.audio.play(path .. ext)\n" },
        .{ .file = "src/root.zig", .path = "src/enemy.zig", .says = "src/root.zig:1", .text = "const enemy = @import(\"enemy.zig\");\n" },
        .{ .file = "src/ai/walk.zig", .path = "src/enemy.zig", .says = "src/ai/walk.zig:1", .text = "const enemy = @import(\"../enemy.zig\");\n" },
        .{ .file = "src/ai/walk.zig", .path = "src/ai/std.zig", .text = "const std = @import(\"std\");\n" },
        .{ .file = "art/bake.py", .path = "assets/textures/oak.png", .says = "art/bake.py:1" ++ fits, .text = "bake(f\"assets/textures/{tree}.png\")\n" },
    });
}

test "a name of a file is found in every way a script can put it together" {
    const dash = "assets/sounds/dash.wav";
    var unseen: usize = 0;
    for ([_]Case{
        .{ .file = "scripts/a.lua", .path = dash, .text = "local dir = \"sounds\"\nzigame.audio.play(dir .. \"/\" .. name .. \".wav\")\n" },
        .{ .file = "scripts/a.lua", .path = dash, .text = "zigame.audio.play(\"assets\" .. \"/sounds/\" .. name .. \".wav\")\n" },
        .{ .file = "scripts/a.lua", .path = dash, .text = "zigame.audio.play(table.concat({ \"assets\", \"sounds\", name .. \".wav\" }, \"/\"))\n" },
        .{ .file = "scripts/a.lua", .path = dash, .text = "zigame.audio.play(table.concat({ \"assets\", \"sounds\", name }, \"/\") .. \".wav\")\n" },
        .{ .file = "scripts/a.lua", .path = "assets/boss.png", .text = "local face = (big and \"boss\" or \"slime\") .. \".png\"\n" },
        .{ .file = "scripts/a.lua", .path = dash, .text = "local start = \"assets/sounds/da\"\nzigame.audio.play(start .. \"sh.wav\")\n" },
        .{ .file = "scripts/a.lua", .path = "assets/dash.wav", .text = "local sounds = { \"dash\", \"jump\" }\nfor _, s in ipairs(sounds) do zigame.audio.play(s .. \".wav\") end\n" },
        .{ .file = "scripts/a.lua", .path = "assets/dash.wav", .text = "zigame.audio.play(\"dash.wav\")\n" },
        .{ .file = "scripts/a.lua", .path = dash, .text = "local ASSETS = \"assets\"\nzigame.audio.play(ASSETS .. \"/sounds/\" .. name .. \".wav\")\n" },
        .{ .file = "scripts/a.lua", .path = dash, .text = "zigame.audio.play(\"sounds/\" .. name .. \".wav\")\n" },
        .{ .file = "scripts/a.lua", .path = dash, .text = "zigame.audio.play(string.format(\"%s/%s.wav\", \"assets/sounds\", name))\n" },
        .{ .file = "scripts/a.lua", .path = "assets/walk_03.png", .text = "local frame = string.format(\"assets/walk_%02d.png\", n)\n" },
        .{ .file = "scripts/a.lua", .path = "assets/sounds/ui/dash.wav", .text = "local DIR = \"assets/sounds\"\nzigame.audio.play(DIR .. \"/ui/\" .. name .. \".wav\")\n" },
        // A model out of a table, and a node of it that ends in a number.
        .{ .file = "scripts/a.lua", .path = "assets/models/fox.glb", .text = "local head = \"assets/models/\" .. file .. \"#Head.001\"\n" },
        .{ .file = "scripts/a.lua", .path = "assets/models/fox.glb", .text = "local arm = \"assets/models/\" .. file .. \"#Arm.L\"\n" },
        // The pictures of a rich text, which the game puts into it.
        .{ .file = "scripts/a.lua", .path = "assets/ui/key_e.png", .text = "local shown = text:gsub(\"KEY\", \"<img src=assets/ui/key_\" .. key .. \".png>\")\n" },
        .{ .file = "scripts/a.lua", .path = "assets/ui/key_e.png", .text = "local shown = text:gsub(\"%[(%w+)%]\", \"<img src=assets/ui/key_%1.png>\")\n" },
        .{ .file = "scripts/a.lua", .path = "assets/ui/key_e.png", .text = "local shown = text:gsub(\"KEY\", (\"<img src=assets/ui/key_%s.png>\"):format(key))\n" },
        .{ .file = "scripts/a.lua", .path = "assets/ui/key_e.png", .text = "local shown = text:gsub(\"KEY\", \"press assets/ui/key_\" .. key .. \".png\")\n" },
        .{ .file = "scripts/a.lua", .path = "assets/ui/key_e.png", .text = "local shown = text:gsub(\"%w+\", { E = \"<img src=assets/ui/key_e.png>\" })\n" },
        .{ .file = "scripts/a.lua", .path = "assets/ui/key_e.png", .text = "label:set((self.key or \"<img src=ui/key_e.png>\") .. \" to jump and/or fly\")\n" },
        // What is known of a name when its folder is not.
        .{ .file = "scripts/a.lua", .path = "scripts/foes/orc_ai.lua", .text = "local brain = zigame.require((self.folder or \"foes\") .. \"/\" .. kind)\n" },
        .{ .file = "scripts/a.lua", .path = "scripts/wisp_ai.lua", .text = "local brain = zigame.require((self.kind or \"orc\") .. \"_ai\")\n" },
        .{ .file = "scripts/a.lua", .path = "assets/foes/boss.png", .text = "local path = path:gsub(\"hero\", (self.folder or \"foes\") .. \"/\" .. kind)\n" },
        // Its ending is put on by another line.
        .{ .file = "scripts/a.lua", .path = dash, .text = "local path = self.folder .. \"/dash\"\nzigame.audio.play(path .. \".wav\")\n" },
        .{ .file = "scripts/a.lua", .path = dash, .text = "local path = (self.folder or \"assets/sounds\") .. \"/dash.\"\nzigame.audio.play(path .. ext)\n" },
        .{ .file = "scripts/a.lua", .path = dash, .text = "local path = \"assets/sounds/dash.\"\nzigame.audio.play(path .. ext)\n" },
        .{ .file = "scripts/a.lua", .path = "assets/notes/C#4.wav", .text = "local path = (self.folder or \"assets\") .. \"/notes/C#4\"\nzigame.audio.play(path .. ext)\n" },
        .{ .file = "src/game.zig", .path = "assets/notes/C#4.wav", .text = "const path = (if (low) \"low/\" else \"assets/\") ++ \"notes/C#\";\n" },
        // Whatever stands beside it on the line, or before it.
        .{ .file = "scripts/a.lua", .path = dash, .text = "print(\"--\") zigame.audio.play(\"assets/sounds/dash.wav\")\n" },
        .{ .file = "scripts/a.lua", .path = dash, .text = "--[[ x ]] zigame.audio.play(\"assets/sounds/dash.wav\")\n" },
        .{ .file = "scripts/a.lua", .path = dash, .text = "zigame.audio.play(--[[the dash]] \"assets/sounds/dash.wav\")\n" },
        .{ .file = "scripts/a.lua", .path = dash, .text = "local s = [[don't]] zigame.audio.play(\"assets/sounds/dash.wav\")\n" },
        .{ .file = "scripts/a.lua", .path = dash, .text = "local s = \"a\\\nb\" zigame.audio.play(\"assets/sounds/dash.wav\")\n" },
        .{ .file = "scenes/x.json", .path = "assets/fox.png", .text = entity("A", "\"Sprite\": {\"texture\": \"assets/./fox.png\"}") },
        .{ .file = "data/x.json", .path = "assets/fox.png", .text = "// x\n{\"a\": \"assets/fox.png\"}" },
        .{ .file = "replays/run.replay", .path = "assets/fox.png", .text = "{\"scene\": {\"texture\": \"assets/fox.png\"}}" },
        .{ .file = "assets/shaders/a.wgsl", .path = "assets/shaders/noise.wgsl", .text = "// @include \"noise.wgsl\"\nfn surface() {}\n" },
        .{ .file = "assets/crate.obj", .path = "assets/crate.mtl", .text = "mtllib crate.mtl\n" },
        .{ .file = "assets/crate.mtl", .path = "assets/crate.png", .text = "newmtl crate\nmap_Kd crate.png\n" },
        .{ .file = "assets/maps/world.ldtk", .path = "assets/tiles/ground.png", .text = "{\"defs\": {\"tilesets\": [{\"relPath\": \"../tiles/ground.png\"}]}}" },
        .{ .file = "assets/maps/world.tmj", .path = "assets/tiles/ground.png", .text = "{\"tilesets\": [{\"image\": \"../tiles/ground.png\"}]}" },
        .{ .file = "assets/maps/world.tmj", .path = "assets/maps/ground.png", .text = "{\"tilesets\": [{\"image\": \"ground.png\"}]}" },
    }) |case| {
        var host = try Sandbox.init();
        defer host.deinit();
        try host.project.writeFile(case.file, case.text);
        if ((try host.users(&.{}, case.path)).len != 0) continue;
        unseen += 1;
        std.debug.print("{s} is not seen in\n{s}\n", .{ case.path, case.text });
    }
    try std.testing.expectEqual(@as(usize, 0), unseen);
}

test "a file is used by a line that has its folder, however the line puts that and the rest together" {
    const path = "assets/foes/slime/idle_3.wav";
    const folders = [_][]const u8{
        "\"assets/foes/slime\"",
        "(self.folder or \"assets/foes/slime\")",
        "(big and \"assets/foes/boss\" or \"assets/foes/slime\")",
        "(big and \"assets/foes/slime\" or \"assets/foes/boss\")",
        "skin(\"assets/foes/slime\")",
        "string.lower(\"assets/foes/slime\")",
        "(\"assets/foes/\" .. kind)",
        "tostring(folder or (\"assets/\" .. \"foes/slime\"))",
    };
    const names = [_][]const u8{
        "\"/\" .. name",
        "\"/idle_\" .. n",
        "\"/\" .. (name or \"idle\") .. \"_\" .. n",
        "\"/\" .. (hurt and \"hurt\" or \"idle\") .. \"_3\"",
        "(\"/%s_%d\"):format(name, n)",
        "string.format(\"/%s_\", name) .. n",
        "\"/idle\" .. tostring(\"_3\")",
        "name",
    };
    var host = try Sandbox.init();
    defer host.deinit();
    var unseen: usize = 0;
    // The ending can be written on another line.
    for (folders) |folder| for (names) |name| for ([_][]const u8{ " .. \".wav\"", "" }) |ending| {
        const line = try std.fmt.allocPrint(host.arena.allocator(), "local path = {s} .. {s}{s}\nzigame.audio.play(path .. rest)\n", .{ folder, name, ending });
        try host.project.writeFile("scripts/a.lua", line);
        if ((try host.users(&.{}, path)).len != 0) continue;
        unseen += 1;
        std.debug.print("{s} is not seen in\n{s}\n", .{ path, line });
    };
    try std.testing.expectEqual(@as(usize, 0), unseen);
}

test "a line that says a name in two ways is one use of the file" {
    var host = try Sandbox.init();
    defer host.deinit();
    for ([_][]const u8{
        "zigame.audio.play((self.folder or \"assets/foes\") .. \"/idle.wav\")\n",
        "local path = (self.folder or \"assets/foes\") .. \"/\" .. name\n",
        "zigame.audio.play((self.start or \"assets/foes/\") .. \"idle.wav\")\n",
        "zigame.audio.play((self.path or \"assets/foes/idle.wav\") .. \"\" .. ending)\n",
        "label:set((who or \"The slime\") .. \" sounds like assets/foes/idle.wav, I think\")\n",
    }) |line| {
        errdefer std.debug.print("of {s}", .{line});
        try host.project.writeFile("scripts/a.lua", line);
        const use = try usage.useOf(host.arena.allocator(), &host.project, &.{}, "assets/foes/idle.wav");
        try std.testing.expectEqual(@as(u32, 1), use.times);
    }
}

test "a module is found however zigame.require gets its name, and a word like another is none" {
    const util = "scripts/util.lua";
    try expectCases(&.{
        .{ .file = "scripts/a.lua", .path = util, .says = "scripts/a.lua:1", .text = "local util = zigame.require(\"util\")\n" },
        .{ .file = "scripts/b.lua", .path = util, .says = "scripts/b.lua:1", .text = "local util = zigame.require \"scripts/util\"\n" },
        .{ .file = "scripts/c.lua", .path = util, .says = "scripts/c.lua:1", .text = "local util = zigame.require[[util]]\n" },
        .{ .file = "scripts/d.lua", .path = util, .says = "scripts/d.lua:2", .text = "local util = zigame.require(\n  \"util\"\n)\n" },
        .{ .file = "scripts/e.lua", .path = util, .says = "scripts/e.lua:2", .text = "local util = zigame.require\r\n  \"util\"\r\n" },
        .{ .file = "scripts/f.lua", .path = util, .says = "scripts/f.lua:1", .text = "if zigame.require(\"Util\") == nil then return end\n" },
        .{ .file = "scripts/g.lua", .path = "scripts/lib/util.lua", .says = "scripts/g.lua:1", .text = "local util = zigame.require(\"lib/util\")\n" },
        .{ .file = "packages/coins/scripts/h.lua", .path = "packages/coins/scripts/purse.lua", .says = "packages/coins/scripts/h.lua:1", .text = "zigame.require(\"packages/coins/scripts/purse\")\n" },
        // The name comes from somewhere else in the file.
        .{ .file = "scripts/i.lua", .path = util, .says = "scripts/i.lua:1" ++ fits, .text = "local name = \"util\"\nlocal util = zigame.require(name)\n" },
        .{ .file = "scripts/j.lua", .path = util, .says = "scripts/j.lua:2" ++ fits, .text = "local need = zigame.require\nlocal util = need(\"util\")\n" },
        .{ .file = "scripts/k.lua", .path = "scripts/enemies/orc.lua", .says = "scripts/k.lua:1" ++ fits, .text = "local brain = zigame.require(\"enemies/\" .. kind)\n" },
        .{ .file = "scripts/l.lua", .path = "scripts/enemies/orc.lua", .says = "scripts/l.lua:1" ++ fits, .text = "local brain = zigame.require((\"enemies/%s\"):format(kind))\n" },
        .{ .file = "scripts/m.lua", .path = util, .text = "local bag = { \"util\" } -- we require a bag\n" },
        .{ .file = "scripts/p.lua", .path = util, .says = "scripts/p.lua:1", .text = "local util = zigame.require(name or \"util\")\n" },
        .{ .file = "scripts/n.lua", .path = util, .text = "local util = zigame.require(\"utility\")\nprint(\"util\")\n" },
        .{ .file = "scripts/o.lua", .path = util, .text = "zigame.require(\"%d\")\n" },
        // Its own header is no use of it.
        .{ .file = util, .path = util, .text = "-- zigame.require(\"util\"), or \"scripts/util.lua\"\nreturn {}\n" },
        .{ .file = "tests/play.lua", .path = "snapshots/boss.json", .says = "tests/play.lua:1", .text = "t.load_snapshot(\"boss\")\n" },
        .{ .file = "tests/play.lua", .path = "snapshots/boss.json", .says = "tests/play.lua:1" ++ fits, .text = "for _, name in ipairs({ \"boss\", \"door\" }) do t.load_snapshot(name) end\n" },
        .{ .file = "scripts/p.lua", .path = "snapshots/boss.json", .text = "local names = { \"boss\" }\n" },
    });
}

test "a screen is used by a row of Screens, by its name or its path, and by nothing else" {
    try expectCases(&.{
        .{ .file = "scenes/a.json", .path = "ui/win.json", .says = "scenes/a.json (Game)", .text = entity("Game", "\"Screens\": {\"screens\": [{\"name\": \"hud\"}, {\"name\": \"win\"}]}") },
        .{ .file = "scenes/b.json", .path = "ui/win.json", .says = "scenes/b.json (Game)", .text = entity("Game", "\"Screens\": {\"screens\": [{\"name\": \"won\", \"path\": \"ui/win.json\"}]}") },
        .{ .file = "scenes/c.json", .path = "ui/Win.json", .says = "scenes/c.json (Game)", .text = entity("Game", "\"Screens\": {\"screens\": [{\"name\": \"win\", \"path\": \"\"}]}") },
        .{ .file = "scenes/d.json", .path = "ui/win.json", .text = entity("Game", "\"Screens\": {\"screens\": [{\"name\": \"win\", \"path\": \"ui/victory.json\"}]}") },
        // Nothing lists it, so nothing can show it.
        .{ .file = "scenes/e.json", .path = "ui/win.json", .text = entity("Goal", "\"Reactions\": {\"reactions\": [{\"on\": \"trigger_enter\", \"do\": \"show_screen\", \"target\": \"win\"}]}") },
        .{ .file = "scripts/a.lua", .path = "ui/win.json", .text = "zigame.ui.show(\"win\")\n" },
        .{ .file = "scripts/b.lua", .path = "ui/win.json", .says = "scripts/b.lua:1" ++ fits, .text = "game:set(\"Screens\", { screens = { { name = \"win\" } } })\n" },
        .{ .file = "scripts/c.lua", .path = "ui/win.json", .text = "zigame.audio.set_bus_volume(\"ui\", 0.5)\nlocal dash = \"--\" .. \"win\"\n" },
        // A screen names itself: `Screen.name`.
        .{ .file = "ui/lose.json", .path = "ui/win.json", .text = entity("Win", "\"Screen\": {\"name\": \"win\"}") },
    });
}

test "a model uses the files beside it, whatever its own folder" {
    var host = try Sandbox.init();
    defer host.deinit();
    const text = "{\"asset\": {\"version\": \"2.0\"}, \"buffers\": [{\"uri\": \"hero.bin\"}], \"images\": [{\"uri\": \"maps/red%20coat.png\"}]}";
    try host.project.writeFile("assets/hero/hero.gltf", text);
    const glb = try @import("gltf.zig").encodeGlb(host.arena.allocator(), text, "abcd");
    try host.project.writeFile("assets/hero/hero.glb", glb);
    for ([_][]const u8{ "assets/hero/maps/red coat.png", "assets/hero/hero.bin" }) |path| {
        try host.expectUsers(&.{}, path, &.{ "assets/hero/hero.glb", "assets/hero/hero.gltf" });
    }
    try host.expectUsers(&.{}, "assets/red coat.png", &.{});
    // Broken, and still somebody's.
    try expectCases(&.{
        .{ .file = "scenes/broken.json", .path = "assets/crate.png", .says = "scenes/broken.json:1", .text = "{\"entities\": [ \"assets/crate.png\" " },
        .{ .file = "assets/crate.mtl", .path = "assets/ate.png", .text = "newmtl crate\nmap_Kd crate.png\n" },
    });
}

test "a model Blender makes is used by its source, which would make it again" {
    var host = try Sandbox.init();
    defer host.deinit();
    for ([_][]const u8{ "art/fox.blend", "art/wisp.blend", "art/menu.blend" }) |source| try host.project.writeFile(source, "BLENDER");
    try host.project.writeFile("art/wisp.blend.export.json", "{\"to\": \"assets/enemies/wisp.glb\"}");
    try host.project.writeFile("art/menu.blend.export.json", "{\"export\": false}");
    try host.expectUsers(&.{}, "assets/models/fox.glb", &.{"art/fox.blend (which exports to it)"});
    try host.expectUsers(&.{}, "assets/enemies/wisp.glb", &.{"art/wisp.blend (which exports to it)"});
    const use = try usage.useOf(host.arena.allocator(), &host.project, &.{}, "assets/models/fox.glb");
    try std.testing.expectEqualStrings("is used: art/fox.blend is exported to it", try use.says(host.arena.allocator()));
    // The source itself: its settings are no user of it.
    for ([_][]const u8{ "assets/models/wisp.glb", "assets/models/menu.glb", "assets/models/gone.glb", "art/wisp.blend" }) |path| try host.expectUsers(&.{}, path, &.{});
}

test "a file's own settings are no user of it, and the file is a user of them" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("assets/dusk.wav", "RIFF");
    try host.project.writeFile("assets/dusk.wav.import.json", "{\"loop\": true, \"from\": \"assets/dusk.wav\"}");
    try host.project.writeFile("assets/dusk.wav.recipe.json", "{\"path\": \"assets/dusk.wav\"}");
    try host.expectUsers(&.{}, "assets/dusk.wav", &.{});
    try host.expectUsers(&.{}, "assets/dusk.wav.import.json", &.{"assets/dusk.wav (these are its settings)"});
    // Settings left behind by a file that is gone are nobody's.
    try host.expectUsers(&.{}, "assets/gone.wav.import.json", &.{});
    try std.testing.expect(usage.describes("assets/dusk.wav.recipe.json", "assets/dusk.wav"));
    try std.testing.expect(!usage.describes("assets/dusk.wav.json", "assets/dusk.wav"));
}

test "an open scene is read as it is, and its file counts too for a deletion nothing brings back" {
    var host = try Sandbox.init();
    defer host.deinit();
    try host.project.writeFile("scenes/main.json", entity("Fox", "\"Sprite\": {\"texture\": \"assets/fox.png\"}, \"Screens\": {\"screens\": [{\"name\": \"win\"}]}"));
    try host.project.writeFile("scenes/other.json", entity("Fox 2", "\"Sprite\": {\"texture\": \"assets/fox.png\"}"));
    // The fox was taken out of both scenes, which are open, and a cat put in.
    const cats = entity("Cat", "\"Sprite\": {\"texture\": \"assets/cat.png\"}, \"Tag\": {\"tag\": \"cat.txt\"}");
    const live = [_]usage.Open{ .{ .path = "scenes/main.json", .text = cats }, .{ .path = "scenes/other.json", .text = "" } };
    for ([_][]const u8{ "assets/fox.png", "ui/win.json" }) |path| try host.expectUsers(&live, path, &.{});
    try host.expectUsers(&live, "assets/cat.png", &.{"scenes/main.json (Cat)"});

    var both = live;
    for (&both) |*scene| scene.saved_too = true;
    try host.expectUsers(&both, "assets/fox.png", &.{ "scenes/main.json (Fox)", "scenes/other.json (Fox 2)" });
    try host.expectUsers(&both, "ui/win.json", &.{"scenes/main.json (Fox)"});
    try host.expectUsers(&both, "assets/cat.png", &.{"scenes/main.json (Cat)"});
    // Saved as it is, it is one user and no two.
    try host.project.writeFile("scenes/main.json", cats);
    const uses = try usage.usesOf(host.arena.allocator(), &host.project, &both, &.{ "assets/cat.png", "assets/fox.png" });
    try std.testing.expectEqual(@as(u32, 1), uses[0].times);
    try std.testing.expectEqual(@as(u32, 1), uses[1].times);
    // One that was never saved has no file, and no lines to look at.
    const unsaved = [_]usage.Open{.{ .path = "", .text = "{\"entities\": [{\"components\": {\"Sprite\": {\"texture\": \"assets/new.png\"}}}]}", .saved_too = true }};
    try host.expectUsers(&unsaved, "assets/new.png", &.{"the open scene"});
}

test "a note, a prompt and a list may use what nothing else names; the credits and a job's record do not" {
    var host = try Sandbox.init();
    defer host.deinit();
    for ([_][]const u8{ "credits.json", "art/tripo/fox/job.json" }) |file| try host.project.writeFile(file, "{\"assets/fox.glb\": \"assets/fox.glb\"}");
    try host.expectUsers(&.{}, "assets/fox.glb", &.{});
    try host.project.writeFile("notes/plan.md", "# The fox\n\nIt is assets/fox.glb.\n");
    try host.expectUsers(&.{}, "assets/fox.glb", &.{"notes/plan.md:3 (has its name)"});
    // What names it for certain is what is said.
    try host.project.writeFile("scenes/main.json", entity("Fox", "\"MeshRenderer\": {\"mesh\": \"assets/fox.glb\"}"));
    try host.expectUsers(&.{}, "assets/fox.glb", &.{"scenes/main.json (Fox)"});
}
