//! The harness ops over a real `Session` (docs/TESTING.md): injected input,
//! the state digest, the event trace, snapshots, and the two scene-tree ops.
//!
//! `ops_tests.zig` has the same `Fixture` shape; this file is separate because
//! the harness is a whole subsystem and its tests would double that file.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const harness = @import("../harness/harness.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Transform = components.Transform;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

/// A project in a temp directory, opened with its default scene loaded.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, template, "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    fn entity(self: *Fixture, name: []const u8) !api.Entity {
        return self.session.findEntityByName(name) orelse error.EntityMissing;
    }
};

// ─── Injected input ──────────────────────────────────────────────────────────

test "an injection does nothing until a frame is stepped, then it moves the game" {
    var fixture = try Fixture.init("top_down_2d");
    defer fixture.deinit();
    const ops = fixture.ops();
    try ops.setPlayState(.playing);

    const player = try fixture.entity("Player");
    try ops.step(1); // let on_start put the player at its spawn
    const start = fixture.session.world.getComponent(player, Transform).?.position;

    try ops.injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 30 });
    // Not stepped yet: nothing has happened.
    try expectEqual(start[0], fixture.session.world.getComponent(player, Transform).?.position[0]);

    try ops.step(30);
    const moved = fixture.session.world.getComponent(player, Transform).?.position;
    try expect(moved[0] > start[0] + 0.5);

    // The press expires on its own, so the player coasts to a stop.
    try ops.step(60);
    const after = fixture.session.world.getComponent(player, Transform).?.position;
    try ops.step(30);
    const later = fixture.session.world.getComponent(player, Transform).?.position;
    try expect(@abs(later[0] - after[0]) < 0.01);
}

test "an injection names what it could not do" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try expectError(error.InvalidField, fixture.ops().injectInput(.{ .kind = .action, .name = "teleport" }));
    try expectError(error.InvalidField, fixture.ops().injectInput(.{ .kind = .key, .name = "" }));
    // A raw key name is whatever SDL calls it; the harness does not police it.
    try fixture.ops().injectInput(.{ .kind = .key, .name = "F13" });
}

// ─── State ───────────────────────────────────────────────────────────────────

test "get_state answers a digest, a frame and (only when asked) the entities" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();

    const bare = try ops.getState(allocator, .{});
    defer Session.freeStateResult(allocator, bare);
    try expectEqualStrings("[]", bare.entities_json);
    try expectEqual(@as(u64, 0), bare.frame);
    try expect(bare.entity_count >= 5);

    const cube = try fixture.entity("Cube");
    const one = try ops.getState(allocator, .{ .entity = cube });
    defer Session.freeStateResult(allocator, one);
    try expect(std.mem.indexOf(u8, one.entities_json, "\"name\": \"Cube\"") != null or
        std.mem.indexOf(u8, one.entities_json, "\"name\":\"Cube\"") != null);
    try expect(std.mem.indexOf(u8, one.entities_json, "Sphere") == null);

    try expectError(error.NotFound, ops.getState(allocator, .{ .entity = 9999 }));
}

test "the digest moves when the world does, and two identical runs agree" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();

    const before = fixture.session.stateDigest();
    try ops.setPlayState(.playing);
    try ops.step(30);
    const after = fixture.session.stateDigest();
    try expect(before != after);

    // The same scene stepped the same number of frames lands in the same place.
    try ops.setPlayState(.stopped);
    try ops.setPlayState(.playing);
    try ops.step(30);
    try expectEqual(after, fixture.session.stateDigest());
}

test "the content digest tells what the file would hold and the state digest leaves out, and put back it is as it was" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const session = fixture.session;
    const world = &session.world;
    const shelf = try world.createNamedEntity("Shelf");
    const jar = try world.createNamedEntity("Jar");
    const cup = try world.createNamedEntity("Cup");
    try world.setParent(jar, shelf);
    try world.setParent(cup, shelf);
    try world.setComponent(shelf, components.Crowd, .{});
    const state = session.stateDigest();
    const content = session.contentDigest();
    try expectEqual(content, session.contentDigest());

    world.getComponentMut(shelf, components.Crowd).?.impostor_distance = 60;
    try expectEqual(state, session.stateDigest());
    try expect(content != session.contentDigest());
    world.getComponentMut(shelf, components.Crowd).?.impostor_distance = 0;
    try expectEqual(content, session.contentDigest());

    try world.setParentAt(cup, shelf, 0);
    try expectEqual(state, session.stateDigest());
    try expect(content != session.contentDigest());
    try world.setParentAt(cup, shelf, 1);
    try expectEqual(content, session.contentDigest());
}

// ─── Events ──────────────────────────────────────────────────────────────────

test "the trace records what the ops did, with frames, and filters" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    try ops.setPlayState(.playing);
    try ops.step(5);
    const spawned = try ops.spawn(.{ .name = "Marker" });
    try ops.step(5);
    try ops.destroy(spawned);

    const all = try ops.events(allocator, .{ .max = 100 });
    defer Session.freeEventRecords(allocator, all);
    try expect(all.len >= 3);

    const spawns = try ops.events(allocator, .{ .kind = "spawn" });
    defer Session.freeEventRecords(allocator, spawns);
    try expectEqual(@as(usize, 1), spawns.len);
    try expectEqualStrings("Marker", spawns[0].entity_name);
    try expectEqual(@as(u64, 5), spawns[0].frame);
    try expectEqual(spawned, spawns[0].entity.?);

    // The name is copied at record time, so a destroyed entity still has one.
    const destroys = try ops.events(allocator, .{ .kind = "destroy" });
    defer Session.freeEventRecords(allocator, destroys);
    try expectEqualStrings("Marker", destroys[0].entity_name);
    try expectEqual(@as(u64, 10), destroys[0].frame);

    const recent = try ops.events(allocator, .{ .since_frame = 10 });
    defer Session.freeEventRecords(allocator, recent);
    for (recent) |record| try expect(record.frame >= 10);

    try expectError(error.InvalidField, ops.events(allocator, .{ .kind = "telepathy" }));
}

test "a collision reaches the trace with the other body and the normal" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    try ops.setPlayState(.playing);
    // The sphere starts three metres up; it is on the ground well inside a second.
    try ops.step(120);
    const contacts = try ops.events(allocator, .{ .kind = "collision_begin", .max = 20 });
    defer Session.freeEventRecords(allocator, contacts);
    if (contacts.len == 0) return; // no physics engine on this host
    try expect(std.mem.indexOf(u8, contacts[0].detail_json, "\"other\"") != null);
    try expect(std.mem.indexOf(u8, contacts[0].detail_json, "\"normal\"") != null);
}

test "a script error becomes a trace row naming the script" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();
    try writeFile(&fixture, "scripts/boom.lua", "function on_update(self, dt)\n  local nothing = nil\n  return nothing.field\nend\n");
    const entity = try ops.spawn(.{
        .name = "Broken",
        .components_json = "{\"Script\":{\"path\":\"scripts/boom.lua\",\"enabled\":true}}",
    });
    _ = entity;
    try ops.setPlayState(.playing);
    try ops.step(3);

    const errors = try ops.events(allocator, .{ .kind = "script_error" });
    defer Session.freeEventRecords(allocator, errors);
    try expect(errors.len >= 1);
    try expect(std.mem.indexOf(u8, errors[0].detail_json, "boom.lua") != null);
    try expectEqualStrings("Broken", errors[0].entity_name);
}

test "an emitted event becomes a script_event row" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();
    try writeFile(&fixture, "scripts/emitter.lua", "function on_start(self)\n  zigame.emit(\"door:opened\", { id = 1 })\nend\n");
    _ = try ops.spawn(.{
        .name = "Door",
        .components_json = "{\"Script\":{\"path\":\"scripts/emitter.lua\",\"enabled\":true}}",
    });
    try ops.setPlayState(.playing);
    try ops.step(2);

    const emitted = try ops.events(allocator, .{ .kind = "script_event" });
    defer Session.freeEventRecords(allocator, emitted);
    try expect(emitted.len >= 1);
    try expect(std.mem.indexOf(u8, emitted[0].detail_json, "door:opened") != null);
}

fn writeFile(fixture: *Fixture, relative: []const u8, contents: []const u8) !void {
    const path = try std.fs.path.join(allocator, &.{ fixture.root, relative });
    defer allocator.free(path);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(std.testing.io, dir);
    try cwd.writeFile(std.testing.io, .{ .sub_path = path, .data = contents });
}

// ─── Snapshots ───────────────────────────────────────────────────────────────

test "a snapshot round-trips to the same digest" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    try ops.setPlayState(.playing);
    try ops.step(45); // mid-fall: a state the scene file does not describe
    const mid = fixture.session.stateDigest();

    try ops.snapshot(.{ .name = "mid_fall" });
    try ops.setPlayState(.stopped);
    try expect(fixture.session.stateDigest() != mid);

    try ops.loadSnapshot("mid_fall");
    try expectEqual(mid, fixture.session.stateDigest());
}

test "a snapshot survives a scene reload and becomes the next Play's start" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    try ops.setPlayState(.playing);
    try ops.step(45);
    const mid = fixture.session.stateDigest();
    try ops.snapshot(.{ .name = "mid" });

    // A scene load throws the world away entirely…
    try ops.loadScene("scenes/main.json");
    try expect(fixture.session.stateDigest() != mid);
    // …and the snapshot on disk brings it back.
    try ops.loadSnapshot("mid");
    try expectEqual(mid, fixture.session.stateDigest());
    // Play starts from here now, and the frame counter restarts.
    try expectEqual(@as(u64, 0), fixture.session.frame);
    try ops.setPlayState(.playing);
    try expectEqual(mid, fixture.session.stateDigest());
}

test "a snapshot of a clip that plays backwards, or has for an hour, loads, and the next Play starts there" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();
    const world = &fixture.session.world;
    for ([_]f32{ -12.3, 3700.5 }, [_]f32{ 0, 3600 }) |time, held| {
        try ops.setPlayState(.playing);
        const walker = try world.createNamedEntity("Walker");
        var animator = components.Animator{ .speed = -1, .time = time };
        animator.setClip("Walk");
        try world.setComponent(walker, components.Animator, animator);
        try ops.snapshot(.{ .name = "walking" });
        try ops.setPlayState(.stopped);

        try ops.loadSnapshot("walking");
        for ([_]bool{ false, true }) |playing| {
            if (playing) try ops.setPlayState(.playing);
            const back = world.entitiesWith(components.Animator);
            try expectEqual(@as(usize, 1), back.len);
            const shown = world.getComponent(back[0], components.Animator).?;
            try expectEqualStrings("Walk", shown.getClip());
            try expectEqual(held, shown.time);
        }
        try ops.loadScene("scenes/main.json");
    }
}

test "a snapshot naming a component this build does not have fails, and keeps the world" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    const before = fixture.session.stateDigest();
    try writeFile(&fixture, "snapshots/bogus.json",
        \\{ "zigame_snapshot": 1, "scene": "scenes/main.json", "frame": 3,
        \\  "world": { "zigame_scene": 1, "entities": [
        \\    { "id": 1, "name": "Ghost", "components": { "Telepathy": {} } } ] } }
    );
    try expectError(error.InvalidComponent, ops.loadSnapshot("bogus"));
    try expectEqual(before, fixture.session.stateDigest());
}

test "a snapshot with a parent that is not in the file fails validation" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();
    const before = fixture.session.stateDigest();
    try writeFile(&fixture, "snapshots/orphan.json",
        \\{ "zigame_snapshot": 1, "scene": "scenes/main.json", "frame": 0,
        \\  "world": { "zigame_scene": 1, "entities": [
        \\    { "id": 1, "name": "Child", "parent": 77, "components": {} } ] } }
    );
    try expectError(error.InvalidJson, ops.loadSnapshot("orphan"));
    try expectEqual(before, fixture.session.stateDigest());
}

test "a snapshot name is a name, not a path" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try expectError(error.InvalidField, fixture.ops().snapshot(.{ .name = "" }));
    try expectError(error.InvalidField, fixture.ops().snapshot(.{ .name = "../escape" }));
    try expectError(error.NotFound, fixture.ops().loadSnapshot("never_written"));
}

// ─── Scene tree ──────────────────────────────────────────────────────────────

test "reparent keeps the world transform, and refuses a cycle" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();
    const parent = try ops.spawn(.{
        .name = "Pile",
        .components_json = "{\"Transform\":{\"position\":[3,1,-2],\"scale\":[2,2,2]}}",
    });
    const child = try ops.spawn(.{
        .name = "Crate",
        .components_json = "{\"Transform\":{\"position\":[1,0.5,0]}}",
    });
    const before: [4]f32 = fixture.session.world.getComponent(child, Transform).?.position;

    try ops.reparent(.{ .entity = child, .parent = parent, .keep_world = true });
    try expectEqual(parent, fixture.session.world.getParent(child).?);
    // The LOCAL transform changed (it is under a scaled, moved parent now)…
    const local = fixture.session.world.getComponent(child, Transform).?.position;
    try expect(@abs(local[0] - before[0]) > 0.1);
    // …so that the WORLD transform did not.
    const world_after: [4]f32 = worldPosition(&fixture, child);
    for (0..3) |lane| try std.testing.expectApproxEqAbs(before[lane], world_after[lane], 1e-5);

    // Back to the root, still in the same place.
    try ops.reparent(.{ .entity = child, .parent = null, .keep_world = true });
    try expect(fixture.session.world.getParent(child) == null);
    const rooted: [4]f32 = fixture.session.world.getComponent(child, Transform).?.position;
    for (0..3) |lane| try std.testing.expectApproxEqAbs(before[lane], rooted[lane], 1e-5);

    // A parent inside one's own subtree is a cycle: refused, nothing changed.
    try ops.reparent(.{ .entity = child, .parent = parent });
    try expectError(error.InvalidField, ops.reparent(.{ .entity = parent, .parent = child }));
    try expectError(error.InvalidField, ops.reparent(.{ .entity = parent, .parent = parent }));
    try expectEqual(parent, fixture.session.world.getParent(child).?);
    try expectError(error.NotFound, ops.reparent(.{ .entity = 9999, .parent = null }));
}

test "reparent without keep_world leaves the local transform alone" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();
    const parent = try ops.spawn(.{ .name = "Pile", .components_json = "{\"Transform\":{\"position\":[5,0,0]}}" });
    const child = try ops.spawn(.{ .name = "Crate", .components_json = "{\"Transform\":{\"position\":[1,0,0]}}" });
    try ops.reparent(.{ .entity = child, .parent = parent, .keep_world = false });
    const local = fixture.session.world.getComponent(child, Transform).?.position;
    try std.testing.expectApproxEqAbs(@as(f32, 1), local[0], 1e-6);
    // …which means it moved in the world, to 5 + 1.
    try std.testing.expectApproxEqAbs(@as(f32, 6), worldPosition(&fixture, child)[0], 1e-5);
}

test "reparent with an index reorders siblings, and a same-parent move leaves Transform alone" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();
    const world = &fixture.session.world;
    const pile = try ops.spawn(.{ .name = "Pile", .components_json = "{\"Transform\":{\"position\":[3,1,-2],\"scale\":[2,2,2]}}" });
    var crates: [3]api.Entity = undefined;
    for (&crates, 0..) |*crate, index| {
        var json_buffer: [96]u8 = undefined;
        const json = try std.fmt.bufPrint(&json_buffer, "{{\"Transform\":{{\"position\":[{d},0.3,0.1],\"rotation\":[0,0.38268343,0,0.9238795]}}}}", .{index});
        crate.* = try ops.spawn(.{ .name = "Crate", .components_json = json, .parent = pile });
    }
    const before = world.getComponent(crates[2], Transform).?.*;

    // The last crate to the top: a pure reorder under the parent it has.
    try ops.reparent(.{ .entity = crates[2], .parent = pile, .index = 0 });
    try std.testing.expectEqualSlices(api.Entity, &.{ crates[2], crates[0], crates[1] }, world.getChildren(pile).?);
    // Bit for bit: a reorder is not a reparent, and a matrix round trip would
    // have nudged the last digits.
    try expect(std.mem.eql(u8, std.mem.asBytes(&before), std.mem.asBytes(world.getComponent(crates[2], Transform).?)));
    // The same parent with no index is nothing at all, not a trip to the end.
    try ops.reparent(.{ .entity = crates[2], .parent = pile });
    try std.testing.expectEqualSlices(api.Entity, &.{ crates[2], crates[0], crates[1] }, world.getChildren(pile).?);
    // An index past the end is the end.
    try ops.reparent(.{ .entity = crates[2], .parent = pile, .index = 40 });
    try std.testing.expectEqualSlices(api.Entity, &.{ crates[0], crates[1], crates[2] }, world.getChildren(pile).?);

    // Out of the pile to the top of the scene: a reparent that keeps the
    // world transform AND lands where it was asked to.
    const world_before: [4]f32 = worldPosition(&fixture, crates[1]);
    try ops.reparent(.{ .entity = crates[1], .parent = null, .index = 0 });
    var roots: std.ArrayList(api.Entity) = .empty;
    defer roots.deinit(allocator);
    try world.appendRoots(allocator, &roots);
    try expectEqual(crates[1], roots.items[0]);
    const world_after: [4]f32 = worldPosition(&fixture, crates[1]);
    for (0..3) |lane| try std.testing.expectApproxEqAbs(world_before[lane], world_after[lane], 1e-5);

    // …and back in, second.
    try ops.reparent(.{ .entity = crates[1], .parent = pile, .index = 1 });
    try std.testing.expectEqualSlices(api.Entity, &.{ crates[0], crates[1], crates[2] }, world.getChildren(pile).?);
}

test "moving to the root with no index keeps an unordered scene unordered" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();
    const world = &fixture.session.world;
    const pile = try ops.spawn(.{ .name = "Pile" });
    const crate = try ops.spawn(.{ .name = "Crate", .parent = pile });
    _ = try ops.spawn(.{ .name = "Ground" });
    // "Move to scene root" (the row menu, `scene reparent <id> none`, the
    // tool with no parent): the crate becomes a root at its id's place, as
    // it always did — no explicit root order, so no `"roots"` in the file.
    try ops.reparent(.{ .entity = crate, .parent = null });
    try expect(world.getParent(crate) == null);
    try expectEqual(@as(usize, 0), world.rootOrder().len);
    const json = try @import("../scene/serialization.zig").worldToJson(allocator, world, &fixture.session.registry);
    defer allocator.free(json);
    try expect(std.mem.indexOf(u8, json, "\"roots\"") == null);
}

test "a reordered tree survives save_scene and load_scene through the ops" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();
    const pile = try ops.spawn(.{ .name = "Pile" });
    var crates: [3]api.Entity = undefined;
    for (&crates) |*crate| crate.* = try ops.spawn(.{ .name = "Crate", .parent = pile });
    const sun = try ops.spawn(.{ .name = "Sun" });
    try ops.reparent(.{ .entity = crates[2], .parent = pile, .index = 0 });
    try ops.reparent(.{ .entity = sun, .parent = null, .index = 0 });
    var before: std.ArrayList(api.Entity) = .empty;
    defer before.deinit(allocator);
    try fixture.session.world.appendRoots(allocator, &before);

    try ops.saveScene("scenes/ordered.json");
    // Something else in between, so the load really replaces the world.
    try ops.reparent(.{ .entity = crates[0], .parent = pile, .index = 0 });
    try ops.loadScene("scenes/ordered.json");

    const detail = try ops.getEntity(allocator, pile);
    defer Session.freeEntityDetail(allocator, detail);
    try std.testing.expectEqualSlices(api.Entity, &.{ crates[2], crates[0], crates[1] }, detail.children);
    var after: std.ArrayList(api.Entity) = .empty;
    defer after.deinit(allocator);
    try fixture.session.world.appendRoots(allocator, &after);
    try std.testing.expectEqualSlices(api.Entity, before.items, after.items);
    try expectEqual(sun, after.items[0]);
}

/// The y of each named widget in a `screen_layout` answer, in `names` order.
fn widgetYs(laid: api.ScreenLayout, names: []const []const u8, out: []f32) !void {
    for (names, out) |name, *y| {
        y.* = for (laid.widgets) |widget| {
            if (std.mem.eql(u8, widget.name, name)) break widget.y;
        } else return error.NoSuchWidget;
    }
}

test "reordering a menu's buttons in the tree reorders the menu screen_layout measures" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();
    try writeFile(&fixture, "ui/menu.json",
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 0, "name": "Screen", "components": {"Screen": {"name": "menu"}}},
        \\  {"id": 1, "name": "Menu", "parent": 0, "components": {"Panel": {
        \\    "layout": "column", "gap": 20, "padding": 0, "size": [100, 100],
        \\    "width_mode": "percent", "height_mode": "percent"}}},
        \\  {"id": 2, "name": "Play", "parent": 1, "components": {"Button": {"label": "Play", "size": [200, 100]}}},
        \\  {"id": 3, "name": "Options", "parent": 1, "components": {"Button": {"label": "Options", "size": [200, 100]}}},
        \\  {"id": 4, "name": "Quit", "parent": 1, "components": {"Button": {"label": "Quit", "size": [200, 100]}}}
        \\]}
    );
    // The game that lists it: `screen_layout` finds a screen through the
    // open scene's `Screens` rows.
    try writeFile(&fixture, "scenes/game.json",
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 0, "name": "Game", "components": {"Screens": {"screens": [
        \\    {"name": "menu", "path": "ui/menu.json", "show_on_start": false}]}}}
        \\]}
    );
    try ops.loadScene("scenes/game.json");
    const names = [_][]const u8{ "Play", "Options", "Quit" };
    var ys: [3]f32 = undefined;
    {
        const laid = try ops.screenLayout(allocator, .{ .screen = "menu", .width = 1920, .height = 1080 });
        defer Session.freeScreenLayout(allocator, laid);
        try widgetYs(laid, &names, &ys);
        try expect(ys[0] < ys[1] and ys[1] < ys[2]);
    }

    // What the editor does with the screen open: the tree's drop is
    // `reparent` with an index, then the scene is saved to the screen's file.
    try ops.loadScene("ui/menu.json");
    try ops.reparent(.{ .entity = 4, .parent = 1, .index = 0 });
    try ops.saveScene("ui/menu.json");
    // Back to the game, whose `Screens` list is what `screen_layout` reads.
    try ops.loadScene("scenes/game.json");

    const laid = try ops.screenLayout(allocator, .{ .screen = "menu", .width = 1920, .height = 1080 });
    defer Session.freeScreenLayout(allocator, laid);
    try widgetYs(laid, &names, &ys);
    // Quit is on top now, Play and Options below it, 120 px apart.
    try expect(ys[2] < ys[0] and ys[0] < ys[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 120), ys[0] - ys[2], 0.5);
    // …and the widget list (what `zigame screen <p> layout` prints) is in
    // that order too: Screen, Menu, Quit, Play, Options.
    try std.testing.expectEqualStrings("Quit", laid.widgets[2].name);
    try std.testing.expectEqualStrings("Play", laid.widgets[3].name);
}

fn worldPosition(fixture: *Fixture, entity: api.Entity) math.Vec {
    var position = math.vec3(0, 0, 0);
    var scale = math.vec3(1, 1, 1);
    var rotation = math.qidentity;
    var chain: [16]api.Entity = undefined;
    var depth: usize = 0;
    var walker: ?api.Entity = entity;
    while (walker) |current| {
        if (depth == chain.len) break;
        chain[depth] = current;
        depth += 1;
        walker = fixture.session.world.getParent(current);
    }
    // Root first, so each step applies the parent to the child.
    var index = depth;
    while (index > 0) {
        index -= 1;
        const local = fixture.session.world.getComponent(chain[index], Transform) orelse continue;
        position = position + math.rotate(rotation, scale * local.position);
        rotation = math.qmul(local.rotation, rotation);
        scale = scale * local.scale;
    }
    return position;
}

test "duplicate copies a subtree with new ids and a free name" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();
    const parent = try ops.spawn(.{ .name = "Car", .components_json = "{\"Transform\":{\"position\":[1,0,0]}}" });
    const wheel = try ops.spawn(.{ .name = "Wheel", .components_json = "{\"Transform\":{\"position\":[0,0,1]}}", .parent = parent });

    const made = try ops.duplicate(allocator, &.{parent});
    defer allocator.free(made);
    try expectEqual(@as(usize, 1), made.len);
    try expect(made[0] != parent);
    try expectEqualStrings("Car_2", fixture.session.world.getName(made[0]).?);

    // The whole subtree came along, and the children keep their names: a copy
    // of "Wheel" under "Car_2" is still a wheel.
    const children = fixture.session.world.getChildren(made[0]).?;
    try expectEqual(@as(usize, 1), children.len);
    try expect(children[0] != wheel);
    try expectEqualStrings("Wheel", fixture.session.world.getName(children[0]).?);
    const copied = fixture.session.world.getComponent(children[0], Transform).?.position;
    try std.testing.expectApproxEqAbs(@as(f32, 1), copied[2], 1e-6);

    // A third copy takes the next free suffix, not "Car_2_2".
    const third = try ops.duplicate(allocator, &.{parent});
    defer allocator.free(third);
    try expectEqualStrings("Car_3", fixture.session.world.getName(third[0]).?);
}

test "duplicating a parent and its child copies the child once" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();
    const parent = try ops.spawn(.{ .name = "Car", .components_json = "{\"Transform\":{}}" });
    const wheel = try ops.spawn(.{ .name = "Wheel", .components_json = "{\"Transform\":{}}", .parent = parent });

    const before = fixture.session.world.entityCount();
    const made = try ops.duplicate(allocator, &.{ parent, wheel });
    defer allocator.free(made);
    try expectEqual(@as(usize, 1), made.len);
    // Two new entities, not three.
    try expectEqual(before + 2, fixture.session.world.entityCount());
    try expectError(error.NotFound, ops.duplicate(allocator, &.{9999}));
}

/// Add elements to every component store until its byte array is exactly full,
/// so the next insert into each of them must reallocate. That is the condition
/// under which `duplicate` used to copy the source component OUT OF THE PAGE IT
/// HAD JUST FREED: the copy landed with `0x55` fill (`"UUUU..."` names,
/// `1.466e13` numbers) and the scene file it was saved into carried the garbage.
fn fillEveryStoreToCapacity(session: *Session) !void {
    for (session.registry.allMetas()) |*meta| {
        const store = session.world.stores.get(meta.type_id) orelse continue;
        var guard: usize = 0;
        // Not `len < capacity`: the array grows in byte-sized jumps that need
        // not be a multiple of `elem_size`, so "exactly full" may never happen.
        // "One more element does not fit" is the condition that matters.
        while (store.dense_data.items.len + store.elem_size <= store.dense_data.capacity) {
            const filler = try session.world.createNamedEntity("Filler");
            _ = try session.world.ensureComponentByMeta(filler, meta);
            guard += 1;
            if (guard > 4096) return error.StoreNeverFilled;
        }
    }
}

/// A project file's bytes. Caller frees.
fn readProjectFile(fixture: *Fixture, relative: []const u8) ![]u8 {
    const path = try std.fs.path.join(allocator, &.{ fixture.root, relative });
    defer allocator.free(path);
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(1 << 20));
}

test "duplicate copies every component byte for byte, even when the stores must grow" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();
    const session = fixture.session;

    const source = try ops.spawn(.{ .name = "Everything", .components_json = "{\"Transform\":{\"position\":[1,2,3]}}" });
    // Every built-in component, so no store sits this test out.
    for (session.registry.allMetas()) |*meta| _ = try session.world.ensureComponentByMeta(source, meta);
    // A string field is what made the corruption visible in the first place.
    try ops.setComponent(.{ .entity = source, .component = "Tag", .fields_json = "{\"value\":\"keystone\"}" });

    try fillEveryStoreToCapacity(session);

    const made = try ops.duplicate(allocator, &.{source});
    defer allocator.free(made);
    try expectEqual(@as(usize, 1), made.len);

    for (session.registry.allMetas()) |*meta| {
        const original = session.world.getComponentByMeta(source, meta) orelse return error.ComponentMissing;
        const copy = session.world.getComponentByMeta(made[0], meta) orelse return error.CopyMissing;
        try std.testing.expectEqualSlices(u8, original[0..meta.size], copy[0..meta.size]);
    }

    // And it survives the serializer: the scene reads back to the same bytes,
    // which a garbage float or an over-long string would not.
    try ops.saveScene("scenes/dup.json");
    const written = try readProjectFile(&fixture, "scenes/dup.json");
    defer allocator.free(written);
    try expect(std.mem.indexOf(u8, written, "keystone") != null);
    try expect(std.mem.indexOf(u8, written, "UUUU") == null);

    try ops.loadScene("scenes/dup.json");
    try ops.saveScene("scenes/dup-again.json");
    const reread = try readProjectFile(&fixture, "scenes/dup-again.json");
    defer allocator.free(reread);
    try expectEqualStrings(written, reread);
}

// ─── Replays ─────────────────────────────────────────────────────────────────

test "a replay keeps input and checkpoints beyond sixteen rows on one frame" {
    var fixture = try Fixture.init("top_down_2d");
    defer fixture.deinit();
    var recording = try harness.Replay.init(allocator, .{ .scene = "scenes/main.json" });
    defer recording.deinit();
    try fixture.ops().setPlayState(.playing);
    for (0..17) |index| {
        var buffer: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, "Key{d}", .{index});
        try recording.addInput(0, .{ .kind = .key, .name = name, .phase = .hold });
        try fixture.ops().injectInput(.{ .kind = .key, .name = name, .phase = .hold });
    }
    try recording.addInput(0, .{ .kind = .key, .name = "D", .phase = .hold });
    try fixture.ops().injectInput(.{ .kind = .key, .name = "D", .phase = .hold });
    try fixture.ops().step(30);
    try recording.addDigest(30, fixture.session.stateDigest());
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try writeFile(&fixture, "replays/many-inputs.replay", text);
    const result = try fixture.ops().replay(allocator, .{ .path = "replays/many-inputs.replay" });
    defer Session.freeReplayResult(allocator, result);
    try expect(result.reproduced());
    try expectEqual(@as(u32, 0), result.skipped_inputs);
}

test "a replay reports the frame a planted divergence happens on" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();

    // What the run really does is what a recording IS, so learn it first.
    try writeFile(&fixture, "replays/measure.replay",
        \\{"zigame_replay":1,"scene":"scenes/main.json","seed":1,"step":0.016666668}
        \\{"frame":10}
    );
    const measured = try ops.replay(allocator, .{ .path = "replays/measure.replay", .digests = true });
    defer Session.freeReplayResult(allocator, measured);
    try expect(measured.reproduced());
    try expectEqual(@as(u64, 11), measured.frames);
    try expectEqual(@as(usize, 11), measured.digests.len);
    // Something happens in this scene, or the test below would prove nothing.
    try expect(measured.digests[0] != measured.digests[10]);

    // The truth, written down: it reproduces.
    const good = try std.fmt.allocPrint(allocator,
        \\{{"zigame_replay":1,"scene":"scenes/main.json","seed":1}}
        \\{{"frame":5,"digest":"{x:0>16}"}}
        \\{{"frame":10}}
    , .{measured.digests[5]});
    defer allocator.free(good);
    try writeFile(&fixture, "replays/good.replay", good);
    const same = try ops.replay(allocator, .{ .path = "replays/good.replay" });
    defer Session.freeReplayResult(allocator, same);
    try expect(same.reproduced());
    try expectEqual(@as(?u64, null), same.diverged_frame);
    try expectEqual(measured.final_digest, same.final_digest);
    // Digests were not asked for this time.
    try expectEqual(@as(usize, 0), same.digests.len);

    // A lie, written down: the FIRST frame that disagrees is the answer.
    const bad = try std.fmt.allocPrint(allocator,
        \\{{"zigame_replay":1,"scene":"scenes/main.json","seed":1}}
        \\{{"frame":5,"digest":"{x:0>16}"}}
        \\{{"frame":8,"digest":"{x:0>16}"}}
        \\{{"frame":10}}
    , .{ measured.digests[5] ^ 1, measured.digests[8] ^ 1 });
    defer allocator.free(bad);
    try writeFile(&fixture, "replays/bug.replay", bad);
    const diverged = try ops.replay(allocator, .{ .path = "replays/bug.replay" });
    defer Session.freeReplayResult(allocator, diverged);
    try expect(!diverged.reproduced());
    try expectEqual(@as(?u64, 5), diverged.diverged_frame);
    try expectEqual(measured.digests[5], diverged.diverged_digest.?);
    try expectEqual(measured.digests[5] ^ 1, diverged.expected_digest.?);
}

test "running a replay does not touch the live session" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();

    try writeFile(&fixture, "replays/bug.replay",
        \\{"zigame_replay":1,"scene":"scenes/main.json","seed":1}
        \\{"frame":30}
    );
    // Put the live world somewhere no scene file describes.
    try ops.setPlayState(.playing);
    try ops.step(7);
    const live_digest = fixture.session.stateDigest();
    const live_frame = fixture.session.frame;
    try expectEqual(@as(u64, 7), live_frame);

    const result = try ops.replay(allocator, .{ .path = "replays/bug.replay" });
    defer Session.freeReplayResult(allocator, result);
    try expectEqual(@as(u64, 31), result.frames);
    // The replay ran 31 frames of its own and this world did not move one.
    try expectEqual(live_digest, fixture.session.stateDigest());
    try expectEqual(live_frame, fixture.session.frame);
    try expectEqual(api.PlayState.playing, ops.getPlayState());
    // …and its 31 frames are not this session's, so the perf line is untouched.
    try expect(fixture.session.timings.frames == 7);
}

test "a replay injects its rows, and --until stops early" {
    var fixture = try Fixture.init("top_down_2d");
    defer fixture.deinit();
    const ops = fixture.ops();
    try writeFile(&fixture, "replays/walk.replay",
        \\{"zigame_replay":1,"scene":"scenes/main.json","seed":1}
        \\{"frame":1,"kind":"action","name":"right","phase":"hold"}
        \\{"frame":90}
    );
    const walked = try ops.replay(allocator, .{ .path = "replays/walk.replay", .digests = true });
    defer Session.freeReplayResult(allocator, walked);
    try expectEqual(@as(u64, 91), walked.frames);

    // Stopping early is a different run, and it says so in one number.
    const early = try ops.replay(allocator, .{ .path = "replays/walk.replay", .until = 10, .digests = true });
    defer Session.freeReplayResult(allocator, early);
    try expectEqual(@as(u64, 11), early.frames);
    try expectEqual(@as(usize, 11), early.digests.len);
    // The player is somewhere else after 90 frames of walking than after 10.
    try expect(early.final_digest != walked.final_digest);
    // Up to frame 10 the two runs are the same run.
    for (early.digests, walked.digests[0..early.digests.len]) |left, right| {
        try expectEqual(left, right);
    }
}

test "a replay that is not there, or not a replay, says which" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try expectError(error.NotFound, fixture.ops().replay(allocator, .{ .path = "replays/never.replay" }));
    try expectError(error.InvalidField, fixture.ops().replay(allocator, .{ .path = "" }));
    try writeFile(&fixture, "replays/junk.replay", "not json at all\n");
    try expectError(error.InvalidJson, fixture.ops().replay(allocator, .{ .path = "replays/junk.replay" }));
}

// ─── The two lists ───────────────────────────────────────────────────────────

test "list_snapshots reads the headers, and lists a broken file with its reason" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();

    try expectEqual(@as(usize, 0), (try ops.listSnapshots(allocator)).len);

    try ops.setPlayState(.playing);
    try ops.step(12);
    const mid = fixture.session.stateDigest();
    try ops.snapshot(.{ .name = "mid_fall" });
    try ops.step(5);
    try ops.snapshot(.{ .name = "after" });
    try writeFile(&fixture, "snapshots/broken.json", "{ \"nope\": 1 }");

    const list = try ops.listSnapshots(allocator);
    defer Session.freeSnapshotSummaries(allocator, list);
    try expectEqual(@as(usize, 3), list.len);
    // Sorted by name, so two calls answer in the same order.
    try expectEqualStrings("after", list[0].name);
    try expectEqualStrings("broken", list[1].name);
    try expectEqualStrings("mid_fall", list[2].name);

    try expectEqual(@as(u64, 12), list[2].frame);
    try expectEqual(mid, list[2].digest);
    try expectEqualStrings("scenes/main.json", list[2].scene);
    try expectEqualStrings("", list[2].reason);
    // The broken one is LISTED, not an error: seeing it is the point.
    try expect(list[1].reason.len != 0);
    try expectEqual(@as(u64, 0), list[1].frame);
}

test "list_replays reads the headers without parsing the rows" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();

    try expectEqual(@as(usize, 0), (try ops.listReplays(allocator)).len);

    try writeFile(&fixture, "replays/walk.replay",
        \\{"zigame_replay":1,"project":"proj","scene":"scenes/main.json","seed":7,"step":0.016666668}
        \\{"frame":0,"kind":"action","name":"right","phase":"hold"}
        \\{"frame":120,"digest":"9a3c1f0e77b21d04"}
    );
    // One row this build cannot parse must not hide the recording.
    try writeFile(&fixture, "replays/patched.replay",
        \\{"zigame_replay":1,"scene":"scenes/main.json","seed":1}
        \\{"frame":4,"kind":"nonsense"}
        \\{"frame":40}
    );
    try writeFile(&fixture, "replays/junk.replay", "definitely not a replay\n");

    const list = try ops.listReplays(allocator);
    defer Session.freeReplaySummaries(allocator, list);
    try expectEqual(@as(usize, 3), list.len);
    try expectEqualStrings("junk", list[0].name);
    try expect(list[0].reason.len != 0);

    try expectEqualStrings("patched", list[1].name);
    try expectEqualStrings("", list[1].reason);
    try expectEqual(@as(u64, 41), list[1].frames);

    try expectEqualStrings("walk", list[2].name);
    try expectEqual(@as(u64, 121), list[2].frames);
    try expectEqual(@as(u64, 7), list[2].seed);
    try expectEqualStrings("scenes/main.json", list[2].scene);
}

// ─── The live timings ────────────────────────────────────────────────────────

test "get_timings reads the accumulator without measuring anything" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();

    const idle = try ops.getTimings(allocator);
    defer Session.freeBenchResult(allocator, idle);
    try expectEqual(@as(u32, 0), idle.frames);
    try expectEqual(harness.bench.SystemTimings.systemCount(), idle.systems.len);

    try ops.setPlayState(.playing);
    try ops.step(10);
    const digest_before = fixture.session.stateDigest();

    const measured = try ops.getTimings(allocator);
    defer Session.freeBenchResult(allocator, measured);
    try expectEqual(@as(u32, 10), measured.frames);
    try expect(measured.entities >= 5);
    try expect(measured.baseline_ms_per_frame == null);
    try expect(!measured.regressed);
    // Reading the numbers is not running frames: nothing moved.
    try expectEqual(@as(u64, 10), fixture.session.frame);
    try expectEqual(digest_before, fixture.session.stateDigest());
    try expectEqual(api.PlayState.playing, ops.getPlayState());
    // Every system is named, in tick order, so the caller can print them.
    try expectEqualStrings("physics", measured.systems[0].name);
    try expectEqualStrings("behaviours", measured.systems[1].name);
    try expectEqualStrings("ui", measured.systems[7].name);
    // The crowd (Phase 25) came last, so every older baseline's index holds.
    try expectEqualStrings("crowd", measured.systems[8].name);
}

// ─── Frame numbering across Stop ─────────────────────────────────────────────

test "Stop is the end of an epoch: a fresh Play starts at frame 0 everywhere" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    const ops = fixture.ops();

    try ops.setPlayState(.playing);
    try ops.step(10);
    try expectEqual(@as(u64, 10), fixture.session.frame);
    try expect(fixture.session.timings.frames == 10);
    const seq_before = fixture.session.event_log.total;
    try expect(seq_before > 0);

    try ops.setPlayState(.stopped);
    try expectEqual(@as(u64, 0), fixture.session.frame);
    try expect(fixture.session.timings.frames == 0);
    // The ring was emptied, but `seq` is the session's, not the epoch's: it is
    // how a reader knows events were dropped, so it never goes backwards.
    try expect(fixture.session.event_log.total > seq_before);

    try ops.setPlayState(.playing);
    try expectEqual(@as(u64, 0), fixture.session.frame);
    try ops.step(5);
    try expectEqual(@as(u64, 5), fixture.session.frame);
}

test "injected input is recorded on the frame it was injected on, after a fresh Play" {
    var fixture = try Fixture.init("top_down_2d");
    defer fixture.deinit();
    const ops = fixture.ops();

    var recording = try harness.Replay.init(allocator, .{
        .project = "proj",
        .scene = "scenes/main.json",
        .seed = fixture.session.seed,
        .step = Session.fixed_dt,
    });
    defer recording.deinit();
    fixture.session.setRecorder(&recording);
    defer fixture.session.setRecorder(null);

    // A first session, thrown away by Stop.
    try ops.setPlayState(.playing);
    try ops.step(20);
    try ops.setPlayState(.stopped);

    // The recording the editor's Record button makes starts HERE.
    recording.entries.clearRetainingCapacity();
    try ops.setPlayState(.playing);
    try ops.step(5);
    try ops.injectInput(.{ .kind = .action, .name = "right", .phase = .press, .frames = 3 });
    try ops.step(5);

    try expectEqual(@as(usize, 1), recording.entries.items.len);
    // Absolute frames, and frame 5 of this Play is what the row says. Without
    // the Stop reset it would read 25 and replay against a world that never was.
    try expectEqual(@as(u64, 5), recording.entries.items[0].frame);
    try expectEqualStrings("right", recording.entries.items[0].name());
}
// ─── Allocations per frame ───────────────────────────────────────────────────
//
// The counter is real (docs/TESTING.md → "What is counted"): `Session.allocator`
// is a `bench.CountingAllocator` and `tickSystems` folds the delta it saw while
// the systems ran into `timings`. These tests pin the three things that make the
// number worth gating on — it is per FRAME, it is the TICK's and nobody else's,
// and it moves when the simulation really does allocate.

/// Allocations the tick made per frame over `frames`, measured after a warm-up
/// so script loading and body building (all of it on the first frame) are not
/// mistaken for the steady state.
fn steadyAllocationsPerFrame(fixture: *Fixture, warmup: u32, frames: u32) !f64 {
    return steadyPerFrame(fixture, warmup, frames, "allocations");
}

/// The same for the blocks of memory the scripts ask for.
fn steadyScriptBlocksPerFrame(fixture: *Fixture, warmup: u32, frames: u32) !f64 {
    return steadyPerFrame(fixture, warmup, frames, "script_blocks");
}

fn steadyPerFrame(fixture: *Fixture, warmup: u32, frames: u32, comptime counter: []const u8) !f64 {
    const ops = fixture.ops();
    try ops.step(warmup);
    const before = @field(fixture.session.timings, counter);
    try ops.step(frames);
    const delta = @field(fixture.session.timings, counter) - before;
    return @as(f64, @floatFromInt(delta)) / @as(f64, @floatFromInt(frames));
}

test "an empty world's tick allocates nothing at all, on any frame" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try fixture.ops().setPlayState(.playing);
    try fixture.ops().step(30);

    // The mean is the number the report prints; the worst frame is the strong
    // statement, because a mean of zero is also what one allocation on one
    // frame out of thirty rounds to.
    try expectEqual(@as(f64, 0), fixture.session.timings.allocationsPerFrame());
    try expectEqual(@as(u64, 0), fixture.session.timings.worst_frame_allocations);
}

test "a script that builds tables every frame raises the script blocks, not the allocations" {
    var quiet = try Fixture.init("empty");
    defer quiet.deinit();
    try writeFile(&quiet, "scripts/quiet.lua", "function on_update(self, dt)\n  return\nend\n");
    _ = try quiet.ops().spawn(.{
        .name = "Quiet",
        .components_json = "{\"Script\":{\"path\":\"scripts/quiet.lua\",\"enabled\":true}}",
    });
    try quiet.ops().setPlayState(.playing);
    const quiet_rate = try steadyScriptBlocksPerFrame(&quiet, 5, 20);

    var greedy = try Fixture.init("empty");
    defer greedy.deinit();
    try writeFile(&greedy, "scripts/greedy.lua",
        \\function on_update(self, dt)
        \\  local rubbish = {}
        \\  for index = 1, 16 do rubbish[index] = { value = index } end
        \\  return rubbish
        \\end
        \\
    );
    _ = try greedy.ops().spawn(.{
        .name = "Greedy",
        .components_json = "{\"Script\":{\"path\":\"scripts/greedy.lua\",\"enabled\":true}}",
    });
    try greedy.ops().setPlayState(.playing);
    const greedy_rate = try steadyScriptBlocksPerFrame(&greedy, 5, 20);

    // Seventeen Lua tables a frame, every one of them a heap block: the gap is
    // wide enough that this is not a threshold anyone will have to tune.
    try expect(greedy_rate > quiet_rate + 16);
    // This is exactly the regression `bench --compare` fails on, with no
    // tolerance, on every machine. The memory itself comes from the script
    // runtime's pool: once it is warm, not one of those blocks is asked of
    // the host, on any frame.
    try expectEqual(@as(f64, 0), try steadyAllocationsPerFrame(&greedy, 400, 400));
}

// What a template's and two example games' frames ask of the host, with
// their scripts reading and writing components as a game does (`get` builds
// eleven blocks, a vector three). 611 and 553 a frame before the pool.
test "a game whose scripts read components every frame allocates next to nothing" {
    for ([_][]const u8{ "platformer", "knockabout", "sky_climb" }) |name| {
        var fixture = try Fixture.init(name);
        defer fixture.deinit();
        try fixture.ops().setPlayState(.playing);
        const rate = try steadyAllocationsPerFrame(&fixture, 300, 300);
        const blocks = try steadyScriptBlocksPerFrame(&fixture, 1, 60);
        errdefer std.debug.print("{s}: {d:.2} allocations, {d:.1} script blocks a frame\n", .{ name, rate, blocks });
        try expect(blocks > 20); // its scripts do run
        try expect(rate < 2);
    }
}

test "the count is the tick's: what happens between two frames is not counted" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const ops = fixture.ops();
    try writeFile(&fixture, "scripts/quiet.lua", "function on_update(self, dt)\n  return\nend\n");
    _ = try ops.spawn(.{
        .name = "Quiet",
        .components_json = "{\"Script\":{\"path\":\"scripts/quiet.lua\",\"enabled\":true}}",
    });
    try ops.setPlayState(.playing);
    try ops.step(5);

    // What one steady frame of this world costs, whatever that is.
    const before_frame = fixture.session.timings.allocations;
    try ops.step(1);
    const one_frame = fixture.session.timings.allocations - before_frame;
    // `endFrame` cleared the frame's own bucket, so the next frame starts from
    // zero instead of inheriting this one.
    try expectEqual(@as(u64, 0), fixture.session.timings.frame_allocations);

    // Sixty-four allocations through the SAME allocator, between two frames —
    // an op answering a question, the editor drawing, the renderer taking a
    // screenshot. None of it is a frame's work and none of it may be counted.
    const mark = fixture.session.timings.allocations;
    const count_before = fixture.session.counting.count;
    var junk: [64][]u8 = undefined;
    for (&junk) |*block| block.* = try fixture.session.allocator.alloc(u8, 64);
    for (junk) |block| fixture.session.allocator.free(block);
    try expect(fixture.session.counting.count >= count_before + 64);
    try expectEqual(mark, fixture.session.timings.allocations);

    // And the frame after all that is measured on its own, from zero.
    try ops.step(1);
    try expectEqual(one_frame, fixture.session.timings.allocations - mark);
}

test "Stop clears the allocation count with the rest of the timings" {
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();
    const ops = fixture.ops();
    try ops.setPlayState(.playing);
    try ops.step(4);
    // The platformer's own scripts allocate for real — every `get`/`set` builds
    // a Lua table — so this is a live number and not a zero that proves nothing.
    try expect(fixture.session.timings.allocations > 0);

    try ops.setPlayState(.stopped);
    try expectEqual(@as(u64, 0), fixture.session.timings.allocations);
    try expectEqual(@as(u64, 0), fixture.session.timings.worst_frame_allocations);
    try expectEqual(@as(u64, 0), fixture.session.timings.frame_allocations);
}
