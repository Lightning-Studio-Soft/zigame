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
const folder_walk = @import("../util/folder_walk.zig");
const field_access = @import("../ecs/field_access.zig");
const component_meta = @import("../ecs/component_meta.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;

const Session = ops_mod.Session;
const ComponentMeta = component_meta.ComponentMeta;
const FieldDescriptor = component_meta.FieldDescriptor;
const RowsDescriptor = component_meta.RowsDescriptor;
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

    /// Open the game's start scene, as it is opened to play: prefab
    /// instances expanded, its sub-scenes loaded under it.
    fn loadStart(self: *Visit) !void {
        try self.session.ops().loadScene(self.session.project.defaultScenePath());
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
    defer folder_walk.end(&walker, io);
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

/// The game of that version and name.
fn gameNamed(version: []const u8, name: []const u8) museum.Game {
    for (museum.games) |game| {
        if (std.mem.eql(u8, game.version, version) and std.mem.eql(u8, game.name, name)) return game;
    }
    std.debug.panic("tests/museum/{s}/{s} is not in tests/museum/museum.zig", .{ version, name });
}

/// The game each release makes with every component and field of its surface.
const every_component = "every_component";

/// Whether some entity of `world` carries `meta` with `descriptor` away from
/// its default; with `table`, `descriptor` is a field of that table's rows and
/// some row of some entity must hold it away from the default row's.
fn heldAway(world: *const World, meta: *const ComponentMeta, table: ?*const RowsDescriptor, descriptor: *const FieldDescriptor) bool {
    var entities = world.entityIterator();
    while (entities.next()) |entity| {
        const ptr = world.getComponentByMeta(entity, meta) orelse continue;
        if (table) |rows| {
            if (rows.default_row.len != rows.stride) return false;
            for (0..field_access.rowCount(ptr, rows)) |index| {
                if (!field_access.atDefault(descriptor, field_access.rowPtr(ptr, rows, index), rows.default_row.ptr)) return true;
            }
        } else if (meta.default_bytes) |defaults| {
            if (!field_access.atDefault(descriptor, ptr, defaults.ptr)) return true;
        }
    }
    return false;
}

/// Whether some entity of `world` carries `meta` (with a row in `table`).
fn held(world: *const World, meta: *const ComponentMeta, table: ?*const RowsDescriptor) bool {
    var entities = world.entityIterator();
    while (entities.next()) |entity| {
        const ptr = world.getComponentByMeta(entity, meta) orelse continue;
        if (table) |rows| {
            if (field_access.rowCount(ptr, rows) != 0) return true;
        } else return true;
    }
    return false;
}

/// What is missing from `world` of the `component` and `field` lines of a
/// surface, each printed when `loud`; 0 when every component is there and
/// every field is away from its default on some entity (so the digest reads a
/// value the release recorded, not one it shares with every other game).
fn missingFromSurface(world: *const World, registry: *const ComponentRegistry, surface: []const u8, game: museum.Game, loud: bool) usize {
    var missing: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, surface, '\n');
    while (lines.next()) |line| {
        const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        const kind = line[0..space];
        const rest = line[space + 1 ..];
        const name = rest[0 .. std.mem.indexOfScalar(u8, rest, '\t') orelse rest.len];
        const is_component = std.mem.eql(u8, kind, "component");
        if (!is_component and !std.mem.eql(u8, kind, "field")) continue;
        // `Transform.position[]` is the type of a vector's numbers, not a field.
        if (std.mem.endsWith(u8, name, "[]")) continue;
        const dot = if (is_component) name.len else std.mem.indexOfScalar(u8, name, '.') orelse name.len;
        const meta = registry.getMetaByName(name[0..dot]) orelse {
            if (loud) std.debug.print("{s} {s}: {s} {s} is not a component today\n", .{ game.version, game.name, kind, name });
            missing += 1;
            continue;
        };
        if (is_component) {
            if (held(world, meta, null)) continue;
            if (loud) std.debug.print("{s} {s}: no entity has {s}\n", .{ game.version, game.name, name });
            missing += 1;
            continue;
        }
        const path = name[dot + 1 ..];
        // `Health.reactions[].do`: a field of a row table's rows.
        const ok = if (std.mem.indexOf(u8, path, "[].")) |at| blk: {
            const rows = meta.rowTable(path[0..at]) orelse break :blk false;
            const sub = for (rows.fields) |*descriptor| {
                if (std.mem.eql(u8, descriptor.name, path[at + 3 ..])) break descriptor;
            } else break :blk false;
            break :blk heldAway(world, meta, rows, sub);
        } else if (meta.field(path)) |descriptor|
            heldAway(world, meta, null, descriptor)
        else if (meta.rowTable(path)) |rows|
            held(world, meta, rows)
        else
            false;
        if (ok) continue;
        if (loud) std.debug.print("{s} {s}: {s} is absent or at its default on every entity\n", .{ game.version, game.name, name });
        missing += 1;
    }
    return missing;
}

test "museum: each release's every_component game holds its whole surface, every field away from its default" {
    for (releases.all) |release| {
        const game = for (museum.games) |game| {
            if (std.mem.eql(u8, game.version, release.version) and std.mem.eql(u8, game.name, every_component)) break game;
        } else {
            std.debug.print("tests/museum/{s}/{s} is missing: {s} made no game with every component\n", .{ release.version, every_component, release.version });
            return error.TestUnexpectedResult;
        };
        var visit = try Visit.open(game);
        defer visit.close();
        try visit.loadStart();
        try expectEqual(@as(usize, 0), missingFromSurface(&visit.session.world, &visit.session.registry, release.surface, game, true));
    }
}

test "museum: the surface check names a component no entity has, a field at its default and one that is gone" {
    // The empty game has a Camera, at priority 0 as every camera starts, and
    // no Terrain.
    const game = gameNamed("1.0.0", "empty");
    var visit = try Visit.open(game);
    defer visit.close();
    try visit.loadStart();
    const world = &visit.session.world;
    const registry = &visit.session.registry;
    try expectEqual(@as(usize, 0), missingFromSurface(world, registry, "component Camera\nfield Camera.fov\ttype=number\n", game, false));
    try expectEqual(@as(usize, 1), missingFromSurface(world, registry, "component Terrain\n", game, false));
    try expectEqual(@as(usize, 1), missingFromSurface(world, registry, "field Camera.priority\ttype=integer\n", game, false));
    try expectEqual(@as(usize, 1), missingFromSurface(world, registry, "field Camera.nothing\ttype=integer\n", game, false));
    try expectEqual(@as(usize, 1), missingFromSurface(world, registry, "field Nothing.at_all\ttype=integer\n", game, false));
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
    // The game with the fewest states and the one with every component.
    for ([_][]const u8{ "empty", every_component }) |name| {
        var visit = try Visit.open(gameNamed("1.0.0", name));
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
