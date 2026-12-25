//! Which of the engine's moving pictures a game takes along to the browser
//! (`web_pictures.zig`), and that `zigame build --web` packs them.
const std = @import("std");
const archive = @import("archive.zig");
const web = @import("web.zig");
const web_archive = @import("web_archive.zig");
const web_pictures = @import("web_pictures.zig");
const support = @import("web_test_support.zig");
const project_mod = @import("../project/project.zig");
const sheets = @import("../effects/sheets.zig");

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;

const File = struct { []const u8, []const u8 };

/// A game of `files` takes the pictures `wanted` along, by name.
fn expectTaken(wanted: []const u8, files: []const File) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (files) |file| {
        if (std.fs.path.dirname(file[0])) |folder| try tmp.dir.createDirPath(io, folder);
        try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const taken = try web_pictures.neededBy(allocator, io, root);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(allocator);
    for (&sheets.all, 0..) |*sheet, index| if (taken.isSet(index)) {
        if (names.items.len > 0) try names.append(allocator, ' ');
        try names.appendSlice(allocator, sheet.name);
    };
    errdefer std.debug.print("in {s}: {s}\n", .{ files[0][0], files[0][1] });
    try testing.expectEqualStrings(wanted, names.items);
}

test "effects: a browser game that plays none takes none of their pictures along" {
    try expectTaken("", &.{
        .{ "input.json", "{\"actions\": {\"fire\": [\"Mouse1\"]}}" },
        .{ "scripts/gun.lua", "function on_update(self) if zigame.input.pressed(\"fire\") then shoot(self) end end\n" },
        .{ "scenes/main.json", "{\"entities\": [{\"name\": \"smoke\", \"components\": {}}]}" },
        // Nobody packs these, so nobody reads them.
        .{ ".zigame/last.json", "{\"Effect\": {\"effect\": \"fire\"}}" },
        .{ "dist/Old-web/scenes/main.json", "{\"Effect\": {\"effect\": \"fire\"}}" },
    });
}

test "effects: a browser game takes along the pictures of every effect it names, wherever it does" {
    try expectTaken("smoke fire", &.{.{ "scenes/cave.json", "{\"entities\": [{\"components\": {\"Effect\": {\"effect\": \"torch\"}}}]}" }});
    try expectTaken("smoke blast", &.{.{ "prefabs/barrel.json", "{\"Reactions\": {\"rows\": [{\"on\": \"hit\", \"do\": \"play_effect\", \"target\": \"fireball\"}]}}" }});
    try expectTaken("smoke", &.{.{ "assets/hero.states.json", "{\"events\": [{\"clip\": \"walk\", \"at\": 0.2, \"name\": \"effect:dust@foot.L\"}]}" }});
    try expectTaken("fire", &.{.{ "scripts/camp.lua", "function on_start(self) zigame.effects.play('bonfire', self) end\n" }});
    try expectTaken("smoke blast", &.{.{ "assets/hero.states.json", "{\"events\": [{\"state\": \"Land\", \"name\": \"effect:explosion\"}]}" }});
    // A cue names one too, the game's own or a package's.
    try expectTaken("smoke blast", &.{ .{ "cues/boom.cue.json", "{\"effect\": \"explosion\"}" }, .{ "scripts/bomb.lua", "zigame.cue(\"boom\")\n" } });
    try expectTaken("smoke fire", &.{.{ "packages/camp/cues/light.cue.json", "{\"effect\": \"torch\"}" }});
    // One a script puts on an entity, and one it plays through a name of its own for the engine.
    try expectTaken("smoke fire", &.{.{ "scripts/lamp.lua", "function on_start(self) self:add('Effect', { effect = \"torch\" }) end\n" }});
    try expectTaken("fire", &.{.{ "scripts/camp.lua", "local engine = zigame\nfunction on_start(self) engine.effects.play(\"bonfire\") end\n" }});
    // What draws with painted pictures needs none of them.
    try expectTaken("", &.{.{ "scripts/sky.lua", "zigame.effects.play(\"rain\")\n" }});
    // A name put together from how it begins, and one a comment's quote stands before.
    try expectTaken("smoke", &.{.{ "scripts/hit.lua", "-- it doesn't matter what is hit\nzigame.effects.play(\"hit_\" .. surface, { at = point })\n" }});
    try expectTaken("smoke fire blast", &.{.{ "scripts/spell.lua", "local fx = zigame.effects\nfx.play(string.format(\"fire%s\", kind))\n" }});
    try expectTaken("blast", &.{.{ "src/root.zig", "_ = zigame.effects.play(world, &.{ .name = \"fuel_blast\" });\nconst kind = \"Effect\";\n" }});
}

test "effects: what a game itself calls an effect brings none of their pictures along" {
    // Its own module, its own table and an entity of that name.
    try expectTaken("", &.{
        .{ "scripts/effects.lua", "local M = {}\nfunction M.play(name) M.last = name end\nreturn M\n" },
        .{ "scripts/own.lua", "local effects = zigame.require(\"scripts/effects.lua\")\nlocal game = { effects = effects }\nfunction on_start(self) game.effects.play(\"explosion\") self.state.effect = \"fire\" end\n" },
        .{ "scenes/main.json", "{\"zigame_scene\": 1, \"entities\": [{\"name\": \"Effect\", \"components\": {\"Script\": {\"path\": \"scripts/own.lua\"}}}]}" },
    });
    // Data of its own, a volume and a word on a button.
    const cards: File = .{ "data/cards.json", "{\"cards\": [{\"effect\": \"bonfire\"}, {\"effects\": [\"fireball\"], \"Effect\": 2}]}" };
    try expectTaken("", &.{
        cards,
        .{ "assets/data/spells.json", "{\"effect\": \"fireball\", \"effects\": \"smoke\"}" },
        .{ "project.json", "{\"audio\": {\"buses\": {\"effects\": {\"volume\": 1}}}, \"input\": {\"fire\": [\"Mouse1\"]}}" },
        .{ "strings.json", "{\"effects\": \"Effects\", \"fire\": \"Fire\"}" },
    });
    // A script that plays what such data names makes all of it an effect's name.
    try expectTaken("smoke fire blast", &.{ cards, .{ "scripts/card.lua", "function on_event(self, card) zigame.effects.play(card.effect) end\n" } });
}

test "effects: an effect file of the game is asked what it is drawn with, and stands for the ready one of its name" {
    const boom = "{\"length\": 1, \"emitters\": [{\"name\": \"smoke\", \"burst\": 4, \"life\": 1, \"sprite\": \"blast\"}]}";
    try expectTaken("blast", &.{.{ "effects/boom.effect.json", boom }});
    const plain = "{\"length\": 1, \"loop\": true, \"emitters\": [{\"name\": \"flames\", \"rate\": 4, \"life\": 1}]}";
    try expectTaken("", &.{ .{ "effects/fire.effect.json", plain }, .{ "scenes/main.json", "{\"Effect\": {\"effect\": \"fire\"}}" } });
    // What its particles play is played too, the game's own file of that name first.
    const rocks = "{\"length\": 1, \"emitters\": [{\"name\": \"rocks\", \"burst\": 1, \"life\": 1, \"plays\": {\"effect\": \"hit_stone\"}}]}";
    try expectTaken("smoke", &.{.{ "effects/rocks.effect.json", rocks }});
    try expectTaken("", &.{ .{ "effects/rocks.effect.json", rocks }, .{ "effects/hit_stone.effect.json", plain } });
    // One that does not read plays nowhere.
    try expectTaken("", &.{.{ "effects/broken.effect.json", "{\"emitters\": [{\"sprite\": \"fire\", " }});
}

/// The bytes of `path` in the archive of the build at `root`, or null; caller
/// frees them.
fn fromArchive(root: []const u8, path: []const u8) !?[]u8 {
    const tar_path = try std.fs.path.join(allocator, &.{ root, web_archive.file_name });
    defer allocator.free(tar_path);
    var file = try std.Io.Dir.cwd().openFile(io, tar_path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var file_reader = file.reader(io, &buffer);
    var reader: archive.Reader = .{ .in = &file_reader.interface };
    while (try reader.next()) |entry| {
        if (!std.mem.eql(u8, entry.path, path)) continue;
        var bytes: std.Io.Writer.Allocating = .init(allocator);
        errdefer bytes.deinit();
        try reader.streamEntry(&bytes.writer);
        return try bytes.toOwnedSlice();
    }
    return null;
}

test "effects: a build for the browser packs the pictures its effects need beside the game's own files, and no others" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const folder = try std.fs.path.join(allocator, &.{ base, "game" });
    defer allocator.free(folder);
    const module_path = try std.fs.path.join(allocator, &.{ base, "zigame.wasm" });
    defer allocator.free(module_path);
    const module = try support.goodModule(allocator);
    defer allocator.free(module);
    try tmp.dir.writeFile(io, .{ .sub_path = "zigame.wasm", .data = module });
    var project = try project_mod.Project.createWithOptions(allocator, folder, "top_down_2d", "Web Game", .{ .git = false });
    defer project.deinit();

    var before = try web.build(.{ .allocator = allocator, .io = io, .project_dir = folder, .module_path = module_path, .zip = false }, null);
    defer before.deinit();
    for (&sheets.all) |*sheet| {
        var name: [64]u8 = undefined;
        try testing.expectEqual(@as(?[]u8, null), try fromArchive(before.root, try std.fmt.bufPrint(&name, "game/{s}", .{sheet.place})));
    }

    try project.writeFile("scripts/camp.lua", "function on_start(self) zigame.effects.play(\"torch\", self) end\n");
    var after = try web.build(.{ .allocator = allocator, .io = io, .project_dir = folder, .module_path = module_path, .zip = false }, null);
    defer after.deinit();
    for ([_][]const u8{ "smoke", "fire", "blast" }, [_]bool{ true, true, false }) |name, wanted| {
        const sheet = &sheets.all[sheets.indexOf(name).?];
        var path: [64]u8 = undefined;
        const bytes = try fromArchive(after.root, try std.fmt.bufPrint(&path, "game/{s}", .{sheet.place}));
        defer if (bytes) |some| allocator.free(some);
        errdefer std.debug.print("{s}: packed {}, wanted {}\n", .{ name, bytes != null, wanted });
        try testing.expectEqual(wanted, bytes != null);
        if (bytes) |some| try testing.expect(std.mem.eql(u8, sheet.file, some));
    }
    // The script and the two pictures.
    try testing.expectEqual(before.archive.files + 3, after.archive.files);
    var said: [128]u8 = undefined;
    var line: std.Io.Writer = .fixed(&said);
    try web_pictures.describe(before.pictures, &line);
    try testing.expectEqualStrings("", line.buffered());
    try web_pictures.describe(after.pictures, &line);
    try testing.expect(std.mem.startsWith(u8, line.buffered(), "smoke ") and std.mem.find(u8, line.buffered(), " KB, fire ") != null);
}

test "effects: a game in folders nested deeper than a path may be long is read without a crash" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    // Each folder is opened from the one before it: the whole path is longer than any call takes.
    const long: [200]u8 = @splat('a');
    var folders: [24]std.Io.Dir = undefined;
    var opened: usize = 0;
    defer for (folders[0..opened]) |folder| folder.close(io);
    var inside = tmp.dir;
    while (opened < folders.len) : (opened += 1) {
        inside.createDir(io, &long, .default_dir) catch return error.SkipZigTest;
        folders[opened] = inside.openDir(io, &long, .{ .iterate = true }) catch return error.SkipZigTest;
        inside = folders[opened];
    }
    try inside.writeFile(io, .{ .sub_path = "deep.lua", .data = "zigame.effects.play(\"torch\")\n" });
    const taken = try web_pictures.neededBy(allocator, io, root);
    try testing.expectEqual(@as(usize, 2), taken.count());
}
