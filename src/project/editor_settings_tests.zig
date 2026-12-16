//! `project.json` → `editor.snap`: the lenient read the gizmo uses and the
//! strict patch every write goes through (`editor_settings.zig`).
const std = @import("std");
const editor_settings = @import("editor_settings.zig");

const Snap = editor_settings.Snap;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualStrings = std.testing.expectEqualStrings;

/// `snapOf` over the `editor` value of a whole manifest, as the parsed
/// `Manifest.editor` would hand it over.
fn snapFromManifest(json: []const u8) !Snap {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    defer parsed.deinit();
    return editor_settings.snapOf(parsed.value.object.get("editor"));
}

test "a project that never mentions snapping gets the defaults" {
    try expectEqual(Snap{}, editor_settings.snapOf(null));
    try expectEqual(Snap{}, try snapFromManifest("{\"name\":\"Game\"}"));
    try expectEqual(Snap{}, try snapFromManifest("{\"editor\":{}}"));
    try expectEqual(Snap{}, try snapFromManifest("{\"editor\":7}"));
    try expectEqual(Snap{}, try snapFromManifest("{\"editor\":{\"snap\":[1,2]}}"));
    try expectEqual(@as(f32, 0.5), (Snap{}).grid);
    try expectEqual(@as(f32, 15), (Snap{}).angle_degrees);
    try expectEqual(@as(f32, 0.1), (Snap{}).scale_step);
}

test "the read is lenient field by field: one bad step never costs the other two" {
    const snap = try snapFromManifest(
        \\{"editor":{"snap":{"grid":0,"angle_degrees":45,"scale_step":"big"}}}
    );
    // A zero grid would be a divide by zero in `gizmo.snapTo`; it reads as the
    // default instead, and the good angle beside it still counts.
    try expectEqual(@as(f32, 0.5), snap.grid);
    try expectEqual(@as(f32, 45), snap.angle_degrees);
    try expectEqual(@as(f32, 0.1), snap.scale_step);

    const out_of_range = try snapFromManifest(
        \\{"editor":{"snap":{"grid":-2,"angle_degrees":720,"scale_step":0.05}}}
    );
    try expectEqual(@as(f32, 0.5), out_of_range.grid);
    try expectEqual(@as(f32, 15), out_of_range.angle_degrees);
    try expectEqual(@as(f32, 0.05), out_of_range.scale_step);

    // JSON's integers are numbers too.
    const whole = try snapFromManifest("{\"editor\":{\"snap\":{\"grid\":2}}}");
    try expectEqual(@as(f32, 2), whole.grid);
}

test "a snap patch is checked before the file is touched" {
    for ([_][]const u8{
        "{\"grid\":0}",
        "{\"grid\":-1}",
        "{\"grid\":1001}",
        "{\"angle_degrees\":181}",
        "{\"scale_step\":11}",
        "{\"grid\":\"half\"}",
        "{\"grid\":true}",
        "{\"spacing\":1}",
        "[1,2,3]",
        "0.5",
        "{not json",
    }) |bad| try expectError(error.InvalidEditorSettings, editor_settings.snapPatch(allocator, bad));
}

test "a valid snap patch becomes the editor.snap merge patch, nulls and all" {
    const patch = try editor_settings.snapPatch(allocator, "{\"grid\":0.25,\"angle_degrees\":null}");
    defer allocator.free(patch);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, patch, .{});
    defer parsed.deinit();
    const snap = parsed.value.object.get("editor").?.object.get("snap").?;
    try expectEqual(@as(f64, 0.25), snap.object.get("grid").?.float);
    // A null survives into the patch: it is what REMOVES the field from the
    // file, so the default applies again.
    try expect(snap.object.get("angle_degrees").? == .null);
    try expectEqual(@as(usize, 2), snap.object.count());

    // The bounds themselves are allowed.
    const edges = try editor_settings.snapPatch(allocator, "{\"grid\":1000,\"angle_degrees\":180,\"scale_step\":10}");
    allocator.free(edges);
}

test "the steps a get answers round-trip through JSON" {
    const custom: Snap = .{ .grid = 0.25, .angle_degrees = 45, .scale_step = 0.05 };
    try custom.validate();
    const json = try custom.json(allocator);
    defer allocator.free(json);
    const parsed = try std.json.parseFromSlice(Snap, allocator, json, .{});
    defer parsed.deinit();
    try expectEqual(custom, parsed.value);
    try expectError(error.InvalidEditorSettings, (Snap{ .grid = 0 }).validate());
    try expectError(error.InvalidEditorSettings, (Snap{ .angle_degrees = std.math.inf(f32) }).validate());
}

// ─── Camera bookmarks ────────────────────────────────────────────────────────

const Bookmark = editor_settings.Bookmark;

/// `bookmarksOf` over a whole manifest's `editor` value. The parse is kept in
/// `arena` because the bookmarks' names borrow from it.
fn listFromManifest(arena: std.mem.Allocator, json: []const u8) !editor_settings.List {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    return editor_settings.bookmarksOf(parsed.object.get("editor"));
}

test "bookmarks read in slot order, and an entry the engine cannot use is skipped, not fatal" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const list = try listFromManifest(arena.allocator(),
        \\{"editor":{"cameras":[
        \\  {"slot":3,"name":"Tower","position":[0,10,20],"yaw":0,"pitch":-30},
        \\  {"slot":1,"name":"Overview","position":[4.2,3,5.2],"yaw":38.9,"pitch":-25.7},
        \\  {"slot":12,"name":"Nowhere","position":[0,0,0]},
        \\  {"slot":2,"name":"7","position":[0,0,0]},
        \\  {"slot":4,"name":"No position"},
        \\  {"slot":1,"name":"Second one","position":[1,1,1]},
        \\  {"slot":5,"name":"Map","position":[0,40,0],"pitch":-90,"projection":"orthographic","ortho_size":12}
        \\]}}
    );
    try expectEqual(@as(usize, 3), list.len);
    try expectEqualStrings("Overview", list.slice()[0].name);
    try expectEqualStrings("Tower", list.slice()[1].name);
    try expectEqualStrings("Map", list.slice()[2].name);
    try expectEqual(editor_settings.Projection.orthographic, list.slice()[2].projection);
    try expectEqual(@as(f32, 12), list.slice()[2].ortho_size);
    // A slot number or a name, any case.
    try expectEqualStrings("Tower", list.find("3").?.name);
    try expectEqualStrings("Tower", list.find("tower").?.name);
    try expect(list.find("2") == null);
    try expect(list.find("Nowhere") == null);
    try expectEqual(@as(u8, 2), list.freeSlot().?);
    try expectEqual(@as(usize, 0), editor_settings.bookmarksOf(null).len);
}

test "a bookmark's direction is the fly camera's, straight down included" {
    const level: Bookmark = .{ .slot = 1, .name = "Level", .position = .{ 0, 0, 5 } };
    const forward = level.forward();
    try std.testing.expectApproxEqAbs(@as(f32, -1), forward[2], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), level.up()[1], 1e-6);
    // Yaw 90 looks down -X (a turn to the left, seen from above).
    const turned: Bookmark = .{ .slot = 1, .name = "Left", .position = .{ 0, 0, 0 }, .yaw = 90 };
    try std.testing.expectApproxEqAbs(@as(f32, -1), turned.forward()[0], 1e-6);
    // Straight down still has an up, perpendicular to the view: -Z at yaw 0,
    // which is how a top-down project's picture comes up the right way round.
    const down: Bookmark = .{ .slot = 1, .name = "Down", .position = .{ 0, 40, 0 }, .pitch = -90 };
    try std.testing.expectApproxEqAbs(@as(f32, -1), down.forward()[1], 1e-6);
    const up = down.up();
    try std.testing.expectApproxEqAbs(@as(f32, -1), up[2], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), up[0] * down.forward()[0] + up[1] * down.forward()[1] + up[2] * down.forward()[2], 1e-6);
}

test "aiming at a point gives the yaw and pitch that face it" {
    const facing = editor_settings.aim(.{ 0, 0, 10 }, .{ 0, 0, 0 }).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0), facing.yaw, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), facing.pitch, 1e-4);
    const from_side = editor_settings.aim(.{ 10, 10, 0 }, .{ 0, 0, 0 }).?;
    try std.testing.expectApproxEqAbs(@as(f32, 90), from_side.yaw, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, -45), from_side.pitch, 1e-3);
    // Straight down keeps yaw 0 rather than atan2's -180.
    const straight_down = editor_settings.aim(.{ 0, 30, 0 }, .{ 0, 0, 0 }).?;
    try expectEqual(@as(f32, 0), straight_down.yaw);
    try std.testing.expectApproxEqAbs(@as(f32, -90), straight_down.pitch, 1e-4);
    try expect(editor_settings.aim(.{ 1, 2, 3 }, .{ 1, 2, 3 }) == null);
    // The fly camera winds yaw up without bound; the file keeps (-180, 180].
    try std.testing.expectApproxEqAbs(@as(f32, -170), editor_settings.wrapYaw(550), 1e-3);
    try expectEqual(@as(f32, 180), editor_settings.wrapYaw(-180));
}

test "names are unique handles --camera can use: never game, editor or a number" {
    for ([_][]const u8{ "Overview", "Tower top", "Pièce 2", "north-east" }) |good| try expect(editor_settings.validName(good));
    const too_long = "abcdefghijabcdefghijabcdefghijabcdefghijabcdefghi";
    try expectEqual(@as(usize, 49), too_long.len);
    for ([_][]const u8{ "", " Tower", "Tower ", "game", "EDITOR", "3", "12", "tab\there", too_long }) |bad| try expect(!editor_settings.validName(bad));
}

test "setting a bookmark: a new slot needs a position, an existing one renames alone" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var list: editor_settings.List = .{};
    try expectError(error.NeedsPosition, editor_settings.setBookmark(scratch, list, "{\"slot\":2}"));
    list = try editor_settings.setBookmark(scratch, list, "{\"slot\":2,\"position\":[0,10,20],\"look_at\":[0,0,0]}");
    try expectEqualStrings("View 2", list.atSlot(2).?.name);
    try std.testing.expectApproxEqAbs(@as(f32, -26.565), list.atSlot(2).?.pitch, 1e-2);
    list = try editor_settings.setBookmark(scratch, list, "{\"slot\":2,\"name\":\"Tower\"}");
    try expectEqualStrings("Tower", list.atSlot(2).?.name);
    try expectEqual(@as(f32, 10), list.atSlot(2).?.position[1]);
    list = try editor_settings.setBookmark(scratch, list, "{\"slot\":1,\"name\":\"Map\",\"position\":[0,40,0],\"pitch\":-90,\"yaw\":370,\"projection\":\"orthographic\",\"ortho_size\":14}");
    try expectEqual(@as(usize, 2), list.len);
    try expectEqual(@as(u8, 1), list.slice()[0].slot);
    try std.testing.expectApproxEqAbs(@as(f32, 10), list.atSlot(1).?.yaw, 1e-4);
    // Refusals, each for its own reason.
    try expectError(error.NameTaken, editor_settings.setBookmark(scratch, list, "{\"slot\":1,\"name\":\"tower\"}"));
    for ([_][]const u8{
        "{\"slot\":0,\"position\":[0,0,0]}",
        "{\"slot\":10,\"position\":[0,0,0]}",
        "{\"slot\":\"2\"}",
        "{\"slot\":2,\"position\":[0,0]}",
        "{\"slot\":2,\"pitch\":91}",
        "{\"slot\":2,\"name\":\"game\"}",
        "{\"slot\":2,\"name\":\"4\"}",
        "{\"slot\":2,\"look_at\":[0,0,0],\"yaw\":10}",
        "{\"slot\":2,\"look_at\":[0,10,20]}",
        "{\"slot\":2,\"projection\":\"isometric\"}",
        "{\"slot\":2,\"ortho_size\":0}",
        "{\"slot\":2,\"fov\":60}",
        "[2]",
        "{broken",
    }) |bad| try expectError(error.InvalidBookmark, editor_settings.setBookmark(scratch, list, bad));

    const without = try editor_settings.deleteBookmark(list, "TOWER");
    try expectEqual(@as(usize, 1), without.len);
    try expectError(error.NoSuchBookmark, editor_settings.deleteBookmark(without, "Tower"));
}

test "the file spelling round-trips through the lenient read" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var list: editor_settings.List = .{};
    list = try editor_settings.setBookmark(scratch, list, "{\"slot\":4,\"name\":\"Map\",\"position\":[1.5,40,-2],\"pitch\":-90,\"projection\":\"orthographic\",\"ortho_size\":14}");
    list = try editor_settings.setBookmark(scratch, list, "{\"slot\":2,\"name\":\"Porch\",\"position\":[3,1.7,6],\"yaw\":30,\"pitch\":-10}");
    const patch = try editor_settings.camerasPatch(scratch, list.slice());
    const back = try listFromManifest(scratch, patch);
    try expectEqual(@as(usize, 2), back.len);
    for (list.slice(), back.slice()) |written, read| {
        try expectEqual(written.slot, read.slot);
        try expectEqualStrings(written.name, read.name);
        try expectEqual(written.position, read.position);
        try expectEqual(written.yaw, read.yaw);
        try expectEqual(written.pitch, read.pitch);
        try expectEqual(written.projection, read.projection);
    }
    // `ortho_size` only where it means something.
    try expect(std.mem.indexOf(u8, patch, "ortho_size") != null);
    const listed = try editor_settings.listJson(scratch, list.slice());
    try expect(std.mem.startsWith(u8, listed, "[{\"slot\":2,"));
    // An empty list removes the key rather than leaving `[]` behind.
    const cleared = try editor_settings.camerasPatch(scratch, &.{});
    try expectEqualStrings("{\"editor\":{\"cameras\":null}}", cleared);
}

test "steps and poses are written the way a person typed them, not widened to f64" {
    // `0.1` as an f32 widened to f64 is 0.10000000149011612 — correct, and
    // unreadable in a file a person and an agent both read.
    const snap = try (Snap{}).json(allocator);
    defer allocator.free(snap);
    try expectEqualStrings("{\"grid\":0.5,\"angle_degrees\":15,\"scale_step\":0.1}", snap);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var list: editor_settings.List = .{};
    list = try editor_settings.setBookmark(arena.allocator(), list, "{\"slot\":1,\"name\":\"Porch\",\"position\":[4.2,1.7,-0.3],\"yaw\":38.94,\"pitch\":-25.7}");
    const listed = try editor_settings.listJson(arena.allocator(), list.slice());
    try expect(std.mem.indexOf(u8, listed, "\"position\":[4.2,1.7,-0.3]") != null);
    try expect(std.mem.indexOf(u8, listed, "\"yaw\":38.94,\"pitch\":-25.7") != null);
}
