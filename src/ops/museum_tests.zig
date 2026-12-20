//! **The museum** (docs/TESTING.md → "The museum"): games older versions of
//! zigame made, frozen in `tests/museum/`, still open, still play to the state
//! their own version recorded, and are not rewritten by being saved. Each runs
//! on a copy in a temporary folder through the same `ops` every host calls.
const std = @import("std");
const museum = @import("museum");
const museum_paths = @import("museum_paths");
const ops_mod = @import("ops.zig");
const releases = @import("../surface/releases.zig");
const tree = @import("../package/tree.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const max_file = 8 * 1024 * 1024;

/// Where `tests/museum/` is on this disk.
fn museumRoot() []const u8 {
    return std.fs.path.dirname(museum_paths.games_file).?;
}

/// A game copied to a temporary folder and opened there.
const Visit = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    session: *Session,

    fn open(game: museum.Game) !Visit {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], game.name });
        errdefer allocator.free(root);
        const frozen = try std.fs.path.join(allocator, &.{ museumRoot(), game.version, game.name });
        defer allocator.free(frozen);
        _ = try tree.copyDir(allocator, std.testing.io, frozen, root);
        const session = try Session.open(allocator, blocking_io.io(), root);
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn close(self: *Visit) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// The hash of every file under `root`: its path, then its bytes, in the order
/// of the paths, which are written with `/` on every system.
fn hashTree(arena: std.mem.Allocator, root: []const u8) !u64 {
    const io = std.testing.io;
    var dir = try Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var paths: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const path = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, path, '\\', '/');
        try paths.append(arena, path);
    }
    std.mem.sort([]const u8, paths.items, {}, struct {
        fn before(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.before);
    var hasher: std.hash.Wyhash = .init(0);
    for (paths.items) |path| {
        const bytes = try dir.readFileAlloc(io, path, arena, .limited(max_file));
        hasher.update(path);
        hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(u64, bytes.len)));
        hasher.update(bytes);
    }
    return hasher.final();
}

test "museum: every game is the one that was frozen, and every folder is listed" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var wrong: usize = 0;
    for (museum.games) |game| {
        const hash = try hashTree(arena, try std.fs.path.join(arena, &.{ museumRoot(), game.version, game.name }));
        if (hash == game.hash) continue;
        std.debug.print("tests/museum/{s}/{s} is not what was frozen: its hash is 0x{x:0>16}\n", .{ game.version, game.name, hash });
        wrong += 1;
    }
    // Every release whose surface is kept has games here, and no folder on
    // disk is left out of the list.
    for (releases.all) |release| {
        var dir = try Dir.cwd().openDir(io, try std.fs.path.join(arena, &.{ museumRoot(), release.version }), .{ .iterate = true });
        defer dir.close(io);
        var folders = dir.iterate();
        var listed: usize = 0;
        while (try folders.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            const found = for (museum.games) |game| {
                if (std.mem.eql(u8, game.version, release.version) and std.mem.eql(u8, game.name, entry.name)) break true;
            } else false;
            if (found) {
                listed += 1;
                continue;
            }
            std.debug.print("tests/museum/{s}/{s} is on disk but not in tests/museum/museum.zig\n", .{ release.version, entry.name });
            wrong += 1;
        }
        try expect(listed != 0);
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "museum: every game plays to the state its own version recorded" {
    var wrong: usize = 0;
    for (museum.games) |game| {
        var visit = try Visit.open(game);
        defer visit.close();
        const result = try visit.session.ops().replay(allocator, .{ .path = "play.replay" });
        defer Session.freeReplayResult(allocator, result);
        // The recording is of this project, and every input in it still means something.
        try expect(!result.project_changed);
        try expectEqual(@as(u32, 0), result.skipped_inputs);
        try expect(result.frames > 600);
        if (result.reproduced()) continue;
        std.debug.print("{s} {s}: differs from what {s} recorded, first at frame {d}\n", .{ game.version, game.name, game.version, result.diverged_frame.? });
        wrong += 1;
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "museum: a recording with one digest changed is refused, so a match means something" {
    var visit = try Visit.open(museum.games[1]);
    defer visit.close();
    const bytes = try visit.session.project.readFile(allocator, "play.replay", max_file);
    defer allocator.free(bytes);
    const last = std.mem.lastIndexOf(u8, bytes, "\"digest\":\"").? + "\"digest\":\"".len;
    bytes[last] = if (bytes[last] == '0') '1' else '0';
    try visit.session.project.writeFile("play.replay", bytes);
    const result = try visit.session.ops().replay(allocator, .{ .path = "play.replay" });
    defer Session.freeReplayResult(allocator, result);
    try expectEqual(@as(?u64, 600), result.diverged_frame);
}

test "museum: every game checks without an error, and saving its scenes changes no byte" {
    var wrong: usize = 0;
    for (museum.games) |game| {
        var visit = try Visit.open(game);
        defer visit.close();
        const session = visit.session;
        const checked = try session.ops().check(allocator);
        defer Session.freeCheckResult(allocator, checked);
        if (!checked.ok) {
            for (checked.diagnostics) |diagnostic| std.debug.print("{s} {s}: {s}: {s}\n", .{ game.version, game.name, diagnostic.path orelse "-", diagnostic.message });
            wrong += 1;
        }

        const scenes = try std.fs.path.join(allocator, &.{ visit.root, "scenes" });
        defer allocator.free(scenes);
        var dir = try Dir.cwd().openDir(std.testing.io, scenes, .{ .iterate = true });
        defer dir.close(std.testing.io);
        var files = dir.iterate();
        while (try files.next(std.testing.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
            const path = try std.fmt.allocPrint(allocator, "scenes/{s}", .{entry.name});
            defer allocator.free(path);
            const before = try session.project.readFile(allocator, path, max_file);
            defer allocator.free(before);
            try session.ops().loadScene(path);
            try session.ops().saveScene(path);
            const after = try session.project.readFile(allocator, path, max_file);
            defer allocator.free(after);
            if (std.mem.eql(u8, before, after)) continue;
            std.debug.print("{s} {s}: saving {s} rewrote it\n", .{ game.version, game.name, path });
            if (wrong == 0) expectEqualStrings(before, after) catch {};
            wrong += 1;
        }
    }
    try expectEqual(@as(usize, 0), wrong);
}
