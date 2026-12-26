//! `download_check.zig`: a game past `perf.download_budget_mb` is told what its
//! files take, the largest of them and what to do first; one within it, or
//! with no budget, hears nothing.
const std = @import("std");
const component_registry = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const advice_names = @import("../harness/advice_names_tests.zig");
const download_check = @import("download_check.zig");
const packed_files = @import("packed_files.zig");
const targz = @import("../package/targz.zig");
const validate = @import("validate.zig");
const Project = @import("project.zig").Project;

const testing = std.testing;
const allocator = testing.allocator;

const megabyte = 1024 * 1024;

const Game = struct {
    tmp: testing.TmpDir,
    root: []u8,
    project: Project,

    fn init() !Game {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const base = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
        const root = try std.fs.path.join(allocator, &.{ base, "game" });
        errdefer allocator.free(root);
        return .{ .tmp = tmp, .root = root, .project = try Project.createWithOptions(allocator, root, "empty", "game", .{ .git = false }) };
    }

    fn deinit(self: *Game) void {
        self.project.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn write(self: *Game, path: []const u8, bytes: usize) !void {
        const data = try allocator.alloc(u8, bytes);
        defer allocator.free(data);
        @memset(data, ' ');
        try self.project.writeFile(path, data);
    }

    fn setBudget(self: *Game, megabytes: ?f64) !void {
        var buffer: [96]u8 = undefined;
        const patch = if (megabytes) |value| try std.fmt.bufPrint(&buffer, "{{\"perf\":{{\"download_budget_mb\":{d}}}}}", .{value}) else "{\"perf\":null}";
        const text = try self.project.manifestWithPatch(allocator, patch);
        defer allocator.free(text);
        try self.project.replaceManifest(text);
    }

    /// What `zigame check` says of the budget: "" when it says nothing.
    fn warning(self: *Game, arena: std.mem.Allocator) ![]const u8 {
        var registry = component_registry.ComponentRegistry.init(allocator);
        defer registry.deinit();
        try components.registerBuiltins(&registry);
        const diagnostics = try validate.validateProject(allocator, &self.project, &registry);
        defer validate.freeDiagnostics(allocator, diagnostics);
        // It plays: a build and a publish go on.
        try testing.expect(validate.isOk(diagnostics));
        for (diagnostics) |diagnostic| {
            if (std.mem.indexOf(u8, diagnostic.message, "download budget") == null) continue;
            try testing.expectEqualStrings("project.json", diagnostic.path.?);
            return arena.dupe(u8, diagnostic.message);
        }
        return "";
    }

    /// What to do first, for the project as it is.
    fn next(self: *Game, arena: std.mem.Allocator) ![]const u8 {
        return (try download_check.read(arena, &self.project)).?.next(arena, &self.project);
    }
};

test "download check: past the budget, what the files take, the largest, and what to do first" {
    var game = try Game.init();
    defer game.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try game.write("assets/boss.glb", 3 * megabyte);
    try game.write("assets/music/theme.wav", 2 * megabyte);
    try game.project.writeFile("scripts/game.lua", "zigame.audio.play(\"assets/music/theme.wav\")\n");

    // No budget, and one that holds: nothing.
    try testing.expectEqual(@as(?download_check.Reading, null), try download_check.read(arena, &game.project));
    try testing.expectEqualStrings("", try game.warning(arena));
    try game.setBudget(6);
    try testing.expectEqualStrings("", try game.warning(arena));
    const within = (try download_check.read(arena, &game.project)).?;
    try testing.expect(!within.over());
    try testing.expectEqualStrings("The game's own files take 5.0 MB in a build, within the download budget of 6 MB.", try within.says(arena));
    try testing.expectEqualStrings("", try within.next(arena, &game.project));

    // Past it: what nothing uses goes first.
    try game.setBudget(4);
    const said = try game.warning(arena);
    try testing.expectStringStartsWith(said, "The game's own files take 5.0 MB in a build, and the download budget is 4 MB. The largest: assets/boss.glb (3.0 MB), assets/music/theme.wav (2.0 MB) and ");
    try testing.expectStringEndsWith(said, " KB). Nothing in the project names assets/boss.glb: `zigame asset <dir> rm assets/boss.glb` takes it out.");

    // Of what the game does use, the largest and what makes it smaller.
    try game.project.writeFile("scripts/game.lua", "zigame.audio.play(\"assets/music/theme.wav\")\nboss = \"assets/boss.glb\"\n");
    try testing.expectEqualStrings("Give assets/boss.glb smaller pictures, or fewer triangles.", try game.next(arena));

    // No budget again, and it is quiet again.
    try game.setBudget(null);
    try testing.expectEqualStrings("", try game.warning(arena));
}

test "download check: a whole kit of which little is used is told as one thing" {
    var game = try Game.init();
    defer game.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (0..12) |index| try game.write(try std.fmt.allocPrint(arena, "assets/kit/part {d}.glb", .{index}), 200 * 1024 + index);
    try game.project.writeFile("scripts/game.lua", "part = 'assets/kit/part 11.glb'\n");
    try game.setBudget(1);
    try testing.expectEqualStrings(
        "Nothing in the project names 11 of its assets, 2.1 MB together, the largest assets/kit/part 10.glb (200 KB), assets/kit/part 9.glb (200 KB) and assets/kit/part 8.glb (200 KB): `zigame asset <dir> rm \"assets/kit/part 10.glb\"` takes out the first.",
        try game.next(arena),
    );
}

test "download check: a name the game puts together itself is not one nothing uses" {
    var game = try Game.init();
    defer game.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try game.write("assets/levels/level_1.png", 300 * 1024);
    try game.write("assets/land/tile_0_1.png", 200 * 1024);
    try game.setBudget(0.1);
    try testing.expectStringStartsWith(try game.next(arena), "Nothing in the project names 2 of its assets");
    try game.project.writeFile("scripts/game.lua", "local map = \"assets/levels/level_\" .. number .. \".png\"\n");
    try testing.expectStringStartsWith(try game.next(arena), "Nothing in the project names assets/land/tile_0_1.png:");
    try game.project.writeFile("prefabs/land.json", "{\"heightmap\":\"assets/land/tile_{x}_{y}.png\"}");
    try testing.expectStringStartsWith(try game.next(arena), "Save assets/levels/level_1.png at half its width and height");
}

/// Nothing may tell anybody to delete a file the game needs.
fn expectKept(said: []const u8) !void {
    if (std.mem.indexOf(u8, said, "Nothing in the project names") == null and std.mem.indexOf(u8, said, " rm ") == null) return;
    std.debug.print("it says to delete it: {s}\n", .{said});
    return error.WouldDeleteIt;
}

test "download check: a file whose name a shell would run is told, and no command with it" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "assets/$(touch it).glb", "assets/`touch it`.glb", "assets/a;touch it.glb", "assets/a&touch it.glb", "assets/it's.glb" }) |path| {
        errdefer std.debug.print("of {s}\n", .{path});
        var game = try Game.init();
        defer game.deinit();
        try game.write(path, 3 * megabyte);
        try game.setBudget(1);
        try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "Nothing in the project names {s}: take it out.", .{path}), try game.next(arena));
        // Beside a plain one it is the largest of two.
        try game.write("assets/dull.glb", 2 * megabyte);
        const said = try game.next(arena);
        try testing.expectStringStartsWith(said, "Nothing in the project names 2 of its assets, 5.0 MB together, the largest ");
        try testing.expect(std.mem.indexOf(u8, said, path) != null and std.mem.indexOf(u8, said, "`zigame") == null);
    }
    var game = try Game.init();
    defer game.deinit();
    try game.write("assets/old boss.glb", 3 * megabyte);
    try game.setBudget(1);
    try testing.expectEqualStrings("Nothing in the project names assets/old boss.glb: `zigame asset <dir> rm \"assets/old boss.glb\"` takes it out.", try game.next(arena));
}

test "download check: a file is never one to delete while anything of the game names it" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { asset: []const u8, file: []const u8, text: []const u8 }{
        .{ .asset = "assets/ui/title.png", .file = "ui/title.json", .text = "{\"entities\":[{\"name\":\"Logo\",\"components\":{\"Image\":{\"texture\":\"assets/ui/title.png\"}}}]}" },
        .{ .asset = "assets/fonts/title.ttf", .file = "ui/theme.json", .text = "{\"fonts\":{\"title\":\"assets/fonts/title.ttf\"}}" },
        .{ .asset = "assets/hero/run.glb", .file = "assets/hero/hero.states.json", .text = "{\"states\":[{\"name\":\"run\",\"clip\":\"assets/hero/run.glb\"}]}" },
        .{ .asset = "assets/fight/hit.wav", .file = "assets/fight/ryu.moves.json", .text = "{\"moves\":[{\"name\":\"jab\",\"sound\":\"assets/fight/hit.wav\"}]}" },
        .{ .asset = "assets/cards/art.png", .file = "data/cards.json", .text = "{\"cards\":[{\"art\":\"assets/cards/art.png\"}]}" },
        .{ .asset = "assets/boss.glb", .file = "src/root.zig", .text = "pub const boss = \"assets/boss.glb\";\n" },
        .{ .asset = "assets/boss.glb", .file = "scenes/two.json", .text = "{\"entities\":[{\"name\":\"B\",\"components\":{\"MeshRenderer\":{\"mesh\":\"assets/boss.glb\"}}}]}" },
        // A scene somebody is still writing.
        .{ .asset = "assets/boss.glb", .file = "scenes/three.json", .text = "{\"entities\":[{\"mesh\":\"assets/boss.glb\"" },
        // A table in columns, and one the game reads as bytes.
        .{ .asset = "assets/cards/knight.png", .file = "data/cards.csv", .text = "name,power\nknight,3\n" },
        .{ .asset = "assets/cards/knight.png", .file = "data/cards.bin", .text = "\x00\x01\x06\x00knight\x00\x03" },
    };
    for (&cases) |*case| {
        errdefer std.debug.print("of {s}, which {s} names\n", .{ case.asset, case.file });
        var game = try Game.init();
        defer game.deinit();
        try game.write(case.asset, 3 * megabyte);
        try game.project.writeFile(case.file, case.text);
        try game.setBudget(1);
        const said = try game.next(arena);
        try expectKept(said);
        try testing.expect(std.mem.indexOf(u8, said, case.asset) != null);
    }
}

test "download check: a file is not one to delete that a line of code names beside another text" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var game = try Game.init();
    defer game.deinit();
    try game.write("assets/a.png", 3 * megabyte);
    try game.setBudget(1);
    try testing.expectStringStartsWith(try game.next(arena), "Nothing in the project names assets/a.png:");
    for (@import("../assets/usage_tests.zig").beside_other_texts) |line| {
        errdefer std.debug.print("of {s}\n", .{line});
        try game.project.writeFile("scripts/a.lua", line);
        // It is used: what makes it smaller is what helps.
        try testing.expectStringStartsWith(try game.next(arena), "Save assets/a.png at half its width and height");
    }
}

test "download check: a file that only a text speaks of is told with its size, where it is spoken of, and no way to delete it" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { file: []const u8, after: usize = 0, text: []const u8, word: []const u8 }{
        .{ .file = "README.md", .text = "The last level's boss is `assets/boss giant.glb`.\n", .word = "boss giant.glb" },
        .{ .file = "design/levels.txt", .text = "Level 9: Boss Giant.GLB comes in from the left", .word = "boss giant.glb" },
        .{ .file = "scripts/game.lua", .text = "local enemies = { \"slime\", \"boss giant\" }\n", .word = "boss giant" },
        // Past the first part of a long one.
        .{ .file = "notes.txt", .after = megabyte - 5, .text = "boss giant.glb", .word = "boss giant.glb" },
    };
    for (&cases) |*case| {
        errdefer std.debug.print("in {s}\n", .{case.file});
        var game = try Game.init();
        defer game.deinit();
        try game.write("assets/boss giant.glb", 3 * megabyte);
        const text = try arena.alloc(u8, case.after + case.text.len);
        @memset(text[0..case.after], ' ');
        @memcpy(text[case.after..], case.text);
        try game.project.writeFile(case.file, text);
        try game.setBudget(1);
        const said = try game.next(arena);
        try expectKept(said);
        try testing.expectEqualStrings(try std.fmt.allocPrint(
            arena,
            "assets/boss giant.glb takes 3.0 MB. No scene, screen, script or table of the game names it, but {s} speaks of \"{s}\": see whether the game still needs it.",
            .{ case.file, case.word },
        ), said);
    }
    // Part of a longer name is another file's, and a file does not name itself.
    var game = try Game.init();
    defer game.deinit();
    try game.write("assets/boss giant.glb", 3 * megabyte);
    try game.project.writeFile("README.md", "miniboss giant.glb, boss giants, and giants.\n");
    try game.project.writeFile("assets/boss giant.glb.import.json", "{\"scale\":2}");
    try game.setBudget(1);
    try testing.expectStringStartsWith(try game.next(arena), "Nothing in the project names assets/boss giant.glb: `zigame asset <dir> rm \"assets/boss giant.glb\"` takes it out.");
}

test "download check: a model nothing uses is told with the .blend it is exported from, and no way to delete it" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var game = try Game.init();
    defer game.deinit();
    try game.write("assets/models/boss.glb", 3 * megabyte);
    try game.project.writeFile("art/boss.blend", "BLENDER");
    try game.setBudget(1);
    const said = try game.next(arena);
    try expectKept(said);
    try testing.expectEqualStrings("assets/models/boss.glb takes 3.0 MB. No scene, screen, script or table of the game names it, but art/boss.blend is exported to it: see whether the game still needs it.", said);
    // One the game uses is one to make smaller.
    try game.project.writeFile("scripts/game.lua", "zigame.spawn_model(\"assets/models/boss.glb\")\n");
    try testing.expectEqualStrings("Give assets/models/boss.glb smaller pictures, or fewer triangles.", try game.next(arena));
}

test "download check: what is no asset of the game's own is not one to delete either" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { file: []const u8, says: []const u8 }{
        // `asset rm` knows the files under assets/ alone.
        .{ .file = "design/mood.png", .says = "If the game does not read design/mood.png, keep it outside the project's folder." },
        // A package is pinned as it was published.
        .{ .file = "packages/enemies/assets/slime.glb", .says = "packages/enemies/assets/slime.glb belongs to the package enemies, which stays as it was published: take a smaller package, or raise `perf.download_budget_mb`." },
    };
    for (&cases) |*case| {
        var game = try Game.init();
        defer game.deinit();
        try game.write(case.file, 3 * megabyte);
        try game.setBudget(1);
        try testing.expectEqualStrings(case.says, try game.next(arena));
    }
}

test "download check: a file is not one to delete while another could not be read" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    var game = try Game.init();
    defer game.deinit();
    try game.write("assets/boss.glb", 3 * megabyte);
    try game.setBudget(1);
    var folder = try std.Io.Dir.cwd().openDir(testing.io, game.root, .{});
    defer folder.close(testing.io);
    try folder.symLink(testing.io, "not there", "table.txt", .{});
    const said = try game.next(arena_state.allocator());
    try expectKept(said);
    try testing.expectEqualStrings("assets/boss.glb takes 3.0 MB. No scene, screen, script or table of the game names it, but table.txt could not be read: see whether the game still needs it.", said);
}

test "download check: each kind of file has its own way to be smaller" {
    var game = try Game.init();
    defer game.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try game.setBudget(0.1);
    const kinds = [_]struct { path: []const u8, says: []const u8 }{
        .{ .path = "assets/a.wav", .says = "Save assets/a.wav as .ogg, about a tenth of its size, and name that file in its place." },
        .{ .path = "assets/b.ogg", .says = "Save assets/b.ogg at a lower bit rate." },
        .{ .path = "assets/c.png", .says = "Save assets/c.png at half its width and height, about a quarter of its size: `zigame screenshot <dir> --view textures` shows where a picture is finer than anybody sees, as long as all of them fit `rendering.textures.budget_mb`." },
        .{ .path = "assets/d.ttf", .says = "Save assets/d.ttf with only the characters the game shows." },
        // What is no asset: the art's own files, an old build, a film.
        .{ .path = "art/boss.psd", .says = "If the game does not read art/boss.psd, keep it outside the project's folder." },
    };
    var script: std.ArrayList(u8) = .empty;
    for (kinds, 1..) |kind, step| {
        // Each larger than the ones before it, and used.
        try game.write(kind.path, 200 * 1024 * step);
        try script.print(arena, "use(\"{s}\")\n", .{kind.path});
        try game.project.writeFile("scripts/game.lua", script.items);
        try testing.expectEqualStrings(kind.says, try game.next(arena));
        try advice_names.expectKnown(kind.says);
    }
}

test "download budget: what publish.include names is counted, for a build carries it" {
    var game = try Game.init();
    defer game.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try game.setBudget(1);
    try game.write("server/prod.env", 2 << 20);
    try testing.expect((try download_check.read(arena, &game.project)).?.bytes < 1 << 20);
    try testing.expectEqualStrings("", try game.warning(arena));
    try game.project.setManifestKey(allocator, "publish", "{\"include\":[\"server/prod.env\"]}");
    try testing.expectStringStartsWith(try game.warning(arena), "The game's own files take 2.0 MB in a build, and the download budget is 1 MB. The largest: server/prod.env (2.0 MB)");
}

test "download budget: an older build that a check in the editor had no time for is not counted" {
    var game = try Game.init();
    defer game.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const io = testing.io;
    try game.tmp.dir.createDirPath(io, "Older");
    const launcher = try allocator.alloc(u8, 2 * megabyte);
    defer allocator.free(launcher);
    @memset(launcher, 0);
    @memcpy(launcher[0..4], "\x7fELF");
    try game.tmp.dir.writeFile(io, .{ .sub_path = "Older/Older", .data = launcher });
    try game.tmp.dir.writeFile(io, .{ .sub_path = "Older/zigame-launch.json", .data = "{\"zigame_launch\":1}" });
    const base = std.fs.path.dirname(game.root).?;
    const older = try std.fs.path.join(arena, &.{ base, "Older" });
    _ = try targz.write(allocator, io, older, try std.fs.path.join(arena, &.{ game.root, "older.tar" }), .{ .prefix = "Older", .compression = .none });
    try game.setBudget(1);

    // Neither a check in a terminal, which knows what it is, nor one in the editor, which says that it does not.
    for ([_]?packed_files.Patience{ null, .{ .left = .zero } }) |patience| {
        const diagnostics = try validate.validateOpen(allocator, &game.project, &registry, &.{}, patience);
        defer validate.freeDiagnostics(allocator, diagnostics);
        var names_it = false;
        for (diagnostics) |diagnostic| {
            if (diagnostic.path) |path| names_it = names_it or std.mem.eql(u8, path, "older.tar");
            if (std.mem.indexOf(u8, diagnostic.message, "download budget") == null) continue;
            std.debug.print("patience: {any}, said: {s}\n", .{ patience, diagnostic.message });
            return error.CountedAnOlderBuild;
        }
        try testing.expect(names_it);
    }
    // What the game itself carries is counted as ever.
    try game.write("data/level.bin", 3 * megabyte);
    try testing.expect((try game.warning(arena)).len > 0);
}
