//! **`check` on scenes that are open**: what one plays is asked of it as it is there, before
//! it is saved, while the game plays, and with a level open on top of it.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const scene_set = @import("../scene/scene_set.zig");
const serialization = @import("../scene/serialization.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const halt =
    \\{ "speakers": [ { "id": "guard", "name": "Guard", "entity": "Guard" }, { "id": "hero", "name": "Mira", "entity": "Hero" } ],
    \\  "lines": [ { "who": "guard", "say": "Halt!" }, { "who": "hero", "say": "Good evening.", "do": "start harbour" } ] }
;
const harbour =
    \\{ "title": "To the harbour", "on": "bell", "steps": [ { "id": "gate", "text": "Get through", "on": "gate_open" } ] }
;
const guard_json = "{\"Talk\":{\"file\":\"talks/gate.talk.json\"}}";
const list_json = "{\"Quests\":{\"quests\":[{\"name\":\"harbour\"}]}}";

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
        var project = try Project.createWithOptions(allocator, root, "empty", "Open", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.project.writeFile("talks/gate.talk.json", halt);
        try session.project.writeFile("quests/harbour.quest.json", harbour);
        return .{ .tmp = tmp, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.tmp.cleanup();
    }

    fn spawn(self: *Fixture, name: []const u8, components_json: []const u8) !Entity {
        return self.session.ops().spawn(.{ .name = name, .components_json = components_json });
    }

    /// Everything `check` says, a line each.
    fn expectSaid(self: *Fixture, expected: []const u8) !void {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const result = try self.session.ops().check(arena);
        var said: std.Io.Writer.Allocating = .init(arena);
        for (result.diagnostics) |diagnostic| {
            try said.writer.print("{s} {s}: {s}\n", .{ @tagName(diagnostic.severity), diagnostic.path orelse "", diagnostic.message });
        }
        try expectEqualStrings(expected, said.written());
    }
};

test "check: what only the open scene plays is asked of it, before anything is saved" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const world = &fixture.session.world;
    _ = try fixture.spawn("Hero", "{}");
    const guard = try fixture.spawn("Guard", guard_json);
    _ = try fixture.spawn("Game", list_json);
    try fixture.expectSaid("");
    // What is wrong in it is told before it is saved as well.
    try world.setName(guard, "Warden");
    const bell = try fixture.spawn("Bell", "{\"Switch\":{\"trigger\":\"interact\",\"action\":\"interac\"}}");
    try fixture.expectSaid(
        \\warn scenes/main.json: "Bell" (id 5): Switch.action is "interac", which is no action of the project's input map, so nobody can use it (did you mean "interact"?)
        \\warn talks/gate.talk.json: speakers[0]: nobody in scenes/main.json is called "Guard"
        \\
    );
    world.destroyEntity(bell);
    try world.setName(guard, "Guard");
    // One that really nobody plays is told all the same.
    try fixture.session.project.writeFile("talks/yard.talk.json", halt);
    try fixture.expectSaid("warn talks/yard.talk.json: nothing in a scene plays this; its names were held against scenes/main.json\n");
}

test "check: while the game plays, the scene it began with counts, and not what the game made of it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    _ = try fixture.spawn("Hero", "{}");
    const guard = try fixture.spawn("Guard", guard_json);
    _ = try fixture.spawn("Game", list_json);
    try session.ops().setPlayState(.playing);
    session.world.destroyEntity(guard);
    try session.ops().step(1);
    try fixture.expectSaid("");
    // The game went on to another scene.
    try session.project.writeFile("scenes/yard.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Eye\",\"parent\":null,\"components\":{\"Transform\":{},\"Camera\":{}}}]}");
    try session.ops().loadSceneWith(.{ .path = "scenes/yard.json", .mode = .additive });
    try session.ops().loadSceneWith(.{ .path = "scenes/main.json", .mode = .unload });
    try expectEqualStrings("scenes/yard.json", session.scene_path.?);
    try expectEqual(api.PlayState.playing, session.play_state);
    try fixture.expectSaid("");
}

test "check: a level open on top of the start scene is asked by itself, with that scene under it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try session.project.writeFile("scenes/yard.json", "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Crate\",\"parent\":null,\"components\":{\"Transform\":{}}}]}");
    _ = try fixture.spawn("Hero", "{}");
    _ = try fixture.spawn("Game", list_json);
    _ = try fixture.spawn("Yard", "{\"SubScenes\":{\"scenes\":[{\"path\":\"scenes/yard.json\"}]}}");
    try session.ops().saveScene("scenes/main.json");
    try session.ops().loadSceneWith(.{ .path = "scenes/yard.json", .mode = .additive });
    try session.ops().setActiveScene("scenes/yard.json");
    const guard = try fixture.spawn("Guard", guard_json);
    _ = try fixture.spawn("Yard's own list", list_json);
    const before = try serialization.worldToJson(allocator, &session.world, &session.registry);
    defer allocator.free(before);
    const members = session.world.entitiesWith(scene_set.SceneMember).len;
    try fixture.expectSaid("");
    // Looked at, and nothing else: who gets which id in the file is for a save to say.
    const after = try serialization.worldToJson(allocator, &session.world, &session.registry);
    defer allocator.free(after);
    try expectEqualStrings(before, after);
    try expectEqual(members, session.world.entitiesWith(scene_set.SceneMember).len);
    if (session.world.getComponent(guard, scene_set.SceneMember)) |member| try expect(member.file_id == scene_set.null_entity);
    // The same while it plays.
    try session.ops().setPlayState(.playing);
    session.world.destroyEntity(guard);
    try session.ops().step(1);
    try fixture.expectSaid("");
}
