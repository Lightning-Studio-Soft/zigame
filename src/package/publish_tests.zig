//! The pure halves of `/publish`: version bumps, the
//! changelog made of checkpoint captions, the share zip, and the butler door.
//! Core tier: no GPU, no network — butler is a script that records its argv.
const std = @import("std");
const builtin = @import("builtin");
const publish_version = @import("publish_version.zig");
const publish_changelog = @import("publish_changelog.zig");
const publish_zip = @import("publish_zip.zig");
const butler = @import("publish_butler.zig");
const update = @import("update.zig");
const fixture = @import("../ops/gate14/fixture.zig");
const open_files = @import("../harness/open_files.zig");
const stand_in = @import("../util/stand_in_testing.zig");

const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

// ─── Version bumps ───────────────────────────────────────────────────────────

test "a bump moves the version the way npm's semver.inc does" {
    const rows = [_]struct { from: []const u8, patch: []const u8, minor: []const u8, major: []const u8 }{
        .{ .from = "0.0.0", .patch = "0.0.1", .minor = "0.1.0", .major = "1.0.0" },
        .{ .from = "", .patch = "0.0.1", .minor = "0.1.0", .major = "1.0.0" },
        .{ .from = "1.2.3", .patch = "1.2.4", .minor = "1.3.0", .major = "2.0.0" },
        .{ .from = "1.2", .patch = "1.2.1", .minor = "1.3.0", .major = "2.0.0" },
        .{ .from = "7", .patch = "7.0.1", .minor = "7.1.0", .major = "8.0.0" },
        .{ .from = "1.2.3-beta.1", .patch = "1.2.3", .minor = "1.3.0", .major = "2.0.0" },
        .{ .from = "1.2.0-rc.1", .patch = "1.2.0", .minor = "1.2.0", .major = "2.0.0" },
        .{ .from = "2.0.0-rc.1", .patch = "2.0.0", .minor = "2.0.0", .major = "2.0.0" },
        .{ .from = "1.2.3+build.9", .patch = "1.2.4", .minor = "1.3.0", .major = "2.0.0" },
        .{ .from = "1.2.3.4", .patch = "1.2.4", .minor = "1.3.0", .major = "2.0.0" },
    };
    for (rows) |row| {
        const next = publish_version.Next.of(row.from);
        try expectEqualStrings(row.patch, next.patch());
        try expectEqualStrings(row.minor, next.minor());
        try expectEqualStrings(row.major, next.major());
        // Every bump is newer than where it came from, by the updater's rule.
        if (row.from.len > 0) try expect(update.isNewer(next.patch(), row.from));
    }
    var buffer: [publish_version.max_len]u8 = undefined;
    try expectEqualStrings("1.2.3-beta.1", publish_version.bump(&buffer, "1.2.3-beta.1", .none));
}

// ─── The changelog ───────────────────────────────────────────────────────────

test "the changelog is the captions since the last release, oldest first, net of undo and redo" {
    // Newest first, as `history` lists them.
    const log = [_]publish_changelog.Entry{
        .{ .id = "9", .subject = "edit: Release 1.0.1" },
        .{ .id = "8", .subject = "Reapply \"agent: Added a boss\"" },
        .{ .id = "7", .subject = "Revert \"agent: Added a boss\"" },
        .{ .id = "6", .subject = "agent: Added a boss" },
        // Kept for Undo by `remove_file`: no change to the game.
        .{ .id = "5b", .subject = "agent: Kept ui/old.json before removing it" },
        .{ .id = "5", .subject = "Revert \"edit: Moved Cube\"" },
        .{ .id = "4", .subject = "edit: Moved Cube" },
        .{ .id = "3", .subject = "edit: Publish settings: windows, linux" },
        .{ .id = "2", .subject = "edit: Made the ball red" },
        .{ .id = "1", .subject = "edit: Made the ball red" },
        .{ .id = "0", .subject = "Initial commit" },
    };
    const list = try publish_changelog.captions(allocator, &log);
    defer allocator.free(list);
    try expectEqual(@as(usize, 2), list.len);
    try expectEqualStrings("Made the ball red", list[0]);
    try expectEqualStrings("Added a boss", list[1]);
}

test "the changelog does not list what a rollback rolled back past" {
    const log = [_]publish_changelog.Entry{
        .{ .id = "e", .subject = "agent: Added a door" },
        .{ .id = "d", .subject = "rollback: to a - Added a key", .rollback_of = "a" },
        .{ .id = "c", .subject = "agent: Broke everything" },
        .{ .id = "b", .subject = "agent: Broke it more" },
        .{ .id = "a", .subject = "agent: Added a key" },
    };
    const list = try publish_changelog.captions(allocator, &log);
    defer allocator.free(list);
    try expectEqual(@as(usize, 2), list.len);
    try expectEqualStrings("Added a key", list[0]);
    try expectEqualStrings("Added a door", list[1]);

    // …and nothing the strip greys (a rollback at HEAD).
    const greyed = [_]publish_changelog.Entry{
        .{ .id = "b", .subject = "agent: Undone by a rollback", .newer_than_current = true },
        .{ .id = "a", .subject = "agent: Kept" },
    };
    const kept = try publish_changelog.captions(allocator, &greyed);
    defer allocator.free(kept);
    try expectEqual(@as(usize, 1), kept.len);
    try expectEqualStrings("Kept", kept[0]);
}

test "a section, the updater's notes, and CHANGELOG.md with the newest release on top" {
    const section = try publish_changelog.section(allocator, "1.0.1", &.{ "Added a coin", "Two\nlines" });
    defer allocator.free(section);
    try expectEqualStrings("## 1.0.1\n\n- Added a coin\n- Two lines\n", section);
    const empty = try publish_changelog.section(allocator, "1.0.2", &.{});
    defer allocator.free(empty);
    try expectEqualStrings("## 1.0.2\n\n- No recorded changes.\n", empty);
    const notes = try publish_changelog.notes(allocator, &.{ "A", "B" });
    defer allocator.free(notes);
    try expectEqualStrings("- A\n- B", notes);

    const first = try publish_changelog.prepend(allocator, "", "1.0.0", "## 1.0.0\n\n- A\n");
    defer allocator.free(first);
    try expectEqualStrings("# Changelog\n\n## 1.0.0\n\n- A\n", first);
    const second = try publish_changelog.prepend(allocator, first, "1.0.1", "## 1.0.1\n\n- B\n");
    defer allocator.free(second);
    try expectEqualStrings("# Changelog\n\n## 1.0.1\n\n- B\n\n## 1.0.0\n\n- A\n", second);
    // A publish retried after a failed build replaces its own section.
    const retried = try publish_changelog.prepend(allocator, second, "1.0.1", "## 1.0.1\n\n- B\n- C\n");
    defer allocator.free(retried);
    try expectEqualStrings("# Changelog\n\n## 1.0.1\n\n- B\n- C\n\n## 1.0.0\n\n- A\n", retried);
    // A person's own title and intro stay where they wrote them.
    const own = try publish_changelog.prepend(allocator, "# My game\n\nWhat changed.\n", "0.1.0", "## 0.1.0\n\n- X\n");
    defer allocator.free(own);
    try expectEqualStrings("# My game\n\nWhat changed.\n\n## 0.1.0\n\n- X\n", own);
}

// ─── The share zip ───────────────────────────────────────────────────────────

fn sandboxPath(tmp: *std.testing.TmpDir, buffer: *[Dir.max_path_bytes]u8) ![]const u8 {
    const length = try tmp.dir.realPath(io, buffer);
    return buffer[0..length];
}

test "a share zip holds the bundle under its name, unzips byte for byte, and zips the same twice" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const root = try sandboxPath(&tmp, &buffer);
    const bundle = try std.fs.path.join(allocator, &.{ root, "My Game" });
    defer allocator.free(bundle);
    try tmp.dir.createDirPath(io, "My Game/game/scenes");
    const launcher_bytes = compressibleLauncher();
    try tmp.dir.writeFile(io, .{ .sub_path = "My Game/My Game.exe", .data = &launcher_bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "My Game/zigame-launch.json", .data = "{\"zigame_launch\":1}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "My Game/game/scenes/main.json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "My Game/game/empty.txt", .data = "" });

    for ([_]publish_zip.Level{ .deflate, .store }) |level| {
        const zip_path = try std.fs.path.join(allocator, &.{ root, if (level == .deflate) "deflate.zip" else "store.zip" });
        defer allocator.free(zip_path);
        const result = try publish_zip.write(allocator, io, bundle, zip_path, .{ .prefix = "My Game", .executable_name = "My Game.exe", .level = level });
        try expectEqual(@as(usize, 4), result.files);
        if (level == .deflate) try expect(result.file_bytes < result.content_bytes);

        // std.zip reads it back: names, then the bytes.
        const out_dir_name = if (level == .deflate) "out-deflate" else "out-store";
        try tmp.dir.createDirPath(io, out_dir_name);
        var out_dir = try tmp.dir.openDir(io, out_dir_name, .{});
        defer out_dir.close(io);
        const zip_file = try Dir.cwd().openFile(io, zip_path, .{});
        defer zip_file.close(io);
        var read_buffer: [4096]u8 = undefined;
        var reader = zip_file.reader(io, &read_buffer);
        try std.zip.extract(out_dir, &reader, .{});
        const launcher = try out_dir.readFileAlloc(io, "My Game/My Game.exe", allocator, .limited(1 << 20));
        defer allocator.free(launcher);
        try expectEqualStrings(&launcher_bytes, launcher);
        const scene = try out_dir.readFileAlloc(io, "My Game/game/scenes/main.json", allocator, .limited(1 << 20));
        defer allocator.free(scene);
        try expectEqualStrings("{}", scene);

        // The launcher is 0755 in the Unix attributes, the rest 0644.
        const bytes = try Dir.cwd().readFileAlloc(io, zip_path, allocator, .limited(1 << 20));
        defer allocator.free(bytes);
        const central = std.mem.indexOf(u8, bytes, "PK\x01\x02") orelse return error.NoCentralDirectory;
        var offset = central;
        var executables: usize = 0;
        while (std.mem.startsWith(u8, bytes[offset..], "PK\x01\x02")) {
            const name_len = std.mem.readInt(u16, bytes[offset + 28 ..][0..2], .little);
            const attributes = std.mem.readInt(u32, bytes[offset + 38 ..][0..4], .little);
            const name = bytes[offset + 46 ..][0..name_len];
            const mode = attributes >> 16;
            if (std.mem.eql(u8, name, "My Game/My Game.exe")) {
                try expectEqual(@as(u32, 0o100755), mode);
                executables += 1;
            } else try expectEqual(@as(u32, 0o100644), mode);
            offset += 46 + name_len;
        }
        try expectEqual(@as(usize, 1), executables);

        // Deterministic: the same bundle zips to the same bytes.
        const again_path = try std.fmt.allocPrint(allocator, "{s}.again", .{zip_path});
        defer allocator.free(again_path);
        _ = try publish_zip.write(allocator, io, bundle, again_path, .{ .prefix = "My Game", .executable_name = "My Game.exe", .level = level });
        const again = try Dir.cwd().readFileAlloc(io, again_path, allocator, .limited(1 << 20));
        defer allocator.free(again);
        try expectEqualSlices(bytes, again);
    }
}

/// "MZ" then "launcher " 500 times: a stand-in that deflates well. (Array
/// repetition, `**`, is gone from the pinned Zig.)
fn compressibleLauncher() [2 + 9 * 500]u8 {
    var bytes: [2 + 9 * 500]u8 = undefined;
    @memcpy(bytes[0..2], "MZ");
    for (0..500) |index| @memcpy(bytes[2 + 9 * index ..][0..9], "launcher ");
    return bytes;
}

fn expectEqualSlices(expected: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualSlices(u8, expected, actual);
}

// ─── butler ──────────────────────────────────────────────────────────────────

test "a butler that is over leaves nothing open" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    try open_files.expectNoneKept(8, try stand_in.path(arena_state.allocator(), io), struct {
        fn run(path: []const u8) !void {
            const running = try butler.Running.start(allocator, &.{ path, "ends", "0" });
            defer running.destroy();
            running.wait();
            try expectEqual(butler.Status.exited, running.poll().status);
        }
    }.run);
}

test "butler is found by the path given, then ZIGAME_BUTLER, then PATH, and nowhere else" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const root = try sandboxPath(&tmp, &buffer);
    const on_path = try std.fs.path.join(allocator, &.{ root, "on-path" });
    defer allocator.free(on_path);
    const fake = try fixture.writeFakeButler(allocator, on_path);
    defer allocator.free(fake);
    const elsewhere_dir = try std.fs.path.join(allocator, &.{ root, "elsewhere" });
    defer allocator.free(elsewhere_dir);
    const configured = try fixture.writeFakeButler(allocator, elsewhere_dir);
    defer allocator.free(configured);

    const empty_path = try std.fs.path.join(allocator, &.{ root, "empty" });
    defer allocator.free(empty_path);
    try Dir.cwd().createDirPath(io, empty_path);
    try expectEqual(@as(?[]u8, null), try butler.find(allocator, io, .{ .path = empty_path }, null));

    const found = (try butler.find(allocator, io, .{ .path = on_path }, null)).?;
    defer allocator.free(found);
    try expectEqualStrings(fake, found);
    const by_variable = (try butler.find(allocator, io, .{ .path = on_path, .configured = configured }, null)).?;
    defer allocator.free(by_variable);
    try expectEqualStrings(configured, by_variable);
    const explicit = (try butler.find(allocator, io, .{ .path = on_path, .configured = configured }, fake)).?;
    defer allocator.free(explicit);
    try expectEqualStrings(fake, explicit);
    // A named path that is not a file falls through to the next place.
    const missing = try std.fs.path.join(allocator, &.{ root, "nope", "butler.exe" });
    defer allocator.free(missing);
    const fallen = (try butler.find(allocator, io, .{ .path = on_path }, missing)).?;
    defer allocator.free(fallen);
    try expectEqualStrings(fake, fallen);
}

test "logged in is an API key in the environment or butler login's credentials file, and an empty file is no login" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const home = try sandboxPath(&tmp, &buffer);
    const env = butler.Env{ .home = home };
    try expect(!(try butler.loggedIn(allocator, io, env)));
    try expect(try butler.loggedIn(allocator, io, .{ .home = home, .api_key = "abc" }));
    const path = (try butler.credentialsPath(allocator, env)).?;
    defer allocator.free(path);
    // butler creates the file, then writes the key: an empty one is a login
    // still being written — or none, which butler itself treats so.
    try Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "" });
    try expect(!(try butler.loggedIn(allocator, io, env)));
    try fixture.writeCredentials(allocator, env);
    try expect(try butler.loggedIn(allocator, io, env));
    try expect(std.mem.endsWith(u8, path, "butler_creds"));
    try expect(std.mem.indexOf(u8, path, "itch") != null);
    if (builtin.os.tag == .macos) {
        const expected = try std.fs.path.join(allocator, &.{ home, "Library", "Application Support", "itch", "butler_creds" });
        defer allocator.free(expected);
        try expectEqualStrings(expected, path);
    }
    try expectEqual(@as(?[]u8, null), try butler.credentialsPath(allocator, .{}));
}

test "a push is butler push <file> <user/game>:<channel> --userversion <version> --json, it names its build, and a failing butler is a failed push" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const root = try sandboxPath(&tmp, &buffer);
    const fake = try fixture.writeFakeButler(allocator, root);
    defer allocator.free(fake);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = try std.fs.path.join(arena, &.{ root, "Gate14.exe" });
    const argv = try butler.pushArgv(arena, fake, file, "tester/gate-14", "windows", "1.0.0");
    try expectEqual(@as(usize, 7), argv.len);
    try expectEqualStrings("tester/gate-14:windows", argv[3]);
    try expectEqualStrings("--json", argv[6]);

    const pushed = try butler.run(allocator, io, argv);
    defer allocator.free(pushed.output);
    try expect(pushed.ok);
    try expectEqual(@as(?u32, 0), pushed.exit_code);
    // butler's `buildCreated` / `result`, read from its JSON lines.
    try expectEqual(@as(?u64, fixture.fake_build_id), pushed.build_id);
    try expect(std.mem.indexOf(u8, pushed.output, "pushing first build") != null);
    const calls = try fixture.butlerCalls(allocator, root);
    defer allocator.free(calls);
    const expected = try std.fmt.allocPrint(allocator, "push {s} tester/gate-14:windows --userversion 1.0.0 --json\n", .{file});
    defer allocator.free(expected);
    try expectEqualStrings(expected, calls);

    // A butler that refuses (not logged in after all, a page that is not
    // yours) is a push that failed, with its words in the output.
    const failing_dir = try std.fs.path.join(allocator, &.{ root, "failing" });
    defer allocator.free(failing_dir);
    const failing = try writeFailingButler(failing_dir);
    defer allocator.free(failing);
    const refused_argv = try butler.pushArgv(arena, failing, file, "tester/gate-14", "windows", "1.0.0");
    const refused = try butler.run(allocator, io, refused_argv);
    defer allocator.free(refused.output);
    try expect(!refused.ok);
    try expectEqual(@as(?u32, 3), refused.exit_code);
    try expect(std.mem.indexOf(u8, refused.output, "invalid key") != null);
}

test "butler's lines are read for progress, the build, its error and the login link" {
    // With --json (the shapes butler 15.x prints: Go's json.Marshal of a
    // map, keys in order, `&` escaped).
    try expectEqual(butler.Heard{ .progress = 0.5 }, butler.readLine("{\"bps\":1000,\"eta\":1,\"progress\":0.5,\"time\":1790000000,\"type\":\"progress\"}"));
    try expectEqual(butler.Heard{ .build = 1401 }, butler.readLine("{\"buildId\":1401,\"channel\":\"windows\",\"time\":1790000000,\"type\":\"buildCreated\"}"));
    try expectEqual(butler.Heard{ .build = 77 }, butler.readLine("{\"time\":1,\"type\":\"result\",\"value\":{\"buildId\":77,\"channel\":\"html5\",\"dryRun\":false,\"reason\":\"\",\"skipped\":false}}"));
    switch (butler.readLine("{\"message\":\"invalid key\\ngithub.com/itchio/butler/stack...\",\"time\":1,\"type\":\"error\"}")) {
        .failed => |words| try expectEqualStrings("invalid key", words),
        else => return error.NotAFailure,
    }
    switch (butler.readLine("{\"level\":\"info\",\"message\":\"For channel `windows`: last build is 12, downloading its signature\",\"time\":1,\"type\":\"log\"}")) {
        .said => |words| try expect(std.mem.startsWith(u8, words, "For channel")),
        else => return error.NotSaid,
    }
    try expectEqual(butler.Heard.quiet, butler.readLine("{\"level\":\"debug\",\"message\":\"x\",\"type\":\"log\"}"));
    // Without --json: the login's link, Go's log prefix and all, and a
    // "bailing out" on stderr.
    switch (butler.readLine("2026/09/27 08:45:00 " ++ fixture.fake_login_link)) {
        .link => |link| try expectEqualStrings(fixture.fake_login_link, link),
        else => return error.NoLink,
    }
    switch (butler.readLine("bailing out: No credentials and stdin is not a terminal - terminating.")) {
        .failed => |words| try expect(std.mem.startsWith(u8, words, "No credentials")),
        else => return error.NotAFailure,
    }
    var out: [64]u8 = undefined;
    try expectEqualStrings("a&b \"c\"", butler.unescape(&out, "a\\u0026b \\\"c\\\""));
    // What the sheet draws is valid UTF-8, never cut inside a character.
    try expectEqualStrings("ok?", butler.keepText(&out, "ok\xff"));
    try expectEqualStrings("é", butler.keepText(out[0..3], "éé"));
}

test "butler installed by Connect is found in the tools folder, after PATH" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const root = try sandboxPath(&tmp, &buffer);
    const tools = try std.fs.path.join(allocator, &.{ root, "tools" });
    defer allocator.free(tools);
    const installed_dir = try std.fs.path.join(allocator, &.{ tools, "butler" });
    defer allocator.free(installed_dir);
    const installed = try fixture.writeFakeButler(allocator, installed_dir);
    defer allocator.free(installed);
    const on_path_dir = try std.fs.path.join(allocator, &.{ root, "on-path" });
    defer allocator.free(on_path_dir);
    const empty = try std.fs.path.join(allocator, &.{ root, "empty" });
    defer allocator.free(empty);
    try Dir.cwd().createDirPath(io, empty);

    const found = (try butler.find(allocator, io, .{ .path = empty, .tools_dir = tools }, null)).?;
    defer allocator.free(found);
    try expectEqualStrings(installed, found);
    // A butler of the person's own on PATH wins over the one Connect put in.
    const own = try fixture.writeFakeButler(allocator, on_path_dir);
    defer allocator.free(own);
    const preferred = (try butler.find(allocator, io, .{ .path = on_path_dir, .tools_dir = tools }, null)).?;
    defer allocator.free(preferred);
    try expectEqualStrings(own, preferred);
}

fn writeFailingButler(dir: []const u8) ![]u8 {
    try Dir.cwd().createDirPath(io, dir);
    if (builtin.os.tag == .windows) {
        const path = try std.fs.path.join(allocator, &.{ dir, "butler.cmd" });
        try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "@echo off\r\necho invalid key 1>&2\r\nexit /b 3\r\n" });
        return path;
    }
    const path = try std.fs.path.join(allocator, &.{ dir, "butler" });
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "#!/bin/sh\necho invalid key >&2\nexit 3\n" });
    var directory = try Dir.cwd().openDir(io, dir, .{});
    defer directory.close(io);
    try directory.setFilePermissions(io, "butler", @fromBackingInt(@intCast(0o755)), .{});
    return path;
}
