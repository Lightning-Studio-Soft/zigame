//! **What a merge brings besides the scene** (`merge_lane_ops.finishHalf`;
//! docs/HISTORY.md → "Merging"): a lane's models, its Blender sources, its
//! fonts and its settings reach the open session once, when the merge is
//! answered, and the watcher has nothing left to say about them. Counted in
//! processes started, files reloaded and scenes loaded, never in seconds:
//! merging a lane of fifteen models held the editor for 30 s in the film of
//! 2026-12-12.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const fixture_mod = @import("merge_lane_ops_tests.zig");
const blender_fixture = @import("gate23/fixture.zig");
const project_fonts = @import("../project/fonts.zig");
const World = @import("../ecs/world.zig").World;
const folder_walk = @import("../util/folder_walk.zig");

const Fixture = fixture_mod.Fixture;
const Session = ops_mod.Session;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A renderer that draws nothing and notes every asset it was told to drop.
const Dropped = struct {
    paths: std.ArrayList([]u8) = .empty,

    const vtable: ops_mod.Renderer.VTable = .{ .render = render, .invalidateAsset = invalidate };

    fn renderer(self: *Dropped) ops_mod.Renderer {
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn deinit(self: *Dropped) void {
        for (self.paths.items) |path| allocator.free(path);
        self.paths.deinit(allocator);
    }

    fn render(_: *anyopaque, _: std.mem.Allocator, _: *const World, _: api.CameraChoice, _: u32, _: u32, _: f32) anyerror![]u8 {
        return error.NotSupported;
    }

    fn invalidate(ctx: *anyopaque, path: []const u8) void {
        const self: *Dropped = @ptrCast(@alignCast(ctx));
        const owned = allocator.dupe(u8, path) catch return;
        self.paths.append(allocator, owned) catch allocator.free(owned);
    }

    fn times(self: *const Dropped, path: []const u8) usize {
        var found: usize = 0;
        for (self.paths.items) |one| {
            if (std.mem.eql(u8, one, path)) found += 1;
        }
        return found;
    }
};

/// The fake Blender for `fixture`'s session, in a folder of its own.
fn giveBlender(fixture: *Fixture) ![]const u8 {
    const arena = fixture.arena();
    const beside = std.fs.path.dirname(fixture.root).?;
    const bin = try std.fs.path.join(arena, &.{ beside, "bin" });
    const home = try std.fs.path.join(arena, &.{ beside, "home" });
    try Dir.cwd().createDirPath(io, home);
    const fake = try blender_fixture.writeFakeBlender(allocator, bin, .{});
    allocator.free(fake);
    fixture.session.blender_host = .{
        .env = .{ .path = bin, .home = home, .app_data = home, .local_app_data = home, .xdg_config_home = home, .xdg_data_home = home, .tools_dir = home },
    };
    return bin;
}

/// How many processes the fake was started as with `needle` in their arguments.
fn blenderCalls(bin: []const u8, needle: []const u8) !usize {
    const text = try blender_fixture.blenderCalls(allocator, bin);
    defer allocator.free(text);
    var found: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, needle) != null) found += 1;
    }
    return found;
}

fn write(fixture: *Fixture, folder: []const u8, relative: []const u8, data: []const u8) !void {
    const path = try std.fs.path.join(fixture.arena(), &.{ folder, relative });
    try Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

/// Put `key` in the `project.json` under `folder`, as an agent's edit does.
fn setManifestKey(fixture: *Fixture, folder: []const u8, key: []const u8, value: []const u8) !void {
    const arena = fixture.arena();
    const path = try std.fs.path.join(arena, &.{ folder, "project.json" });
    const text = try Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
    var doc = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    try doc.object.put(arena, key, try std.json.parseFromSliceLeaky(std.json.Value, arena, value, .{}));
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try std.json.Stringify.valueAlloc(arena, doc, .{ .whitespace = .indent_2 }) });
}

/// A lane `models`: a cloud in the scene, a pine with its Blender source, a
/// rock whose source was never exported, and a font the theme names.
fn modelsLane(fixture: *Fixture) !void {
    const folder = try fixture.newLane("models");
    try fixture.addEntity(folder, fixture_mod.cloud);
    try write(fixture, folder, "art/pine.blend", "BLENDER-v502 (a pine)");
    try write(fixture, folder, "assets/models/pine.glb", "the pine as the lane exported it");
    try write(fixture, folder, "art/rock.blend", "BLENDER-v502 (a rock)");
    try write(fixture, folder, "assets/fonts/hand.ttf", "stand-in bytes for a TTF");
    try setManifestKey(fixture, folder, "fonts", "{\"Hand\":\"assets/fonts/hand.ttf\"}");
    try setManifestKey(fixture, folder, "theme", "{\"font\":\"Hand\"}");
    try write(fixture, folder, "scripts/sway.lua", "function update(self, dt) end\n");
    try fixture.laneCheckpoint(folder, "agent: a pine and a rock");
}

/// Pump until the watcher has scanned often enough to have reported anything
/// it saw change before now.
fn settle(session: *Session) void {
    const watcher = session.watcher.?;
    const until = watcher.scanCount() + 4;
    while (watcher.scanCount() < until) {
        _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
    _ = session.pump();
}

test "merge_lane: a lane's models, font and settings are in the session when it answers, each loaded once" {
    project_fonts.reset();
    defer project_fonts.reset();
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    _ = try giveBlender(&fixture);
    try modelsLane(&fixture);
    var dropped: Dropped = .{};
    defer dropped.deinit();
    session.setRenderer(dropped.renderer());
    defer session.setRenderer(null);
    settle(session);
    const reloads = session.reloads;

    const merged = try fixture.ops().mergeLane(allocator, .{ .name = "models" });
    defer merged.deinit();
    try expectEqualStrings("", merged.refused);
    try expect(fixture.named("Cloud") != null);
    // No frame between the answer and these: the next screenshot has them.
    try expectEqualStrings("stand-in bytes for a TTF", project_fonts.get("Hand") orelse return error.FontNotRegistered);
    try expectEqualStrings("Hand", session.theme.getFont());

    settle(session);
    try expectEqual(reloads + 1, session.reloads);
    try expectEqual(@as(usize, 1), dropped.times("assets/models/pine.glb"));
    try expectEqual(@as(usize, 1), dropped.times("assets/fonts/hand.ttf"));
    try expectEqual(@as(u32, 1), session.hot_reload.manifest_reloads);
}

test "merge_lane: a .blend whose model came with it is not exported again; one whose model did not is, once" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const bin = try giveBlender(&fixture);
    try modelsLane(&fixture);
    settle(session);

    const merged = try fixture.ops().mergeLane(allocator, .{ .name = "models" });
    defer merged.deinit();
    try expectEqualStrings("", merged.refused);
    settle(session);
    session.blender_jobs.finishAll(session);
    try expectEqual(@as(usize, 0), try blenderCalls(bin, "pine.blend"));
    try expectEqual(@as(usize, 1), try blenderCalls(bin, "rock.blend"));
    const pine = try std.fs.path.join(fixture.arena(), &.{ fixture.root, "assets", "models", "pine.glb" });
    try expectEqualStrings("the pine as the lane exported it", try Dir.cwd().readFileAlloc(io, pine, fixture.arena(), .limited(1 << 20)));

    // Saved by hand afterwards, it is exported like any other.
    try write(&fixture, fixture.root, "art/pine.blend", "BLENDER-v502 (a taller pine, saved by the person)");
    settle(session);
    session.blender_jobs.finishAll(session);
    try expectEqual(@as(usize, 1), try blenderCalls(bin, "pine.blend"));
}

/// Every file and folder under the project: its path, and a file's length and
/// hash. The lanes' folders and all of `.git` are in it.
fn everyFile(fixture: *Fixture) ![]const u8 {
    const arena = fixture.arena();
    var dir = try Dir.cwd().openDir(io, fixture.root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer folder_walk.end(&walker, io);
    var lines: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) {
            try lines.append(arena, try std.fmt.allocPrint(arena, "{s} ({t})", .{ entry.path, entry.kind }));
            continue;
        }
        const data = try entry.dir.readFileAlloc(io, entry.basename, arena, .limited(64 << 20));
        try lines.append(arena, try std.fmt.allocPrint(arena, "{s} {d} {x}", .{ entry.path, data.len, std.hash.Wyhash.hash(0, data) }));
    }
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn before(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.before);
    return std.mem.join(arena, "\n", lines.items);
}

test "merge_lane: a plan leaves every file of the project, its lanes and its git as it was (so it runs without a card)" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const script = "-- one\n-- two\n-- three\n-- four\n-- five\n";
    try write(&fixture, fixture.root, "scripts/a.lua", script);
    try fixture.checkpoint("a script");
    const folder = try fixture.newLane("sky");
    // Both sides change the scene and the script, so the plan has a three-way
    // merge to work out and a conflict to name.
    try fixture.addEntity(folder, fixture_mod.cloud);
    try fixture.setPosition(folder, 1, "[1,2,3]");
    try write(&fixture, folder, "scripts/a.lua", "-- ONE\n-- two\n-- three\n-- four\n-- five\n");
    try fixture.laneCheckpoint(folder, "agent: a cloud");
    try fixture.setPosition(fixture.root, 1, "[4,5,6]");
    try write(&fixture, fixture.root, "scripts/a.lua", "-- one\n-- two\n-- three\n-- four\n-- FIVE\n");
    _ = try fixture.git(fixture.root, &.{ "commit", "-q", "-am", "edit: moved" });
    settle(session);
    // A file written again with the same words: git's index holds the old time,
    // and an ordinary `git status` writes the index anew.
    for ([_][]const u8{ fixture.root, folder }) |side| {
        const path = try std.fs.path.join(fixture.arena(), &.{ side, "project.json" });
        try write(&fixture, side, "project.json", try Dir.cwd().readFileAlloc(io, path, fixture.arena(), .limited(1 << 20)));
    }
    settle(session);
    // Work nobody has saved, on both sides.
    try write(&fixture, folder, "scripts/b.lua", "-- not saved yet\n");
    try write(&fixture, fixture.root, "scripts/c.lua", "-- nor this\n");
    settle(session);
    const before = try everyFile(&fixture);

    const planned = try fixture.ops().mergeLane(allocator, .{ .name = "sky", .plan = true });
    defer planned.deinit();
    try expect(planned.planned);
    try expect(planned.conflicts.len > 0);
    const after = try everyFile(&fixture);
    try expectEqualStrings(before, after);
}
