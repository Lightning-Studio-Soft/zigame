//! Tests for `kept_clips.zig`: the poses beside a model reach every loader, and
//! a change of the file is read again.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const decode = @import("../assets/decode.zig");
const climb_fixture = @import("climb_fixture.zig");
const figures = @import("figure_fixture.zig");
const kept_clips = @import("kept_clips.zig");
const library_mod = @import("library.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const model_path = "assets/climber.glb";
const poses_path = model_path ++ ".poses.json";
const aim = "{\"poses\": {\"Aim\": {\"LeftUpperArm\": [0, 0, 60]}}}";

/// A project's folder with the climber in it.
const Folder = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.fs.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn init(self: *Folder) !void {
        self.* = .{ .tmp = std.testing.tmpDir(.{}) };
        errdefer self.tmp.cleanup();
        self.len = try self.tmp.dir.realPath(std.testing.io, &self.buffer);
        try self.tmp.dir.createDirPath(std.testing.io, "assets");
        const bytes = try climb_fixture.climberGlb(allocator);
        defer allocator.free(bytes);
        try self.write(model_path, bytes);
    }

    fn root(self: *const Folder) []const u8 {
        return self.buffer[0..self.len];
    }

    fn write(self: *Folder, path: []const u8, bytes: []const u8) !void {
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    }
};

test "the simulation and the renderer both find a pose among the model's clips" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.tmp.cleanup();
    try folder.write(poses_path, aim);

    var library = library_mod.Library.init(allocator);
    defer library.deinit();
    library.setRoot(folder.root());
    const played = library.get(model_path).?;
    const pose = played.model.findAnimation("Aim").?;
    try expectEqual(gltf.ClipSource.pose, pose.source);
    try expectEqual(gltf.ClipSource.model, played.model.findAnimation("Idle").?.source);

    const absolute = try std.fs.path.join(allocator, &.{ folder.root(), model_path });
    defer allocator.free(absolute);
    var drawn = decode.decodeModel(.{ .io = std.testing.io, .allocator = allocator }, model_path, absolute, .{}).?;
    defer drawn.deinit(allocator);
    try expectEqual(played.model.animations.len, drawn.model.animations.len);
    try expect(drawn.model.findAnimation("Aim") != null);
}

test "a file that changes is read again, and so is a model whose import settings do" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.tmp.cleanup();
    var library = library_mod.Library.init(allocator);
    defer library.deinit();
    library.setRoot(folder.root());
    try expect(library.get(model_path).?.model.findAnimation("Aim") == null);
    try folder.write(poses_path, aim);
    library.invalidate(poses_path);
    try expect(library.get(model_path).?.model.findAnimation("Aim") != null);

    try expectEqual(@as(f32, 1), library.get(model_path).?.import_root[0][0]);
    try folder.write(model_path ++ ".import.json", "{\"scale\": 2}");
    library.invalidate(model_path ++ ".import.json");
    try expectEqual(@as(f32, 2), library.get(model_path).?.import_root[0][0]);
}

test "a broken file gives no poses, and the model is there all the same" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.tmp.cleanup();
    try folder.write(poses_path, "{\"poses\": {\"Aim\": {\"Head\": [1]}}}");
    var library = library_mod.Library.init(allocator);
    defer library.deinit();
    library.setRoot(folder.root());
    const loaded = library.get(model_path).?;
    try expect(loaded.model.findAnimation("Aim") == null);
    try expect(loaded.model.findAnimation("Idle") != null);
}

const stocky_path = "assets/stocky.glb";
const hero_path = "assets/people/hero.glb";
const clips_path = stocky_path ++ ".clips.json";

fn putFigures(folder: *Folder) !void {
    const stocky = try figures.stockyGlb(allocator);
    defer allocator.free(stocky);
    try folder.write(stocky_path, stocky);
    try folder.write(clips_path, "{\"" ++ hero_path ++ "\": {\"clips\": {\"Go\": \"Walk\"}}}");
}

fn putHero(folder: *Folder) !void {
    const hero = try figures.heroGlb(allocator);
    defer allocator.free(hero);
    try folder.tmp.dir.createDirPath(std.testing.io, "assets/people");
    try folder.write(hero_path, hero);
}

test "the simulation and the renderer both have the clips a model borrows" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.tmp.cleanup();
    try putFigures(&folder);
    try putHero(&folder);
    var library = library_mod.Library.init(allocator);
    defer library.deinit();
    library.setRoot(folder.root());
    const played = library.get(stocky_path).?;
    const go = played.model.findAnimation("Go").?;
    try expectEqual(gltf.ClipSource.borrowed, go.source);
    const absolute = try std.fs.path.join(allocator, &.{ folder.root(), stocky_path });
    defer allocator.free(absolute);
    var drawn = decode.decodeModel(.{ .io = std.testing.io, .allocator = allocator }, stocky_path, absolute, .{}).?;
    defer drawn.deinit(allocator);
    const same = drawn.model.findAnimation("Go").?;
    try expectEqual(go.channels.len, same.channels.len);
    for (go.samplers, same.samplers) |*one, *other| {
        try std.testing.expectEqualSlices(f32, one.times, other.times);
        try std.testing.expectEqualSlices(f32, one.values, other.values);
    }
}

test "a model borrows again when the one it borrows from comes, changes or is read another way" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.tmp.cleanup();
    try putFigures(&folder);
    var library = library_mod.Library.init(allocator);
    defer library.deinit();
    library.setRoot(folder.root());
    // It is not there yet: the model is, with its own clip.
    const alone = library.get(stocky_path).?;
    try expect(alone.model.findAnimation("Go") == null and alone.model.findAnimation("Rest") != null);
    try expect(kept_clips.borrowsFrom(&alone.model, hero_path) and !kept_clips.borrowsFrom(&alone.model, model_path));
    try putHero(&folder);
    library.invalidate(hero_path);
    const travel = travelOf(&library.get(stocky_path).?.model);
    try expect(travel > 0);
    // Twice the size, the steps are as long as this one's legs all the same;
    // with a stride of its own, longer.
    try folder.write(hero_path ++ ".import.json", "{\"scale\": 2}");
    library.invalidate(hero_path ++ ".import.json");
    try std.testing.expectApproxEqAbs(travel, travelOf(&library.get(stocky_path).?.model), 1e-3);
    try folder.write(clips_path, "{\"" ++ hero_path ++ "\": {\"clips\": {\"Go\": \"Walk\"}, \"stride\": 0.9}}");
    library.invalidate(clips_path);
    try expect(travelOf(&library.get(stocky_path).?.model) > 3 * travel);
}

/// How far up and down the hips of its borrowed walk go.
fn travelOf(model: *const gltf.Model) f32 {
    const walk = model.findAnimation("Go") orelse return 0;
    for (walk.channels) |channel| {
        if (channel.path != .translation) continue;
        const values = walk.samplers[channel.sampler].values;
        var least = std.math.inf(f32);
        var most = -std.math.inf(f32);
        var at: usize = 1;
        while (at < values.len) : (at += 3) {
            least = @min(least, values[at]);
            most = @max(most, values[at]);
        }
        return most - least;
    }
    return 0;
}

test "what can't be borrowed leaves the model with its own clips" {
    var folder: Folder = undefined;
    try folder.init();
    defer folder.tmp.cleanup();
    try putFigures(&folder);
    try putHero(&folder);
    var library = library_mod.Library.init(allocator);
    defer library.deinit();
    library.setRoot(folder.root());
    for ([_][]const u8{
        "{\"" ++ hero_path ++ "\": {\"clips\": 3}}",
        "{\"assets/people/nobody.glb\": {}}",
        "{\"assets/../../hero.glb\": {}}",
        // Itself: every name is taken.
        "{\"" ++ stocky_path ++ "\": {}}",
    }) |text| {
        try folder.write(clips_path, text);
        library.invalidate(clips_path);
        const loaded = library.get(stocky_path).?;
        try expectEqual(@as(usize, 1), loaded.model.animations.len);
    }
}
