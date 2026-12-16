//! The prefab doors through a real `Session` on a real
//! project folder: `make_prefab`, `instantiate`, `apply_prefab`,
//! `revert_overrides` and `list_prefabs`, the scene file they leave, hot
//! reload of a prefab edited on disk, `check`, and the Phase 12 gate's clause
//! — one player prefab in two levels with one override, read back by `check`.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const prefab = @import("../scene/prefab.zig");
const World = @import("../ecs/world.zig").World;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;
const allocator = std.testing.allocator;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(options: struct { git: bool = false }) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = options.git });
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

    fn world(self: *Fixture) *World {
        return &self.session.world;
    }

    fn findNamed(self: *Fixture, name: []const u8) !Entity {
        var iter = self.world().entityIterator();
        while (iter.next()) |entity| {
            if (std.mem.eql(u8, self.world().getName(entity) orelse "", name)) return entity;
        }
        return error.EntityMissing;
    }

    fn write(self: *Fixture, rel: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, rel });
        defer allocator.free(path);
        if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(std.testing.io, parent);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }

    fn read(self: *Fixture, rel: []const u8) ![]u8 {
        return self.session.project.readFile(allocator, rel, 1 << 20);
    }

    /// A player: a capsule with a hat under it.
    fn spawnPlayer(self: *Fixture) !Entity {
        const player = try self.ops().spawn(.{ .name = "Player", .components_json =
            \\{"Transform":{"position":[2,0,-1]},"MeshRenderer":{"mesh":"cylinder","material":"blue"},"Tag":{"value":"player"}}
        });
        _ = try self.ops().spawn(.{ .name = "Hat", .parent = player, .components_json =
            \\{"Transform":{"position":[0,1.2,0]},"MeshRenderer":{"mesh":"cone","material":"red"}}
        });
        return player;
    }

    fn childNamed(self: *Fixture, parent: Entity, name: []const u8) ?Entity {
        for (self.world().getChildren(parent) orelse &.{}) |child| {
            if (std.mem.eql(u8, self.world().getName(child) orelse "", name)) return child;
        }
        return null;
    }

    fn material(self: *Fixture, entity: Entity) []const u8 {
        return self.world().getComponent(entity, components.MeshRenderer).?.getMaterial();
    }

    /// Run two watcher scans (see -> stable) and let the session apply them.
    fn syncFromDisk(self: *Fixture) void {
        const watcher = self.session.watcher.?;
        watcher.scanOnce();
        watcher.scanOnce();
        _ = self.session.pump();
    }
};

test "scene guard: apply_prefab never writes over a prefab file that does not load" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const player = try fixture.spawnPlayer();
    const made = try fixture.ops().makePrefab(allocator, .{ .entity = player });
    defer Session.freeMadePrefab(allocator, made);
    const hat = fixture.childNamed(player, "Hat").?;
    try fixture.ops().setComponent(.{ .entity = hat, .component = "MeshRenderer", .fields_json = "{\"material\":\"gold\"}" });
    const broken = "{\"zigame_prefab\":1,\"entities\":[";
    try fixture.write("prefabs/player.json", broken);
    try expectError(error.InvalidField, fixture.ops().applyPrefab(allocator, .{ .entity = hat }));
    const held = try fixture.read("prefabs/player.json");
    defer allocator.free(held);
    try expectEqualStrings(broken, held);
}

test "make_prefab writes the file, the entity becomes its instance, and the scene keeps one entry" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const player = try fixture.spawnPlayer();
    const made = try fixture.ops().makePrefab(allocator, .{ .entity = player });
    defer Session.freeMadePrefab(allocator, made);
    try expectEqualStrings("prefabs/player.json", made.path);

    // The prefab: the subtree, its root at the origin.
    const text = try fixture.read("prefabs/player.json");
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"Hat\"") != null);
    try expect(std.mem.indexOf(u8, text, "[2, 0, -1]") == null);

    // The scene: one entry naming it, placed where the player stood.
    try fixture.ops().saveScene("scenes/main.json");
    const scene = try fixture.read("scenes/main.json");
    defer allocator.free(scene);
    try expect(std.mem.indexOf(u8, scene, "\"prefab\"") != null);
    try expect(std.mem.indexOf(u8, scene, "[2, 0, -1]") != null);
    try expect(std.mem.indexOf(u8, scene, "\"Hat\"") == null);

    // A second make over the same file is refused: a prefab is never overwritten.
    try expectError(error.InvalidField, fixture.ops().makePrefab(allocator, .{ .entity = player, .path = "prefabs/player.json" }));
    // A prefab outside prefabs/ is refused too.
    try expectError(error.InvalidField, fixture.ops().makePrefab(allocator, .{ .entity = player, .path = "scenes/player.json" }));

    // Reloading the scene gives back the same world.
    const digest_before = fixture.session.stateDigest();
    try fixture.ops().loadScene("scenes/main.json");
    try expectEqual(digest_before, fixture.session.stateDigest());
}

test "an instance placed at a position that is not a finite number is refused before it is made" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const player = try fixture.spawnPlayer();
    const made = try fixture.ops().makePrefab(allocator, .{ .entity = player });
    defer Session.freeMadePrefab(allocator, made);
    const before = fixture.world().entityCount();
    try expectError(error.InvalidField, fixture.ops().instantiate(.{ .path = made.path, .position = .{ std.math.inf(f32), 0, 0 } }));
    try expectEqual(before, fixture.world().entityCount());
}

test "instantiate, get_entity's overrides, revert and apply through the ops" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const player = try fixture.spawnPlayer();
    const made = try fixture.ops().makePrefab(allocator, .{ .entity = player });
    defer Session.freeMadePrefab(allocator, made);

    const second = try fixture.ops().instantiate(.{ .path = "prefabs/player.json", .position = .{ -4, 0, 0 }, .name = "Rival" });
    try expectEqualStrings("Rival", fixture.world().getName(second).?);
    try expectEqual(@as(f32, -4), fixture.world().getComponent(second, components.Transform).?.position[0]);
    const second_hat = fixture.childNamed(second, "Hat").?;

    // One override on the second instance's hat: get_entity says so.
    try fixture.ops().setComponent(.{ .entity = second_hat, .component = "MeshRenderer", .fields_json = "{\"material\":\"gold\"}" });
    const detail = try fixture.ops().getEntity(allocator, second_hat);
    defer Session.freeEntityDetail(allocator, detail);
    try expect(std.mem.indexOf(u8, detail.prefab_json, "\"source\":\"prefabs/player.json\"") != null);
    try expect(std.mem.indexOf(u8, detail.prefab_json, "\"component\":\"MeshRenderer\",\"field\":\"material\",\"kind\":\"changed\"") != null);
    // The components are the EFFECTIVE values.
    try expect(std.mem.indexOf(u8, detail.components_json, "\"gold\"") != null);

    // Revert that field; then override again and apply it to the prefab.
    try fixture.ops().revertOverrides(.{ .entity = second_hat, .component = "MeshRenderer", .field = "material" });
    try expectEqualStrings("red", fixture.material(second_hat));
    try fixture.ops().setComponent(.{ .entity = second_hat, .component = "MeshRenderer", .fields_json = "{\"material\":\"gold\"}" });
    const applied = try fixture.ops().applyPrefab(allocator, .{ .entity = second_hat });
    defer Session.freeAppliedPrefab(allocator, applied);
    try expectEqual(@as(u32, 1), applied.instances);
    // The first instance follows the prefab; the file says gold.
    try expectEqualStrings("gold", fixture.material(fixture.childNamed(player, "Hat").?));
    const text = try fixture.read("prefabs/player.json");
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"gold\"") != null);
    // Where the applied instance stood did not go into the prefab.
    try expect(std.mem.indexOf(u8, text, "[-4, 0, 0]") == null);

    // A whole-instance revert keeps the placement.
    try fixture.ops().setComponent(.{ .entity = second, .component = "Tag", .fields_json = "{\"value\":\"rival\"}" });
    try fixture.ops().revertOverrides(.{ .entity = second });
    try expectEqualStrings("player", fixture.world().getComponent(second, components.Tag).?.slice());
    try expectEqual(@as(f32, -4), fixture.world().getComponent(second, components.Transform).?.position[0]);

    // An entity outside any instance has nothing to revert.
    const lamp = try fixture.ops().spawn(.{ .name = "Lamp" });
    try expectError(error.InvalidField, fixture.ops().revertOverrides(.{ .entity = lamp }));
    try expectError(error.InvalidField, fixture.ops().applyPrefab(allocator, .{ .entity = lamp }));
}

test "instantiate standing puts the instance's feet on the point, under a parent too, and names it Player_2" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const player = try fixture.spawnPlayer();
    const made = try fixture.ops().makePrefab(allocator, .{ .entity = player });
    defer Session.freeMadePrefab(allocator, made);

    // The prefab's root is a 1 m cylinder at its origin: its feet are half a
    // metre under it, so standing on the floor at y 0 puts the root at 0.5.
    const standing = try fixture.ops().instantiate(.{ .path = made.path, .position = .{ 3, 0, -2 }, .standing = true });
    const placed = fixture.world().getComponent(standing, components.Transform).?.position;
    try std.testing.expectApproxEqAbs(@as(f32, 3), placed[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), placed[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -2), placed[2], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), @import("../scene/footprint.zig").lowestPoint(fixture.world(), standing, null).?, 1e-5);
    // A second Player is Player_2, the way a duplicate is named.
    try expectEqualStrings("Player_2", fixture.world().getName(standing).?);

    // Without `standing` the point is where the ROOT goes, as before.
    const exact = try fixture.ops().instantiate(.{ .path = made.path, .position = .{ 0, 0, 0 } });
    try std.testing.expectApproxEqAbs(@as(f32, 0), fixture.world().getComponent(exact, components.Transform).?.position[1], 1e-5);
    try expectEqualStrings("Player_3", fixture.world().getName(exact).?);

    // Under a parent ten metres up, the point is the parent's: the feet land
    // at world y 10, the root at local 0.5.
    const shelf = try fixture.ops().spawn(.{ .name = "Shelf", .components_json = "{\"Transform\":{\"position\":[0,10,0]}}" });
    const on_shelf = try fixture.ops().instantiate(.{ .path = made.path, .position = .{ 1, 0, 0 }, .parent = shelf, .standing = true });
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), fixture.world().getComponent(on_shelf, components.Transform).?.position[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 10), @import("../scene/footprint.zig").lowestPoint(fixture.world(), on_shelf, null).?, 1e-4);
}

test "make and apply refuse while playing; instantiate works mid-play and Stop takes it away" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const player = try fixture.spawnPlayer();
    const made = try fixture.ops().makePrefab(allocator, .{ .entity = player });
    defer Session.freeMadePrefab(allocator, made);
    const count = fixture.world().entityCount();
    try fixture.ops().setPlayState(.playing);
    try expectError(error.PlayInProgress, fixture.ops().applyPrefab(allocator, .{ .entity = player }));
    const lamp = try fixture.ops().spawn(.{ .name = "Lamp" });
    try expectError(error.PlayInProgress, fixture.ops().makePrefab(allocator, .{ .entity = lamp }));
    _ = try fixture.ops().instantiate(.{ .path = "prefabs/player.json" });
    try fixture.ops().setPlayState(.stopped);
    try expectEqual(count, fixture.world().entityCount());
}

test "duplicating an instance makes a second instance; duplicating a member makes a plain copy" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const player = try fixture.spawnPlayer();
    const made = try fixture.ops().makePrefab(allocator, .{ .entity = player });
    defer Session.freeMadePrefab(allocator, made);
    const copies = try fixture.ops().duplicate(allocator, &.{player});
    defer allocator.free(copies);
    try expectEqual(@as(?Entity, copies[0]), prefab.instanceRoot(fixture.world(), copies[0]));
    const hat = fixture.childNamed(player, "Hat").?;
    const hat_copies = try fixture.ops().duplicate(allocator, &.{hat});
    defer allocator.free(hat_copies);
    try expect(fixture.world().getComponent(hat_copies[0], prefab.Link) == null);

    try fixture.ops().saveScene("scenes/main.json");
    const scene = try fixture.read("scenes/main.json");
    defer allocator.free(scene);
    var entries: usize = 0;
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, scene, cursor, "\"source\": \"prefabs/player.json\"")) |at| : (cursor = at + 1) entries += 1;
    cursor = 0;
    while (std.mem.indexOfPos(u8, scene, cursor, "\"prefab\": \"prefabs/player.json\"")) |at| : (cursor = at + 1) entries += 1;
    try expectEqual(@as(usize, 2), entries);
}

test "list_prefabs counts where it is used, in the files and in the open scene, and says why one does not load" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const player = try fixture.spawnPlayer();
    const made = try fixture.ops().makePrefab(allocator, .{ .entity = player });
    defer Session.freeMadePrefab(allocator, made);
    _ = try fixture.ops().instantiate(.{ .path = "prefabs/player.json" });
    try fixture.ops().saveScene("scenes/main.json");
    try fixture.write("prefabs/broken.json", "{\"zigame_scene\": 1, \"entities\": []}");

    const list = try fixture.ops().listPrefabs(allocator);
    defer Session.freePrefabSummaries(allocator, list);
    try expectEqual(@as(usize, 2), list.len);
    try expectEqualStrings("prefabs/broken.json", list[0].path);
    try expect(std.mem.indexOf(u8, list[0].problem, "exactly one root") != null);
    try expectEqualStrings("prefabs/player.json", list[1].path);
    try expectEqualStrings("Player", list[1].name);
    try expectEqual(@as(u32, 2), list[1].entities);
    try expectEqual(@as(u32, 2), list[1].used_by);
    try expectEqual(@as(u32, 2), list[1].in_scene);
    try expectEqualStrings("", list[1].problem);
}

test "a prefab edited on disk reaches its instances in the live world, keeping their overrides" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const player = try fixture.spawnPlayer();
    const made = try fixture.ops().makePrefab(allocator, .{ .entity = player });
    defer Session.freeMadePrefab(allocator, made);
    const second = try fixture.ops().instantiate(.{ .path = "prefabs/player.json" });
    try fixture.ops().setComponent(.{ .entity = second, .component = "MeshRenderer", .fields_json = "{\"material\":\"green\"}" });
    const hat = fixture.childNamed(second, "Hat").?;

    // An agent edits the prefab file by hand: the body turns white, the hat black.
    const text = try fixture.read("prefabs/player.json");
    defer allocator.free(text);
    const whiter = try std.mem.replaceOwned(u8, allocator, text, "\"blue\"", "\"white\"");
    defer allocator.free(whiter);
    const edited = try std.mem.replaceOwned(u8, allocator, whiter, "\"red\"", "\"black\"");
    defer allocator.free(edited);
    try fixture.write("prefabs/player.json", edited);
    fixture.syncFromDisk();

    try expectEqual(@as(u32, 1), fixture.session.prefab_reloads);
    try expectEqualStrings("white", fixture.material(player));
    try expectEqualStrings("black", fixture.material(fixture.childNamed(player, "Hat").?));
    // The second instance keeps its own body colour and takes the new hat;
    // its hat is the same entity it was.
    try expectEqualStrings("green", fixture.material(second));
    try expectEqualStrings("black", fixture.material(hat));
    try expectEqual(@as(?Entity, second), fixture.world().getParent(hat));

    // A broken edit changes nothing and is one error line.
    try fixture.write("prefabs/player.json", "{ nope");
    fixture.syncFromDisk();
    try expectEqualStrings("white", fixture.material(player));
    try expectEqual(@as(u32, 1), fixture.session.prefab_reloads);
}

test "check points at the instance: a missing prefab and a cycle are errors, a stale override a warning" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("prefabs/a.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "A", "parent": null, "components": {} },
        \\  { "id": 1, "name": "B", "parent": 0, "prefab": "prefabs/b.json" } ] }
    );
    try fixture.write("prefabs/b.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "B", "parent": null, "components": {} },
        \\  { "id": 1, "name": "A", "parent": 0, "prefab": "prefabs/a.json" } ] }
    );
    try fixture.write("prefabs/hat.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "Hat", "parent": null, "components": { "Transform": {} } } ] }
    );
    try fixture.write("scenes/level.json",
        \\{
        \\  "zigame_scene": 1,
        \\  "entities": [
        \\    { "id": 0, "name": "Camera", "parent": null, "components": { "Transform": {}, "Camera": {} } },
        \\    { "id": 4, "name": "Ghost", "parent": null, "prefab": "prefabs/nope.json" }
        \\  ]
        \\}
    );
    try fixture.write("scenes/stale.json",
        \\{
        \\  "zigame_scene": 1,
        \\  "entities": [
        \\    { "id": 0, "name": "Camera", "parent": null, "components": { "Transform": {}, "Camera": {} } },
        \\    { "id": 3, "name": "Hat", "parent": null,
        \\      "prefab": { "source": "prefabs/hat.json", "overrides": { "7": { "name": "Gone" } } } }
        \\  ]
        \\}
    );
    try fixture.write("scenes/badfield.json",
        \\{
        \\  "zigame_scene": 1,
        \\  "entities": [
        \\    { "id": 0, "name": "Camera", "parent": null, "components": { "Transform": {}, "Camera": {} } },
        \\    { "id": 6, "name": "Hat", "parent": null, "prefab": "prefabs/hat.json",
        \\      "components": { "Transform": { "wobble": 3 } } }
        \\  ]
        \\}
    );
    const report = try fixture.ops().check(allocator);
    defer Session.freeCheckResult(allocator, report);
    var missing = false;
    var cycle = false;
    var stale = false;
    var unknown_field = false;
    for (report.diagnostics) |diagnostic| {
        const path = diagnostic.path orelse continue;
        if (std.mem.eql(u8, path, "scenes/level.json") and diagnostic.severity == .err and std.mem.indexOf(u8, diagnostic.message, "prefabs/nope.json does not exist") != null) {
            try expectEqual(@as(?u32, 5), diagnostic.line);
            missing = true;
        }
        if (std.mem.eql(u8, path, "prefabs/a.json") and std.mem.indexOf(u8, diagnostic.message, "contains itself") != null) {
            try expectEqual(@as(?u32, 3), diagnostic.line);
            cycle = true;
        }
        if (std.mem.eql(u8, path, "scenes/stale.json") and diagnostic.severity == .warn and std.mem.indexOf(u8, diagnostic.message, "no longer has") != null) {
            try expectEqual(@as(?u32, 5), diagnostic.line);
            stale = true;
        }
        // An override naming a field the component does not have is the
        // scene format's error — pointed at the instance that says it.
        if (std.mem.eql(u8, path, "scenes/badfield.json") and diagnostic.severity == .err and std.mem.indexOf(u8, diagnostic.message, "wobble") != null) {
            try expectEqual(@as(?u32, 5), diagnostic.line);
            unknown_field = true;
        }
    }
    try expect(missing and cycle and stale and unknown_field);
    try expect(!report.ok);
}

test "a missing prefab refuses a scene load with its name, and the world stays" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("scenes/level.json",
        \\{ "zigame_scene": 1, "entities": [ { "id": 4, "name": "Ghost", "parent": null, "prefab": "prefabs/nope.json" } ] }
    );
    const count = fixture.world().entityCount();
    try expectError(error.NotFound, fixture.ops().loadScene("scenes/level.json"));
    try expectEqual(count, fixture.world().entityCount());
}

test "the gate's clause: one player prefab in two levels with one override, a plain file check reads back" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    // Level one: the person makes the player a prefab.
    const player = try fixture.spawnPlayer();
    const made = try fixture.ops().makePrefab(allocator, .{ .entity = player });
    defer Session.freeMadePrefab(allocator, made);
    try fixture.ops().saveScene("scenes/level1.json");

    // Level two: the same prefab, with ONE override — a gold hat.
    try fixture.write("scenes/level2.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "Camera", "parent": null, "components": { "Transform": { "position": [0, 2, 8] }, "Camera": {} } } ] }
    );
    try fixture.ops().loadScene("scenes/level2.json");
    const instance = try fixture.ops().instantiate(.{ .path = "prefabs/player.json", .position = .{ 0, 0, 0 } });
    const hat = fixture.childNamed(instance, "Hat").?;
    try fixture.ops().setComponent(.{ .entity = hat, .component = "MeshRenderer", .fields_json = "{\"material\":\"gold\"}" });
    try fixture.ops().saveScene("scenes/level2.json");

    // The file holds the instance and exactly that one override.
    const level2 = try fixture.read("scenes/level2.json");
    defer allocator.free(level2);
    try expect(std.mem.indexOf(u8, level2, "\"source\": \"prefabs/player.json\"") != null);
    try expect(std.mem.indexOf(u8, level2, "\"material\": \"gold\"") != null);
    try expect(std.mem.indexOf(u8, level2, "\"cone\"") == null);

    // `check` reads both levels and the prefab without a finding about them.
    const report = try fixture.ops().check(allocator);
    defer Session.freeCheckResult(allocator, report);
    for (report.diagnostics) |diagnostic| {
        const path = diagnostic.path orelse continue;
        const ours = std.mem.startsWith(u8, path, "prefabs/") or std.mem.eql(u8, path, "scenes/level1.json") or std.mem.eql(u8, path, "scenes/level2.json");
        if (ours and diagnostic.severity != .info) {
            std.debug.print("unexpected: {s}: {s}\n", .{ path, diagnostic.message });
            return error.UnexpectedDiagnostic;
        }
    }

    // Each level loads back as it was left.
    try fixture.ops().loadScene("scenes/level1.json");
    const one = prefab.instanceRoot(fixture.world(), (try fixture.findNamed("Player"))).?;
    try expectEqualStrings("red", fixture.material(fixture.childNamed(one, "Hat").?));
    try fixture.ops().loadScene("scenes/level2.json");
    const two = prefab.instanceRoot(fixture.world(), (try fixture.findNamed("Player"))).?;
    try expectEqualStrings("gold", fixture.material(fixture.childNamed(two, "Hat").?));
    // And a second save of an untouched level is the same bytes.
    try fixture.ops().saveScene("scenes/level2.json");
    const again = try fixture.read("scenes/level2.json");
    defer allocator.free(again);
    try expectEqualStrings(level2, again);
}

test "the prefab ops cross the mailbox like every other op" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    const player = try fixture.spawnPlayer();
    const Worker = struct {
        fn run(ops: api.Ops, entity: Entity, out: *u32, done: *std.atomic.Value(bool)) void {
            defer done.store(true, .release);
            const made = ops.makePrefab(allocator, .{ .entity = entity }) catch return;
            defer Session.freeMadePrefab(allocator, made);
            _ = ops.instantiate(.{ .path = made.path }) catch return;
            const list = ops.listPrefabs(allocator) catch return;
            defer Session.freePrefabSummaries(allocator, list);
            out.* = list[0].in_scene;
        }
    };
    var in_scene: u32 = 0;
    var done = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ fixture.session.threadSafeOps(), player, &in_scene, &done });
    while (!done.load(.acquire)) {
        _ = fixture.session.pump();
        try std.Thread.yield();
    }
    thread.join();
    try expectEqual(@as(u32, 2), in_scene);
}
