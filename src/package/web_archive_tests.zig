//! Tests for `game.tar` (`web_archive.zig`): what the web build hands the page. Read back with
//! the engine's own ustar reader here; `node tools/web/page-tests.mjs` reads the same bytes with
//! the page's reader.
const std = @import("std");
const web_archive = @import("web_archive.zig");
const archive = @import("archive.zig");
const carried_files = @import("../project/carried_files.zig");

const io = std.testing.io;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const launch_json = "{\n  \"zigame_launch\": 1,\n  \"project\": \"game\",\n  \"title\": \"Web Test\"\n}\n";

/// A project with the files a game carries and every kind of workshop entry it must not.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    root_len: usize = 0,

    fn init() !Fixture {
        var fixture: Fixture = .{ .tmp = std.testing.tmpDir(.{}) };
        fixture.root_len = try fixture.tmp.dir.realPath(io, &fixture.root_buffer);
        const files = [_][2][]const u8{
            .{ "project/project.json", "{\"name\":\"Web Test\",\"engine\":\"0.1.0\",\"default_scene\":\"scenes/main.json\"}" },
            .{ "project/scenes/main.json", "{\"entities\":[]}" },
            .{ "project/scripts/player.lua", "function on_update() end\n" },
            .{ "project/assets/sprites/hero.png", "not really a png" },
            .{ "project/assets/empty.txt", "" },
            // Byte order puts `Z` before `b`; NTFS and a case-folding listing do not.
            .{ "project/assets/b.txt", "lower" },
            .{ "project/assets/Z.txt", "upper" },
            // The workshop, top level:
            .{ "project/.git/config", "[core]\n" },
            .{ "project/.zigame/agent.json", "{}" },
            .{ "project/dist/Old/Old.exe", "stale" },
            .{ "project/.claude/CLAUDE.md", "guide" },
            .{ "project/AGENTS.md", "guide" },
            .{ "project/.mcp.json", "{}" },
            .{ "project/.github/workflows/zigame-publish.yml", "on: push" },
            // …anywhere: a certificate with its private key, and the art's sources.
            .{ "project/certs/studio.PFX", "private key" },
            .{ "project/assets/studio.p12", "private key" },
            .{ "project/art/hero.blend", "a source" },
            .{ "project/art/hero.blend1", "its backup" },
            .{ "project/art/hero.blend.png", "a picture is the game's" },
            .{ "project/replays/bug.replay.perf.json", "the machine it was played on" },
            .{ "project/data/engine.perf.json", "a table of the game's own" },
            // …a file or a folder where tools keep their keys, but not the one that says which there are.
            .{ "project/.env", "API_KEY=for this person alone" },
            .{ "project/scripts/.env.local", "API_KEY=for this person alone" },
            .{ "project/server/.env/keys.txt", "API_KEY=for this person alone" },
            .{ "project/tests/.env.example", "API_KEY=" },
            // …and nested, where only `.zigame` and `.git` are the workshop's:
            .{ "project/assets/.zigame/thumb.png", "cache" },
            .{ "project/scripts/.git/HEAD", "ref" },
            .{ "project/assets/dist/level.txt", "a folder called dist below the top is the game's" },
            // Players' saves the project is checked against go to no other player; a folder of
            // that name anywhere else is the game's.
            .{ "project/tests/saves/one-player.json", "{\"zigame_save\":1}" },
            .{ "project/tests/title.lua", "test('it starts', function() end)\n" },
            .{ "project/assets/saves/first-level.json", "{}" },
        };
        for (files) |file| try fixture.write(file[0], file[1]);
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
    }

    fn write(self: *Fixture, rel: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(rel)) |parent| try self.tmp.dir.createDirPath(io, parent);
        try self.tmp.dir.writeFile(io, .{ .sub_path = rel, .data = data });
    }

    /// An absolute path under the fixture (caller frees).
    fn path(self: *const Fixture, rel: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.root_buffer[0..self.root_len], rel });
    }
};

const Entry = struct { path: []u8, data: []u8 };

/// Every entry of the archive at `path`, in order (caller frees with `freeEntries`).
fn readEntries(path: []const u8) ![]Entry {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var file_reader = file.reader(io, &buffer);
    var reader = archive.Reader{ .in = &file_reader.interface };
    var entries: std.ArrayList(Entry) = .empty;
    errdefer freeEntries(entries.items);
    defer entries.deinit(allocator);
    while (try reader.next()) |entry| {
        try expectEqual(archive.Kind.file, entry.kind);
        const entry_path = try allocator.dupe(u8, entry.path);
        errdefer allocator.free(entry_path);
        var contents: std.Io.Writer.Allocating = .init(allocator);
        defer contents.deinit();
        try reader.streamEntry(&contents.writer);
        try entries.append(allocator, .{ .path = entry_path, .data = try contents.toOwnedSlice() });
    }
    return entries.toOwnedSlice(allocator);
}

fn freeEntries(entries: []Entry) void {
    for (entries) |entry| {
        allocator.free(entry.path);
        allocator.free(entry.data);
    }
}

fn build(fixture: *const Fixture, out_name: []const u8, exclude: []const []const u8) !web_archive.Result {
    const project = try fixture.path("project");
    defer allocator.free(project);
    const out = try fixture.path(out_name);
    defer allocator.free(out);
    return web_archive.write(.{ .allocator = allocator, .io = io, .project_dir = project, .launch_json = launch_json, .out_path = out, .exclude = exclude, .rule = .{} });
}

test "game.tar holds the launch file first, then exactly the game's files under game/, sorted" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const result = try build(&fixture, "game.tar", &.{});
    const out = try fixture.path("game.tar");
    defer allocator.free(out);
    const entries = try readEntries(out);
    defer {
        freeEntries(entries);
        allocator.free(entries);
    }
    const expected = [_][]const u8{
        "zigame-launch.json",
        "game/art/hero.blend.png",
        "game/assets/Z.txt",
        "game/assets/b.txt",
        "game/assets/dist/level.txt",
        "game/assets/empty.txt",
        "game/assets/saves/first-level.json",
        "game/assets/sprites/hero.png",
        "game/data/engine.perf.json",
        "game/project.json",
        "game/scenes/main.json",
        "game/scripts/player.lua",
        "game/tests/.env.example",
        "game/tests/title.lua",
    };
    try expectEqual(expected.len, entries.len);
    for (expected, entries) |want, entry| try expectEqualStrings(want, entry.path);
    try expectEqualStrings(launch_json, entries[0].data);
    try expectEqualStrings("upper", entries[2].data);
    try expectEqualStrings("function on_update() end\n", entries[11].data);
    try expectEqual(expected.len, result.files);
    const stat = try std.Io.Dir.cwd().statFile(io, out, .{});
    try expectEqual(stat.size, result.archive_bytes);
}

test "what a project's download is counted by is what game.tar carries of it, file for file" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try build(&fixture, "game.tar", &.{});
    const out = try fixture.path("game.tar");
    defer allocator.free(out);
    const entries = try readEntries(out);
    defer {
        freeEntries(entries);
        allocator.free(entries);
    }
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const project = try fixture.path("project");
    defer allocator.free(project);
    const counted = try carried_files.list(arena.allocator(), io, project, .{});
    try expectEqual(entries.len - 1, counted.len);
    for (counted) |file| {
        const carried = for (entries) |entry| {
            if (std.mem.eql(u8, entry.path["game/".len..], file.path)) break entry;
        } else return error.NotCarried;
        try expectEqual(@as(u64, carried.data.len), file.bytes);
    }
}

test "the same project always writes the same bytes (zeroed times, sorted entries)" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try build(&fixture, "one.tar", &.{});
    _ = try build(&fixture, "two.tar", &.{});
    const one_path = try fixture.path("one.tar");
    defer allocator.free(one_path);
    const two_path = try fixture.path("two.tar");
    defer allocator.free(two_path);
    const one = try std.Io.Dir.cwd().readFileAlloc(io, one_path, allocator, .limited(1 << 20));
    defer allocator.free(one);
    const two = try std.Io.Dir.cwd().readFileAlloc(io, two_path, allocator, .limited(1 << 20));
    defer allocator.free(two);
    try expect(std.mem.eql(u8, one, two));
    // The first header's mtime field is twelve octal zeros' worth of nothing.
    try expectEqualStrings("00000000000", one[136..147]);
}

test "a path the archive cannot carry is refused before anything is written: the last game.tar stays" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const good = try build(&fixture, "game.tar", &.{});
    // `"a" ** 120` is gone on this Zig master (the tokenizer reads `* *`); an @splat array is not.
    const a_hundred_and_twenty: [120]u8 = @splat('a');
    const long_name = "project/assets/" ++ a_hundred_and_twenty ++ ".png";
    try fixture.write(long_name, "too long for ustar's name field, with no slash to split at");
    try expectError(error.PathTooLong, build(&fixture, "game.tar", &.{}));
    try expectError(error.PathTooLong, build(&fixture, "fresh.tar", &.{}));
    const out = try fixture.path("game.tar");
    defer allocator.free(out);
    try expectEqual(good.archive_bytes, (try std.Io.Dir.cwd().statFile(io, out, .{})).size);
    const fresh = try fixture.path("fresh.tar");
    defer allocator.free(fresh);
    try expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, fresh, .{}));
}

test "an --out folder inside the project is never archived into itself" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("project/web-out/Web Test-web/index.html", "<!doctype html>");
    try fixture.write("project/web-out/Web Test-web/game.tar", "an older build");
    try fixture.write("project/web-out/Web Test-web.zip", "an older zip");
    try fixture.write("project/web-out/notes.txt", "the game's own file beside them");
    const folder = try fixture.path("project/web-out/Web Test-web");
    defer allocator.free(folder);
    const zip = try fixture.path("project/web-out/Web Test-web.zip");
    defer allocator.free(zip);
    const missing = try fixture.path("project/web-out/not-yet-written.zip");
    defer allocator.free(missing);
    _ = try build(&fixture, "game.tar", &.{ folder, zip, missing });
    const out = try fixture.path("game.tar");
    defer allocator.free(out);
    const entries = try readEntries(out);
    defer {
        freeEntries(entries);
        allocator.free(entries);
    }
    for (entries) |entry| try expect(std.mem.indexOf(u8, entry.path, "Web Test-web") == null);
    try expectEqualStrings("game/web-out/notes.txt", entries[entries.len - 1].path);
    try expectEqual(@as(usize, 15), entries.len);
}
