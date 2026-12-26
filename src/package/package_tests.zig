//! Tests for packaging (`zigame build`): the name rule, the launch file, and
//! what a bundle does and does not carry. Everything here is core-only — no
//! GPU, no window — so it runs in the fast `zig build test`.
const std = @import("std");
const bundle = @import("bundle.zig");
const out_folder = @import("out_folder.zig");
const launch = @import("launch.zig");
const name_mod = @import("name.zig");
const archive = @import("archive.zig");
const single_file = @import("single_file.zig");
const notices = @import("notices.zig");
const runtimes = @import("runtimes.zig");
const web_archive = @import("web_archive.zig");
const publish_zip = @import("publish_zip.zig");
const project_mod = @import("../project/project.zig");
const behaviour = @import("../project/behaviour.zig");
const folder_walk = @import("../util/folder_walk.zig");

const testing = std.testing;
const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

test "project metadata customizes the bundled Windows launcher by default" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("Moon game");
    defer allocator.free(project_dir);
    var project = try project_mod.Project.open(allocator, project_dir);
    defer project.deinit();
    try project.setManifestKey(allocator, "author", "\"Moon studio\"");
    var result = try bundle.build(.{ .allocator = allocator, .io = io, .project_dir = project_dir }, null);
    defer result.deinit();
    const executable_path = try std.fs.path.join(allocator, &.{ result.root, result.executable_name });
    defer allocator.free(executable_path);
    const version = try @import("windows_resources.zig").readFirst(allocator, executable_path, 16);
    defer allocator.free(version);
    const expected = try std.unicode.utf8ToUtf16LeAlloc(allocator, "Moon studio");
    defer allocator.free(expected);
    try expect(std.mem.indexOf(u8, version, std.mem.sliceAsBytes(expected)) != null);
    const executable_file = try std.Io.Dir.cwd().openFile(io, executable_path, .{});
    defer executable_file.close(io);
    try expectEqual((try executable_file.stat(io)).size, result.executable_bytes);
}

test "a build hands the game its material pictures compressed, and says what they weigh" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("Brick Game");
    defer allocator.free(project_dir);
    var pixels: [128 * 128 * 4]u8 = undefined;
    for (0..128 * 128) |index| pixels[index * 4 ..][0..4].* = .{ @intCast(index % 128), 80, @intCast(index / 128), 255 };
    const brick = try @import("../image/png.zig").encodeRgba(allocator, 128, 128, &pixels);
    defer allocator.free(brick);
    try writeInto(project_dir, &.{ "assets", "brick.png" }, brick);
    try writeInto(project_dir, &.{ "assets", "brick.json" }, "{\"base_color_texture\": \"assets/brick.png\"}");
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);
    var sizes: [2]u64 = undefined;
    for ([_]bool{ true, false }, &sizes) |cooks, *size| {
        var result = try bundle.build(.{
            .allocator = allocator,
            .io = io,
            .project_dir = project_dir,
            .executable = executable,
            .customize_windows_executable = false,
            .cook_assets = cooks,
        }, null);
        defer result.deinit();
        try expectEqual(cooks, has(result.root, &.{ "game", ".zigame", "cooked" }));
        try expectEqual(cooks, result.cooked_bytes > 128 * 128);
        size.* = result.game_bytes - result.cooked_bytes;
    }
    try expectEqual(sizes[0], sizes[1]);
}

test "project metadata reaches packaged launch data and generated platform icons" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("Moon Game");
    defer allocator.free(project_dir);
    var project = try project_mod.Project.open(allocator, project_dir);
    defer project.deinit();
    try project.setManifestKey(allocator, "version", "\"1.2.3-beta.1\"");
    try project.setManifestKey(allocator, "author", "\"Moon Studio\"");
    try project.setManifestKey(allocator, "icon", "\"assets/icon.png\"");
    const pixels: [32 * 32 * 4]u8 = @splat(255);
    const icon = try @import("../image/png.zig").encodeRgba(allocator, 32, 32, &pixels);
    defer allocator.free(icon);
    try writeInto(project_dir, &.{ "assets", "icon.png" }, icon);
    // A portable launcher stand-in for container tests. A separate Windows
    // resource test uses a real PE and the native resource reader.
    const executable = try sandbox.sub("zigame");
    defer allocator.free(executable);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = executable, .data = fake_executable_contents });
    var result = try bundle.build(.{ .allocator = allocator, .io = io, .project_dir = project_dir, .executable = executable, .customize_windows_executable = false }, null);
    defer result.deinit();
    const config = try readLaunch(result.root);
    defer config.deinit();
    try expectEqualStrings("1.2.3-beta.1", config.value.version);
    try expectEqualStrings("Moon Studio", config.value.author);
    try expectEqualStrings("assets/icon.png", config.value.icon);
    for ([_][]const u8{ "icon.png", "icon.ico", "icon.icns" }) |file| try expect(has(result.root, &.{file}));
    const icon_path = try joinPath(&.{ result.root, "icon.png" });
    defer allocator.free(icon_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, icon_path, allocator, .limited(1 << 20));
    defer allocator.free(bytes);
    var image = try @import("../image/png.zig").decode(allocator, bytes);
    defer image.deinit(allocator);
    try expectEqual(@as(u32, 256), image.width);
    try expectEqual(@as(u32, 256), image.height);
    try expectEqual(result.game_files + 7, result.total_files);
    try expect(has(result.root, &.{ "game", "assets", "icon.png" }));
    // A later bad icon refuses packaging before replacing a successful build.
    try writeInto(project_dir, &.{ "assets", "icon.png" }, "broken");
    try expectError(error.ProjectInvalid, bundle.build(.{ .allocator = allocator, .io = io, .project_dir = project_dir, .executable = executable, .customize_windows_executable = false }, null));
    const preserved = try std.Io.Dir.cwd().readFileAlloc(io, icon_path, allocator, .limited(1 << 20));
    defer allocator.free(preserved);
    try expectEqualStrings(bytes, preserved);
}

// ─── The name rule ───────────────────────────────────────────────────────────

fn sanitized(raw: []const u8, buffer: *[name_mod.max_len]u8) []const u8 {
    return name_mod.sanitize(buffer, raw);
}

test "a name keeps letters, digits, space, dash and underscore" {
    var buffer: [name_mod.max_len]u8 = undefined;
    try expectEqualStrings("My Game", sanitized("My Game", &buffer));
    try expectEqualStrings("sandbox3d", sanitized("sandbox3d", &buffer));
    try expectEqualStrings("A-B_C 1", sanitized("A-B_C 1", &buffer));
}

test "a name collapses every other byte into one underscore and trims the ends" {
    var buffer: [name_mod.max_len]u8 = undefined;
    // A run of rejected bytes becomes one `_`; a space is kept as itself, so
    // "Game: Chapter" keeps both (the rule stays one sentence long).
    try expectEqualStrings("My Game_ Chapter 2", sanitized("My Game: Chapter 2", &buffer));
    try expectEqualStrings("a_b", sanitized("a///b", &buffer));
    // Path separators can never survive: a bundle folder is one path component.
    try expectEqualStrings("etc_passwd", sanitized("../etc/passwd", &buffer));
    // Leading and trailing runs are trimmed rather than turned into underscores.
    try expectEqualStrings("Game", sanitized("!!!Game???", &buffer));
    try expectEqualStrings("Game", sanitized("  Game  ", &buffer));
    // Non-ASCII bytes are not kept (they are a portability hazard in a file name).
    try expectEqualStrings("caf", sanitized("café", &buffer));
}

test "a name with nothing usable comes back empty and is cut to max_len" {
    var buffer: [name_mod.max_len]u8 = undefined;
    try expectEqual(@as(usize, 0), sanitized("***", &buffer).len);
    try expectEqual(@as(usize, 0), sanitized("", &buffer).len);
    const long: [200]u8 = @splat('x');
    try expectEqual(name_mod.max_len, sanitized(&long, &buffer).len);
}

test "reserved Windows device names are recognised on every platform" {
    try expect(name_mod.isReserved("CON"));
    try expect(name_mod.isReserved("nul"));
    try expect(name_mod.isReserved("Com1"));
    try expect(!name_mod.isReserved("CONSOLE"));
    try expect(!name_mod.isReserved("My Game"));
}

// ─── The launch file ─────────────────────────────────────────────────────────

test "a launch file round-trips through render and parse" {
    const json = try launch.render(allocator, .{ .title = "My Game", .width = 1600, .height = 900 });
    defer allocator.free(json);
    try expect(std.mem.indexOf(u8, json, "\"zigame_launch\": 1") != null);

    var parsed = try launch.parse(allocator, json);
    defer parsed.deinit();
    try expectEqualStrings("game", parsed.value.project);
    try expectEqualStrings("My Game", parsed.value.title);
    try expectEqual(@as(u32, 1600), parsed.value.width);
    try expectEqual(@as(u32, 900), parsed.value.height);
    try expect(!parsed.value.fullscreen);
}

test "a launch file needs the format marker and a project, and repairs a zero size" {
    try expectError(error.NotALaunchFile, launch.parse(allocator, "not json"));
    try expectError(error.NotALaunchFile, launch.parse(allocator, "{}"));
    try expectError(error.NotALaunchFile, launch.parse(allocator, "{\"zigame_launch\":2}"));
    try expectError(error.NotALaunchFile, launch.parse(allocator, "{\"zigame_launch\":1,\"project\":\"\"}"));

    var parsed = try launch.parse(allocator, "{\"zigame_launch\":1,\"width\":0,\"height\":0}");
    defer parsed.deinit();
    try expectEqual(launch.default_width, parsed.value.width);
    try expectEqual(launch.default_height, parsed.value.height);
    try expect(parsed.value.vsync);
}

test "finding the launch file resolves the project against the executable's folder" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();

    try expect((try launch.findIn(allocator, io, sandbox.path())) == null);

    const json = try launch.render(allocator, .{ .title = "My Game" });
    defer allocator.free(json);
    try writeInto(sandbox.path(), &.{launch.file_name}, json);

    var found = (try launch.findIn(allocator, io, sandbox.path())).?;
    defer found.deinit(allocator);
    try expectEqualStrings("My Game", found.config().title);
    const expected = try joinPath(&.{ sandbox.path(), "game" });
    defer allocator.free(expected);
    try expectEqualStrings(expected, found.project_dir);
}

test "a launch file that does not parse is an error, not a silent fallback" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try writeInto(sandbox.path(), &.{launch.file_name}, "{ this is not json");
    try expectError(error.NotALaunchFile, launch.findIn(allocator, io, sandbox.path()));
}

// ─── The bundle ──────────────────────────────────────────────────────────────

test "the bundle carries the game and leaves the workshop behind" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);

    var report = bundle.Report{};
    defer report.deinit(allocator);
    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
    }, &report);
    defer result.deinit();

    // The default output is `<project>/dist/<Name>`.
    const expected_root = try joinPath(&.{ project_dir, "dist", "My Game" });
    defer allocator.free(expected_root);
    try expectEqualStrings(expected_root, result.root);
    try expectEqualStrings("My Game", result.name);
    try expectEqualStrings("My Game.exe", result.executable_name);
    try expectEqual(fake_executable_contents.len, result.executable_bytes);

    // The executable, the launch file and the game are there …
    try expect(has(result.root, &.{"My Game.exe"}));
    try expect(has(result.root, &.{launch.file_name}));
    try expect(has(result.root, &.{ "game", "project.json" }));
    try expect(has(result.root, &.{ "game", "scenes", "main.json" }));
    try expect(has(result.root, &.{ "game", "scripts", "hello.lua" }));
    try expect(has(result.root, &.{ "game", "assets", "note.txt" }));
    try expect(has(result.root, &.{ "game", ".gitignore" }));

    // … and the workshop is not.
    try expect(!has(result.root, &.{ "game", ".zigame" }));
    try expect(!has(result.root, &.{ "game", ".git" }));
    try expect(!has(result.root, &.{ "game", ".claude" }));
    try expect(!has(result.root, &.{ "game", "AGENTS.md" }));
    try expect(!has(result.root, &.{ "game", ".mcp.json" }));
    // Including the folder the bundle itself lives in.
    try expect(!has(result.root, &.{ "game", "dist" }));

    // project.json, .gitignore, scenes/main.json, scripts/hello.lua, assets/note.txt.
    try expect(result.game_files >= 5);
    try expectEqual(result.game_files + 4, result.total_files);
    try expect(result.total_bytes > result.game_bytes);

    var config = try readLaunch(result.root);
    defer config.deinit();
    try expectEqualStrings(bundle.game_dir, config.value.project);
    try expectEqualStrings("My Game", config.value.title);
    try expectEqual(launch.default_width, config.value.width);
    try expectEqual(launch.default_height, config.value.height);
    try expect(!config.value.fullscreen);
}

test "a bundle leaves the players' saves a project is checked against behind" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("Played");
    defer allocator.free(project_dir);
    try writeInto(project_dir, &.{ "tests", "saves", "one-player.json" }, "{\"zigame_save\":1}");
    try writeInto(project_dir, &.{ "tests", "title.lua" }, "test('it starts', function() end)\n");
    // A folder of that name anywhere else is the game's own.
    try writeInto(project_dir, &.{ "assets", "saves", "first-level.json" }, "{}");
    try writeInto(project_dir, &.{ "assets", "tests", "saves", "deeper.json" }, "{}");
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);
    var report = bundle.Report{};
    defer report.deinit(allocator);
    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
    }, &report);
    defer result.deinit();
    try expect(!has(result.root, &.{ "game", "tests", "saves" }));
    try expect(has(result.root, &.{ "game", "tests", "title.lua" }));
    try expect(has(result.root, &.{ "game", "assets", "saves", "first-level.json" }));
    try expect(has(result.root, &.{ "game", "assets", "tests", "saves", "deeper.json" }));
}

test "an exported game behaves as its project does, on the desktop and in a browser" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("Finished");
    defer allocator.free(project_dir);
    var project = try project_mod.Project.open(allocator, project_dir);
    defer project.deinit();
    try project.setManifestKey(allocator, "engine", "\"1.0.0\"");
    try project.setManifestKey(allocator, behaviour.key, "{\"saves_follow_origin\":true}");
    // A project of 1.0.0 has none of the changes but the one it asks for.
    var wanted: behaviour.Set = undefined;
    inline for (@typeInfo(behaviour.Set).@"struct".field_names) |name| @field(wanted, name) = false;
    wanted.saves_follow_origin = true;
    try expectEqual(wanted, behaviour.of(project.manifest()));

    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);
    var result = try bundle.build(.{ .allocator = allocator, .io = io, .project_dir = project_dir, .executable = executable, .customize_windows_executable = false }, null);
    defer result.deinit();
    const game = try joinPath(&.{ result.root, "game" });
    defer allocator.free(game);
    var exported = try project_mod.Project.open(allocator, game);
    defer exported.deinit();
    try expectEqual(wanted, behaviour.of(exported.manifest()));

    // The browser's game reads the same file out of `game.tar`.
    const tar = try sandbox.sub("game.tar");
    defer allocator.free(tar);
    _ = try web_archive.write(.{ .allocator = allocator, .io = io, .project_dir = project_dir, .launch_json = "{}", .out_path = tar, .exclude = &.{}, .rule = .{} });
    const packed_bytes = try std.Io.Dir.cwd().readFileAlloc(io, tar, allocator, .limited(64 << 20));
    defer allocator.free(packed_bytes);
    const said = try project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(said);
    try expect(std.mem.indexOf(u8, packed_bytes, said) != null);
}

test "a bundle leaves the art's .blend sources, any signing certificate and every .env behind" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("Painted");
    defer allocator.free(project_dir);
    for ([_][]const u8{ "hero.blend", "hero.blend1", "hero.BLEND", "studio.pfx", ".env", ".env.local", ".env.example", ".env.sample", "hero.png", "hero.blends" }) |name| {
        try writeInto(project_dir, &.{ "art", name }, name);
    }
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);
    var report = bundle.Report{};
    defer report.deinit(allocator);
    var result = try bundle.build(.{ .allocator = allocator, .io = io, .project_dir = project_dir, .executable = executable, .customize_windows_executable = false }, &report);
    defer result.deinit();
    for ([_][]const u8{ "hero.blend", "hero.blend1", "hero.BLEND", "studio.pfx", ".env", ".env.local" }) |name| {
        try expect(!has(result.root, &.{ "game", "art", name }));
    }
    try expect(has(result.root, &.{ "game", "art", ".env.example" }));
    try expect(has(result.root, &.{ "game", "art", ".env.sample" }));
    try expect(has(result.root, &.{ "game", "art", "hero.png" }));
    try expect(has(result.root, &.{ "game", "art", "hero.blends" }));
}

test "a bundle leaves behind what a recording's frames took, which names the machine it was played on" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("Recorded");
    defer allocator.free(project_dir);
    try writeInto(project_dir, &.{ "replays", "bug.replay" }, "what was pressed");
    try writeInto(project_dir, &.{ "replays", "bug.replay.perf.json" }, "{\"machine\":{\"gpu\":\"A Card\"}}");
    try writeInto(project_dir, &.{"slow.replay.perf.json"}, "{}");
    // The game's own table: older games may have one by that name.
    try writeInto(project_dir, &.{ "data", "engine.perf.json" }, "{}");
    try writeInto(project_dir, &.{ "assets", "perf.json" }, "{}");
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);
    var report = bundle.Report{};
    defer report.deinit(allocator);
    var result = try bundle.build(.{ .allocator = allocator, .io = io, .project_dir = project_dir, .executable = executable, .customize_windows_executable = false }, &report);
    defer result.deinit();
    try expect(!has(result.root, &.{ "game", "replays", "bug.replay.perf.json" }));
    try expect(!has(result.root, &.{ "game", "slow.replay.perf.json" }));
    try expect(has(result.root, &.{ "game", "data", "engine.perf.json" }));
    try expect(has(result.root, &.{ "game", "replays", "bug.replay" }));
    try expect(has(result.root, &.{ "game", "assets", "perf.json" }));
}

test "a bundle carries CREDITS.md beside its executable, written from credits.json" {
    // docs/ASSETS.md -> "Credits and licences": a CC-BY asset's attribution
    // must reach whoever plays the game, not stay in the workshop.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("Credited");
    defer allocator.free(project_dir);
    try writeInto(project_dir, &.{"credits.json"},
        \\{"credits":[{"path":"assets/note.txt","author":"A. Person","license":"CC-BY-4.0","source":"https://example.org/note"}]}
    );
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);

    var report = bundle.Report{};
    defer report.deinit(allocator);
    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
    }, &report);
    defer result.deinit();

    const credits_path = try joinPath(&.{ result.root, "CREDITS.md" });
    defer allocator.free(credits_path);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, credits_path, allocator, .limited(1 << 20));
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "By: A. Person") != null);
    try expect(std.mem.indexOf(u8, text, "https://creativecommons.org/licenses/by/4.0/") != null);
    try expect(std.mem.indexOf(u8, text, "Credited uses the work") != null);
}

test "a bundle and its single file carry THIRD_PARTY_NOTICES.md and zigame-LICENSE.txt beside the executable" {
    // docs/PACKAGING.md -> "Licences and notices": the executable is zigame's
    // own binary, so the licences of everything inside it travel with the game.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("Noticed");
    defer allocator.free(project_dir);
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
        .single_file = true,
    }, null);
    defer result.deinit();

    const single_folder = std.fs.path.dirname(result.single_file.?.path).?;
    for ([_][]const u8{ result.root, single_folder }) |folder| {
        for (notices.files) |file| {
            const path = try joinPath(&.{ folder, file.name });
            defer allocator.free(path);
            const text = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 22));
            defer allocator.free(text);
            try expect(std.mem.eql(u8, file.bytes, text));
        }
    }
    try expectEqual(result.game_files + 4, result.total_files);
}

test "--name renames the folder, the executable and the window" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);
    const out_dir = try sandbox.sub("out");
    defer allocator.free(out_dir);

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .out_dir = out_dir,
        .name = "Demo: Build 7",
        .executable = executable,
        .customize_windows_executable = false,
    }, null);
    defer result.deinit();

    try expectEqualStrings("Demo_ Build 7", result.name);
    const expected_root = try joinPath(&.{ out_dir, "Demo_ Build 7" });
    defer allocator.free(expected_root);
    try expectEqualStrings(expected_root, result.root);
    try expect(has(result.root, &.{"Demo_ Build 7.exe"}));

    var config = try readLaunch(result.root);
    defer config.deinit();
    try expectEqualStrings("Demo_ Build 7", config.value.title);
}

test "a rebuild replaces the bundle's contents and touches nothing outside it" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);

    var first = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
    }, null);
    const root = try allocator.dupe(u8, first.root);
    defer allocator.free(root);
    first.deinit();

    // A file from an older build, and a neighbour that must survive.
    try writeInto(root, &.{ "game", "scenes", "stale.json" }, "{}");
    try writeInto(root, &.{"stray.txt"}, "left over");
    try writeInto(project_dir, &.{ "dist", "keep.txt" }, "not ours to delete");

    var second = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
    }, null);
    defer second.deinit();

    try expect(!has(root, &.{ "game", "scenes", "stale.json" }));
    try expect(!has(root, &.{"stray.txt"}));
    try expect(has(root, &.{ "game", "scenes", "main.json" }));
    try expect(has(project_dir, &.{ "dist", "keep.txt" }));
}

test "on a disk that ignores case, a project and an output named in another case still leave the bundle out of its own copy" {
    // A Mac's disk ignores case by default, and so does Windows'. The project
    // and the bundle are compared by their canonical paths, which name the
    // folders as the disk spells them; a path kept as it was typed would not
    // match, and the bundle would be copied into itself.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("Case Game");
    defer allocator.free(project_dir);
    const typed = try sandbox.sub("PROJECT");
    defer allocator.free(typed);
    std.Io.Dir.cwd().access(io, typed, .{}) catch return error.SkipZigTest; // this disk tells case apart
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);
    const out_dir = try joinPath(&.{ typed, "Builds" });
    defer allocator.free(out_dir);

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = typed,
        .out_dir = out_dir,
        .executable = executable,
        .customize_windows_executable = false,
    }, null);
    defer result.deinit();

    const expected_root = try joinPath(&.{ project_dir, "Builds", "Case Game" });
    defer allocator.free(expected_root);
    try expectEqualStrings(expected_root, result.root);
    try expect(has(result.root, &.{ "game", "scenes", "main.json" }));
    try expect(!has(result.root, &.{ "game", "Builds", "Case Game" }));
}

test "a build that stops halfway leaves nothing behind, and the next one goes through" {
    // A folder without a launch file is somebody's documents to a build, which
    // then refuses it: a build that failed halfway (a full disk, a file it may
    // not read) blocked every later one until its remains were deleted by hand.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);
    // Folders deeper than a bundle takes: found while the project is copied.
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(allocator);
    try deep.print(allocator, "{s}/assets", .{project_dir});
    for (0..bundle.max_depth) |_| try deep.appendSlice(allocator, "/deep");
    try std.Io.Dir.cwd().createDirPath(io, deep.items);

    const options: bundle.Options = .{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
    };
    try expectError(bundle.Error.TooDeep, bundle.build(options, null));
    try expect(!has(project_dir, &.{ "dist", "My Game" }));

    const first_level = try joinPath(&.{ project_dir, "assets", "deep" });
    defer allocator.free(first_level);
    try std.Io.Dir.cwd().deleteTree(io, first_level);
    var result = try bundle.build(options, null);
    defer result.deinit();
    try expect(has(result.root, &.{ "game", "scenes", "main.json" }));
}

test "a build that was killed halfway does not block the next one" {
    // Nothing tidies up after a process that is ended from outside: the folder
    // itself says whose it is from the first moment on.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);
    try writeInto(project_dir, &.{ "dist", "My Game", out_folder.unfinished_name }, "");
    try writeInto(project_dir, &.{ "dist", "My Game", "game", "scenes", "half.json" }, "{");

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
    }, null);
    defer result.deinit();
    try expect(!has(result.root, &.{ "game", "scenes", "half.json" }));
    try expect(!has(result.root, &.{out_folder.unfinished_name}));
}

test "an older build that lies in the project goes into no later one, on the desktop and in a browser, and publish.include takes a file along" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);
    const builds = try joinPath(&.{ project_dir, "builds" });
    defer allocator.free(builds);
    try writeInto(project_dir, &.{ "server", "prod.env" }, "API_KEY=for this person alone\n");
    try writeInto(project_dir, &.{ "server", "test.env" }, "API_KEY=for this person alone\n");
    try writeInto(project_dir, &.{ "addons", "x", ".codex", "config.toml" }, "a server's key");
    {
        var older = try bundle.build(.{ .allocator = allocator, .io = io, .project_dir = project_dir, .out_dir = builds, .name = "Older", .executable = executable, .customize_windows_executable = false, .single_file = true }, null);
        defer older.deinit();
        try expect(!has(older.root, &.{ "game", "server", "prod.env" }));
        try expect(!has(older.root, &.{ "game", "addons", "x", ".codex" }));
        try expect(has(project_dir, &.{ "builds", "Older-single" }));
        const share = try joinPath(&.{ builds, "to a friend.zip" });
        defer allocator.free(share);
        _ = try publish_zip.write(allocator, io, older.root, share, .{ .prefix = "Older" });
    }
    try writeInto(project_dir, &.{ "data", "levels.zip" }, "the game's");
    try writeInto(project_dir, &.{ "builds", "notes.txt" }, "the game's");
    var project = try project_mod.Project.open(allocator, project_dir);
    defer project.deinit();
    try project.setManifestKey(allocator, "publish", "{\"include\":[\"server/prod.env\"]}");
    var result = try bundle.build(.{ .allocator = allocator, .io = io, .project_dir = project_dir, .executable = executable, .customize_windows_executable = false }, null);
    defer result.deinit();
    for ([_][]const []const u8{ &.{ "builds", "Older" }, &.{ "builds", "Older-single" }, &.{ "builds", "to a friend.zip" }, &.{ "server", "test.env" }, &.{ "addons", "x", ".codex" } }) |left| {
        errdefer std.debug.print("in the game: {s}\n", .{left[left.len - 1]});
        const path = try std.mem.concat(allocator, []const u8, &.{ &.{"game"}, left });
        defer allocator.free(path);
        try expect(!has(result.root, path));
    }
    try expect(has(result.root, &.{ "game", "builds", "notes.txt" }));
    try expect(has(result.root, &.{ "game", "data", "levels.zip" }));
    try expect(has(result.root, &.{ "game", "server", "prod.env" }));

    const tar = try sandbox.sub("game.tar");
    defer allocator.free(tar);
    const web = try web_archive.write(.{ .allocator = allocator, .io = io, .project_dir = project_dir, .launch_json = "{}", .out_path = tar, .rule = .of(&project) });
    // The launch file, and what the folder has.
    try expectEqual(result.game_files + 1, web.files);
}

test "a folder that is not a previous bundle is never emptied" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);
    const out_dir = try sandbox.sub("out");
    defer allocator.free(out_dir);
    try writeInto(out_dir, &.{ "My Game", "important.txt" }, "someone's documents");

    try expectError(bundle.Error.OutputNotEmpty, bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .out_dir = out_dir,
        .executable = executable,
        .customize_windows_executable = false,
    }, null));
    try expect(has(out_dir, &.{ "My Game", "important.txt" }));
}

test "a project that does not validate is not packaged" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);

    // The manifest's default scene is gone: `zigame check` calls that an error.
    const scene = try joinPath(&.{ project_dir, "scenes", "main.json" });
    defer allocator.free(scene);
    try std.Io.Dir.cwd().deleteFile(io, scene);

    var report = bundle.Report{};
    defer report.deinit(allocator);
    try expectError(bundle.Error.ProjectInvalid, bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
    }, &report));

    var errors: usize = 0;
    for (report.diagnostics) |diagnostic| {
        if (diagnostic.severity == .err) errors += 1;
    }
    try expect(errors > 0);
    // Nothing was written: the refusal happens before the output is touched
    // (the project's own `dist/` holds only the older build the fixture made).
    try expect(!has(project_dir, &.{ "dist", "My Game" }));
}

test "a project whose scenes hold script field values is packaged (the check knows the fields)" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const dir = try sandbox.sub("platformer");
    defer allocator.free(dir);
    // The platformer's coins keep their knobs as `coins` Script
    // fields in the scene: the check must read them as fields, not as
    // typos, or no platformer could ever be built.
    var created = try project_mod.Project.createWithOptions(allocator, dir, "platformer", "Coins", .{ .git = false });
    created.deinit();
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);
    var report = bundle.Report{};
    defer report.deinit(allocator);
    var result = bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = dir,
        .executable = executable,
        .customize_windows_executable = false,
    }, &report) catch |err| {
        for (report.diagnostics) |diagnostic| std.debug.print("{s}: {s}\n", .{ diagnostic.path orelse "", diagnostic.message });
        return err;
    };
    defer result.deinit();
    // The package's files go with the game: its scenes name them.
    try expect(has(result.root, &.{ "game", "packages", "coins", "scripts", "coin.lua" }));
}

test "a name that sanitises to nothing is refused with EmptyName" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);

    try expectError(bundle.Error.EmptyName, bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .name = "***",
        .executable = executable,
        .customize_windows_executable = false,
    }, null));
}

test "a launcher that would have the name of the folder beside it is refused before anything is written" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("game");
    defer allocator.free(project_dir);
    const out_dir = try sandbox.sub("out");
    defer allocator.free(out_dir);
    const launcher = try sandbox.sub("zigame");
    defer allocator.free(launcher);

    // The two names are one on the machine that builds, too.
    const one_name = switch (@import("builtin").os.tag) {
        .macos, .windows => true,
        else => false,
    };
    const Case = struct { name: []const u8, starts: []const u8, target: runtimes.Target, refused: bool };
    for ([_]Case{
        .{ .name = "game", .starts = "\x7fELF", .target = .linux_x86_64, .refused = true },
        .{ .name = "Game", .starts = "\x7fELF", .target = .linux_x86_64, .refused = one_name },
        .{ .name = "Game", .starts = "\xcf\xfa\xed\xfe", .target = .macos_aarch64, .refused = true },
    }) |case| {
        errdefer std.debug.print("{s} for {t}\n", .{ case.name, case.target });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = launcher, .data = case.starts });
        const built = bundle.build(.{
            .allocator = allocator,
            .io = io,
            .project_dir = project_dir,
            .out_dir = out_dir,
            .name = case.name,
            .executable = launcher,
            .target = case.target,
            .customize_windows_executable = false,
        }, null);
        if (case.refused) {
            try expectError(bundle.Error.NameOfGameDir, built);
            try expect(!has(out_dir, &.{case.name}));
        } else {
            var result = try built;
            defer result.deinit();
            try expect(has(result.root, &.{case.name}));
        }
        std.Io.Dir.cwd().deleteTree(io, out_dir) catch {};
    }
}

test "window settings in project.json reach the launch file" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);
    try writeInto(project_dir, &.{"project.json"},
        \\{
        \\  "name": "My Game",
        \\  "engine": "0.1.0",
        \\  "default_scene": "scenes/main.json",
        \\  "window": { "width": 1920, "height": 1080, "fullscreen": true, "title": "MY GAME", "vsync": false }
        \\}
        \\
    );

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
    }, null);
    defer result.deinit();

    var config = try readLaunch(result.root);
    defer config.deinit();
    try expectEqual(@as(u32, 1920), config.value.width);
    try expectEqual(@as(u32, 1080), config.value.height);
    try expect(config.value.fullscreen);
    try expect(!config.value.vsync);
    try expectEqualStrings("MY GAME", config.value.title);
}

test "a built bundle's launch file names the engine version that packaged it" {
    // D29: a player's bug report carries the launch file, and "which engine
    // built this game" must be answerable from it without the executable.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
    }, null);
    defer result.deinit();

    var config = try readLaunch(result.root);
    defer config.deinit();
    try expectEqualStrings(@import("../version.zig").engine, config.value.engine);
}

test "the size summary reads in human units" {
    var buffer: [32]u8 = undefined;
    try expectEqualStrings("0 B", bundle.humanSize(&buffer, 0));
    try expectEqualStrings("512 B", bundle.humanSize(&buffer, 512));
    try expectEqualStrings("1.0 KB", bundle.humanSize(&buffer, 1024));
    try expectEqualStrings("1.5 MB", bundle.humanSize(&buffer, 1024 * 1024 * 3 / 2));
}

// ─── The archive (`archive.zig`) ─────────────────────────────────────────────

test "an archive round-trips a nested path, an empty file and three megabytes" {
    const big = try allocator.alloc(u8, 3 * 1024 * 1024);
    defer allocator.free(big);
    for (big, 0..) |*byte, index| byte.* = @truncate(index *% 31);

    var written: std.Io.Writer.Allocating = .init(allocator);
    defer written.deinit();
    var tar = archive.Writer{ .out = &written.writer };
    try tar.writeBytes("zigame-launch.json", "{}", false);
    try tar.writeBytes("game/scenes/deep/one/two/main.json", "{\"zigame_scene\":1}", false);
    try tar.writeBytes("game/empty.txt", "", false);
    try tar.writeBytes("game/tool.sh", "#!/bin/sh\n", true);
    var big_reader: std.Io.Reader = .fixed(big);
    try tar.writeStream("game/assets/big.bin", big.len, &big_reader, false);
    try tar.finish();
    try expectEqual(@as(usize, 5), tar.files);
    // Every structure is a whole number of 512-byte blocks.
    try expectEqual(@as(usize, 0), written.written().len % archive.block_size);

    var source: std.Io.Reader = .fixed(written.written());
    var entries = archive.Reader{ .in = &source };
    var read_back: std.Io.Writer.Allocating = .init(allocator);
    defer read_back.deinit();

    const first = (try entries.next()).?;
    try expectEqualStrings("zigame-launch.json", first.path);
    try expectEqual(@as(u64, 2), first.size);
    try entries.streamEntry(&read_back.writer);
    try expectEqualStrings("{}", read_back.written());

    const nested = (try entries.next()).?;
    try expectEqualStrings("game/scenes/deep/one/two/main.json", nested.path);
    try expectEqual(archive.Kind.file, nested.kind);

    const empty = (try entries.next()).?;
    try expectEqualStrings("game/empty.txt", empty.path);
    try expectEqual(@as(u64, 0), empty.size);

    const executable = (try entries.next()).?;
    try expectEqualStrings("game/tool.sh", executable.path);
    try expect(executable.executable);

    const large = (try entries.next()).?;
    try expectEqualStrings("game/assets/big.bin", large.path);
    try expectEqual(big.len, large.size);
    read_back.clearRetainingCapacity();
    try entries.streamEntry(&read_back.writer);
    try expect(std.mem.eql(u8, big, read_back.written()));

    try expectEqual(@as(?archive.Entry, null), try entries.next());
}

test "an archive path may be long, but never escapes" {
    // 155 bytes of prefix, a separator and 100 bytes of name is the ustar limit.
    const long_prefix: [150]u8 = @splat('d');
    const long_name: [95]u8 = @splat('f');
    const fits = try std.fmt.allocPrint(allocator, "{s}/{s}.json", .{ long_prefix, long_name });
    defer allocator.free(fits);
    try archive.checkPath(fits);

    const too_long = try std.fmt.allocPrint(allocator, "{s}/{s}/{s}.json", .{ long_prefix, long_prefix, long_name });
    defer allocator.free(too_long);
    try expectError(archive.Error.PathTooLong, archive.checkPath(too_long));

    // A path with no separator near its end cannot be split at all.
    const unsplittable: [120]u8 = @splat('x');
    try expectError(archive.Error.PathTooLong, archive.checkPath(&unsplittable));

    try expectError(archive.Error.UnsafePath, archive.checkPath("../etc/passwd"));
    try expectError(archive.Error.UnsafePath, archive.checkPath("/etc/passwd"));
    try expectError(archive.Error.UnsafePath, archive.checkPath("C:/Windows/system32"));
    try expectError(archive.Error.UnsafePath, archive.checkPath("game\\scenes\\main.json"));
    try expectError(archive.Error.UnsafePath, archive.checkPath(""));
    // A `:` past the first byte is an NTFS stream on Windows (`game/save:hidden`
    // wrote a hidden stream on `game/save` when a downloaded single-file game
    // unpacked); a NUL cuts a C path short; a segment ending in a dot or a space
    // is one Windows renames (the glTF rule is the same).
    try expectError(archive.Error.UnsafePath, archive.checkPath("game/save:hidden"));
    try expectError(archive.Error.UnsafePath, archive.checkPath("game/a\x00b.json"));
    try expectError(archive.Error.UnsafePath, archive.checkPath("game/assets./x.png"));
    try expectError(archive.Error.UnsafePath, archive.checkPath("game/.. /x.png"));
    try archive.checkPath("game/assets/.hidden/x.png");
}

test "a damaged header is refused rather than trusted" {
    var written: std.Io.Writer.Allocating = .init(allocator);
    defer written.deinit();
    var tar = archive.Writer{ .out = &written.writer };
    try tar.writeBytes("game/project.json", "{}", false);
    try tar.finish();

    const damaged = try allocator.dupe(u8, written.written());
    defer allocator.free(damaged);
    damaged[10] = 'X'; // inside the name field: the checksum no longer matches
    var source: std.Io.Reader = .fixed(damaged);
    var entries = archive.Reader{ .in = &source };
    try expectError(archive.Error.CorruptArchive, entries.next());
}

// ─── The trailer (`single_file.zig`) ─────────────────────────────────────────

test "the trailer round-trips and rejects anything that is not one" {
    const bytes = single_file.encodeTrailer(.{ .offset = 4096, .length = 1024, .version = single_file.format_version });
    try expectEqual(@as(usize, 32), bytes.len);
    try expectEqualStrings(single_file.magic, bytes[0..single_file.magic.len]);

    // Version 2 (what `pack` writes) keeps the payload's digest before the
    // trailer, so its tail is `tail_len`; `single_file_tests.zig` covers the
    // digest, version 1 and a signed file.
    const file_size = 4096 + 1024 + single_file.tail_len;
    const parsed = single_file.parseTrailer(&bytes, file_size).?;
    try expectEqual(@as(u64, 4096), parsed.offset);
    try expectEqual(@as(u64, 1024), parsed.length);

    // A file that does not end exactly where the trailer says is not ours: a
    // truncated download must not be read as a payload.
    try expectEqual(@as(?single_file.Trailer, null), single_file.parseTrailer(&bytes, file_size - 1));

    var wrong_magic = bytes;
    wrong_magic[0] = 'X';
    try expectEqual(@as(?single_file.Trailer, null), single_file.parseTrailer(&wrong_magic, file_size));

    var wrong_version = bytes;
    std.mem.writeInt(u32, wrong_version[24..28], 99, .little);
    try expectEqual(@as(?single_file.Trailer, null), single_file.parseTrailer(&wrong_version, file_size));

    const empty: [32]u8 = @splat(0);
    try expectEqual(@as(?single_file.Trailer, null), single_file.parseTrailer(&empty, 32));
}

test "the extraction folder is per user and named after the payload" {
    const platform_env: single_file.Env = if (@import("builtin").os.tag == .windows)
        .{ .local_app_data = "C:/Users/x/AppData/Local" }
    else
        .{ .xdg_data_home = "/home/x/.local/share" };
    const from_platform = single_file.gamesDirWith(allocator, platform_env).?;
    defer allocator.free(from_platform);
    try expect(std.mem.endsWith(u8, from_platform, "zigame" ++ [_]u8{std.fs.path.sep} ++ "games"));

    // A home directory alone is enough on every platform.
    const from_home = single_file.gamesDirWith(allocator, .{ .home = "/home/x" }).?;
    defer allocator.free(from_home);
    try expect(std.mem.endsWith(u8, from_home, "games"));

    // An environment that says nothing at all is not an error: the caller
    // reports "this machine names no data directory".
    try expectEqual(@as(?[]u8, null), single_file.gamesDirWith(allocator, .{}));

    const folder = try single_file.extractionDirIn(allocator, "/games", "My Game", "0123456789abcdef");
    defer allocator.free(folder);
    try expect(std.mem.endsWith(u8, folder, "My Game-0123456789abcdef"));
}

// ─── One file (`zigame build --single-file`) ─────────────────────────────────

test "a single-file build appends the bundle and unpacks it exactly once" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
        .single_file = true,
    }, null);
    defer result.deinit();

    // The folder bundle is still built: the single file is made from it.
    try expect(has(result.root, &.{ "game", "project.json" }));
    const single = result.single_file.?;
    try expect(std.mem.endsWith(u8, single.path, "My Game-single" ++ [_]u8{std.fs.path.sep} ++ "My Game.exe"));

    // executable + payload + trailer, and the executable image is untouched.
    const stat = try std.Io.Dir.cwd().statFile(io, single.path, .{});
    try expectEqual(single.total_bytes, stat.size);
    try expectEqual(fake_executable_contents.len + single.payload_bytes + single_file.tail_len, stat.size);
    var head: [fake_executable_contents.len]u8 = undefined;
    const opened = try std.Io.Dir.cwd().openFile(io, single.path, .{});
    defer opened.close(io);
    try expectEqual(head.len, try opened.readPositionalAll(io, &head, 0));
    try expectEqualStrings(fake_executable_contents, &head);

    // Unpack it the way a launched game does, into a games folder of our own.
    const games = try sandbox.sub("games");
    defer allocator.free(games);
    var payload = try Payload.open(single.path);
    defer payload.close();

    var first = try single_file.prepareIn(allocator, io, &payload.reader, payload.trailer, single.path, games);
    defer first.deinit();
    try expect(first.extracted);
    try expectEqualStrings(&single.id, first.id());
    try expect(std.mem.endsWith(u8, first.dir, single.id[0..]));
    try expect(has(first.dir, &.{launch.file_name}));
    try expect(has(first.dir, &.{ "game", "project.json" }));
    try expect(has(first.dir, &.{ "game", "scenes", "main.json" }));
    try expect(has(first.dir, &.{ "game", "scripts", "hello.lua" }));
    try expect(has(first.dir, &.{single_file.marker_name}));

    // What was unpacked is an ordinary folder bundle: the launcher rule needs
    // no single-file case at all.
    var found = (try launch.findIn(allocator, io, first.dir)).?;
    defer found.deinit(allocator);
    try expectEqualStrings("My Game", found.config().title);

    // Second start: the marker matches, so nothing is written again.
    var second = try single_file.prepareIn(allocator, io, &payload.reader, payload.trailer, single.path, games);
    defer second.deinit();
    try expect(!second.extracted);
    try expectEqual(@as(usize, 0), second.files);
    try expectEqualStrings(first.dir, second.dir);
}

test "a half-written extraction is done again" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);
    const games = try sandbox.sub("games");
    defer allocator.free(games);

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
        .single_file = true,
    }, null);
    defer result.deinit();
    const single = result.single_file.?;

    var payload = try Payload.open(single.path);
    defer payload.close();
    var first = try single_file.prepareIn(allocator, io, &payload.reader, payload.trailer, single.path, games);
    const dir = try allocator.dupe(u8, first.dir);
    defer allocator.free(dir);
    first.deinit();

    // No marker (the machine died mid-unpack), and a file that was only begun.
    const marker = try joinPath(&.{ dir, single_file.marker_name });
    defer allocator.free(marker);
    try std.Io.Dir.cwd().deleteFile(io, marker);
    const scene = try joinPath(&.{ dir, "game", "scenes", "main.json" });
    defer allocator.free(scene);
    const whole = try std.Io.Dir.cwd().readFileAlloc(io, scene, allocator, .limited(1 << 20));
    defer allocator.free(whole);
    try writeInto(dir, &.{ "game", "scenes", "main.json" }, "{");

    var again = try single_file.prepareIn(allocator, io, &payload.reader, payload.trailer, single.path, games);
    defer again.deinit();
    try expect(again.extracted);
    const mended = try std.Io.Dir.cwd().readFileAlloc(io, scene, allocator, .limited(1 << 20));
    defer allocator.free(mended);
    try expectEqualStrings(whole, mended);
    try expect(has(dir, &.{single_file.marker_name}));
}

test "packing an executable that already carries a payload replaces it" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);

    var first = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
        .single_file = true,
    }, null);
    const first_total = first.single_file.?.total_bytes;
    const first_id = first.single_file.?.id;
    const already_packed = try allocator.dupe(u8, first.single_file.?.path);
    defer allocator.free(already_packed);
    first.deinit();

    // Build again, this time copying the packed executable as the launcher.
    const out_dir = try sandbox.sub("out");
    defer allocator.free(out_dir);
    var second = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .out_dir = out_dir,
        .executable = already_packed,
        .customize_windows_executable = false,
        .single_file = true,
    }, null);
    defer second.deinit();

    // The payload was replaced, not stacked: the same size, not twice it.
    try expectEqual(first_total, second.single_file.?.total_bytes);
    try expectEqualStrings(&first_id, &second.single_file.?.id);
}

// ─── A shipped game is read-only ─────────────────────────────────────────────

test "a project opened without side files writes nothing under itself" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    const executable = try sandbox.fakeExecutable();
    defer allocator.free(executable);

    var result = try bundle.build(.{
        .allocator = allocator,
        .io = io,
        .project_dir = project_dir,
        .executable = executable,
        .customize_windows_executable = false,
    }, null);
    defer result.deinit();
    const game_root = try joinPath(&.{ result.root, bundle.game_dir });
    defer allocator.free(game_root);

    const before = try treeDigest(game_root);
    defer allocator.free(before);

    // What a launched game does: open the bundle's project read-only.
    var project = try project_mod.Project.openWith(allocator, game_root, .{ .side_files = false });
    defer project.deinit();
    try expectError(error.ReadOnlyProject, project.writeFile("scenes/injected.json", "{}"));
    try expectError(error.ReadOnlyProject, project.writeAgentFiles(4141));

    const after = try treeDigest(game_root);
    defer allocator.free(after);
    try expectEqualStrings(before, after);
    try expect(!has(game_root, &.{".zigame"}));

    // The default is still to write: opening it again exports the schema.
    var writable = try project_mod.Project.openWith(allocator, game_root, .{});
    defer writable.deinit();
    try expect(has(game_root, &.{ ".zigame", "schema" }));
}

test "the process-wide default makes every open read-only" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const project_dir = try sandbox.project("My Game");
    defer allocator.free(project_dir);
    // Remove what `create` wrote so the export has something to prove.
    const cache = try joinPath(&.{ project_dir, ".zigame" });
    defer allocator.free(cache);
    try std.Io.Dir.cwd().deleteTree(io, cache);

    project_mod.setSideFilesDefault(false);
    defer project_mod.setSideFilesDefault(true);
    var project = try project_mod.Project.open(allocator, project_dir);
    defer project.deinit();
    try expect(!project.side_files);
    try expect(!has(project_dir, &.{".zigame"}));
}

// ─── Helpers ─────────────────────────────────────────────────────────────────

const fake_executable_contents = "MZ this stands in for the zigame binary";

/// A fresh temp directory plus its absolute path (the pattern from
/// `project/project_tests.zig`).
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        sandbox.len = try sandbox.tmp.dir.realPath(std.testing.io, &sandbox.buffer);
        return sandbox;
    }

    fn path(self: *const Sandbox) []const u8 {
        return self.buffer[0..self.len];
    }

    /// An absolute path under the sandbox. Caller frees.
    fn sub(self: *const Sandbox, rel: []const u8) ![]u8 {
        return joinPath(&.{ self.path(), rel });
    }

    /// A sandbox3d project with a script, an asset and the folders a bundle
    /// must leave behind. Returns its directory (caller frees).
    fn project(self: *const Sandbox, project_name: []const u8) ![]u8 {
        const dir = try self.sub("project");
        errdefer allocator.free(dir);
        var created = try project_mod.Project.createWithOptions(allocator, dir, "sandbox3d", project_name, .{ .git = false });
        created.deinit();
        try writeInto(dir, &.{ "scripts", "hello.lua" }, "function on_start() end\n");
        try writeInto(dir, &.{ "assets", "note.txt" }, "an asset\n");
        // The workshop: version control and an earlier bundle.
        try writeInto(dir, &.{ ".git", "config" }, "[core]\n");
        try writeInto(dir, &.{ "dist", "Old Build", "Old Build.exe" }, "stale\n");
        return dir;
    }

    /// The stand-in for the running binary (tests must not copy 40 MB).
    fn fakeExecutable(self: *const Sandbox) ![]u8 {
        const path_buffer = try self.sub("zigame.exe");
        errdefer allocator.free(path_buffer);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path_buffer, .data = fake_executable_contents });
        return path_buffer;
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }
};

fn joinPath(parts: []const []const u8) ![]u8 {
    return std.fs.path.join(allocator, parts);
}

/// Write `contents` at `root/parts…`, creating parent directories.
fn writeInto(root: []const u8, parts: []const []const u8, contents: []const u8) !void {
    var joined: std.ArrayList([]const u8) = .empty;
    defer joined.deinit(allocator);
    try joined.append(allocator, root);
    try joined.appendSlice(allocator, parts);
    const path = try std.fs.path.join(allocator, joined.items);
    defer allocator.free(path);
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = contents });
}

/// Whether `root/parts…` exists.
fn has(root: []const u8, parts: []const []const u8) bool {
    var joined: std.ArrayList([]const u8) = .empty;
    defer joined.deinit(allocator);
    joined.append(allocator, root) catch return false;
    joined.appendSlice(allocator, parts) catch return false;
    const path = std.fs.path.join(allocator, joined.items) catch return false;
    defer allocator.free(path);
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Parse the launch file of a built bundle.
fn readLaunch(root: []const u8) !std.json.Parsed(launch.Config) {
    const path = try joinPath(&.{ root, launch.file_name });
    defer allocator.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(launch.max_bytes));
    defer allocator.free(bytes);
    return launch.parse(allocator, bytes);
}

/// A packed single-file game opened for reading: the file, a buffer of its own
/// and the trailer that says where the payload starts.
const Payload = struct {
    file: std.Io.File,
    buffer: []u8,
    reader: std.Io.File.Reader,
    trailer: single_file.Trailer,

    fn open(path: []const u8) !Payload {
        const buffer = try allocator.alloc(u8, 64 * 1024);
        errdefer allocator.free(buffer);
        const file = try std.Io.Dir.cwd().openFile(io, path, .{});
        errdefer file.close(io);
        var payload = Payload{
            .file = file,
            .buffer = buffer,
            .reader = file.reader(io, buffer),
            .trailer = undefined,
        };
        payload.trailer = (try single_file.readTrailer(&payload.reader)).?;
        return payload;
    }

    fn close(self: *Payload) void {
        self.file.close(io);
        allocator.free(self.buffer);
    }
};

/// A stable description of a directory tree: one sorted line per entry, with
/// the size and SHA-256 of every file. Two trees are byte-identical when their
/// descriptions match — which is how "the bundle did not mutate itself" is
/// proved rather than asserted. Caller frees.
fn treeDigest(root: []const u8) ![]u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, io);

    var lines: std.ArrayList([]u8) = .empty;
    defer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => try lines.append(allocator, try std.fmt.allocPrint(allocator, "{s}/\n", .{entry.path})),
            .file => {
                const bytes = try entry.dir.readFileAlloc(io, entry.basename, allocator, .limited(1 << 24));
                defer allocator.free(bytes);
                var digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
                try lines.append(allocator, try std.fmt.allocPrint(allocator, "{s} {d} {x}\n", .{ entry.path, bytes.len, digest }));
            },
            else => try lines.append(allocator, try std.fmt.allocPrint(allocator, "{s} ?\n", .{entry.path})),
        }
    }
    std.mem.sort([]u8, lines.items, {}, lessThanLine);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (lines.items) |line| try out.appendSlice(allocator, line);
    return out.toOwnedSlice(allocator);
}

fn lessThanLine(_: void, left: []u8, right: []u8) bool {
    return std.mem.lessThan(u8, left, right);
}
