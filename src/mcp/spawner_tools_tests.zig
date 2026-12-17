//! **Many similar things as the agent meets them** (docs/PROJECT_FORMAT.md →
//! "Spawners"): the ball game made in two calls, a scene file of a few hundred
//! bytes for 500 bouncing balls, the same game played twice and after a reload;
//! the `next:` line a run of similar spawns hears; `unpack_spawner` and a
//! `get_entities` read by spawner through `tools.call`.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const components = @import("../components/mod.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Reminder = tools.CheckpointReminder;
const SpawnCopy = components.spawner_mod.SpawnCopy;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    arena_state: std.heap.ArenaAllocator,
    reminder: Reminder = .{},
    /// Calls the agent made.
    calls: usize = 0,

    fn init() !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .root = undefined, .session = undefined, .arena_state = .init(allocator) };
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(std.testing.io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "balls" });
        errdefer allocator.free(self.root);
        var project = try ops_mod.Project.createWithOptions(allocator, self.root, "empty", "Balls", .{ .git = false });
        project.deinit();
        self.session = try ops_mod.Session.open(allocator, std.testing.io, self.root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    /// The agent's call, as the server makes it; answers the reply's text
    /// blocks joined by newlines.
    fn call(self: *Fixture, name: []const u8, arguments_json: []const u8) ![]const u8 {
        const arena = self.arena_state.allocator();
        self.calls += 1;
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = self.session.agentOps(), .project_dir = self.root, .reminder = &self.reminder };
        try tools.call(ctx, name, arguments.object, &out, &problem);
        const reply = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
        var text: std.Io.Writer.Allocating = .init(arena);
        for (reply.object.get("content").?.array.items) |block| {
            if (block.object.get("text")) |said| try text.writer.print("{s}\n", .{said.string});
        }
        return text.written();
    }

    fn callf(self: *Fixture, name: []const u8, comptime format: []const u8, format_args: anytype) ![]const u8 {
        return self.call(name, try std.fmt.allocPrint(self.arena_state.allocator(), format, format_args));
    }

    fn copies(self: *Fixture) usize {
        return self.session.world.entitiesWith(SpawnCopy).len;
    }

    /// Play from the scene as saved, `frames` fixed steps, and the digest.
    fn playFor(self: *Fixture, frames: u32) !u64 {
        const door = self.session.ops();
        try door.setPlayState(.playing);
        try door.step(frames);
        const digest = self.session.stateDigest();
        try door.setPlayState(.stopped);
        return digest;
    }
};

fn has(text: []const u8, needle: []const u8) bool {
    if (std.mem.indexOf(u8, text, needle) != null) return true;
    std.debug.print("\n\"{s}\" is not in:\n{s}\n", .{ needle, text[0..@min(text.len, 1500)] });
    return false;
}

/// The id the answer to `spawn` names.
fn spawnedId(answer: []const u8) !api.Entity {
    const start = (std.mem.indexOf(u8, answer, "\"entity\":") orelse return error.NoEntity) + "\"entity\":".len;
    var end = start;
    while (end < answer.len and std.ascii.isDigit(answer[end])) end += 1;
    return std.fmt.parseInt(api.Entity, answer[start..end], 10);
}

/// The digest of the ball game's first frame: 500 copies where the grid and
/// the seed put them, with the speed and colour their rows drew; the same on
/// every machine (docs/TESTING.md → "Determinism"). Re-pin it in the commit
/// that moves it on purpose.
const ball_game_first_frame: u64 = 0x3cfa47c14b0633f2;

test "the ball game: one spawner bursts 500 bouncing balls in two agent calls, a few hundred bytes of scene, one digest" {
    const fixture = try Fixture.init();
    defer fixture.deinit();

    // Call 1: the ground and the ball the spawner copies (a sample on the ground, to the side).
    const made = try fixture.call("edit_entities",
        \\{"edits":[
        \\ {"do":"spawn","name":"Ground","components":{"Transform":{"position":[0,-0.5,-3],"scale":[12,1,12]},"MeshRenderer":{"mesh":"cube","material":"ground"},
        \\   "RigidBody":{"motion":"static"},"Collider":{"shape":"box","size":[6,0.5,6]}}},
        \\ {"do":"spawn","name":"Ball","components":{"Transform":{"position":[4.5,0.2,1.5],"scale":[0.4,0.4,0.4]},"MeshRenderer":{"mesh":"sphere"},"Material":{},
        \\   "RigidBody":{"restitution":0.8},"Collider":{"shape":"sphere","radius":0.2}}}]}
    );
    try expect(has(made, "spawned 2"));
    var template: api.Entity = 0;
    var iter = fixture.session.world.entityIterator();
    while (iter.next()) |entity| {
        if (std.mem.eql(u8, fixture.session.world.getName(entity) orelse "", "Ball")) template = entity;
    }
    // Call 2: the spawner — 500 copies in a 10 x 5 x 10 grid above the ground,
    // each thrown at its own speed in its own colour.
    const spawner = try spawnedId(try fixture.callf("spawn",
        \\{{"name":"Balls","components":{{"Transform":{{"position":[0,3,-3]}},
        \\ "Spawner":{{"prefab":{d},"burst":500,"layout":"grid","grid":[10,5,10],"spacing":[0.5,0.5,0.5],"seed":7,
        \\  "variations":[{{"field":"velocity","min":[-1.5,0,-1.5,0],"max":[1.5,3,1.5,0]}},
        \\               {{"field":"Material.base_color","min":[0.2,0.2,0.2,1],"max":[1,1,1,1]}}]}}}}}}
    , .{template}));
    try expectEqual(@as(usize, 2), fixture.calls);
    const made_in = fixture.calls;

    // The scene file: the spawner and its template, not 500 balls.
    _ = try fixture.call("save_scene", "{\"path\":\"scenes/main.json\"}");
    const path = try std.fs.path.join(fixture.arena_state.allocator(), &.{ fixture.root, "scenes", "main.json" });
    const file = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, fixture.arena_state.allocator(), .limited(1 << 20));
    const ball_at = std.mem.indexOf(u8, file, "\"name\": \"Ball\"").?;
    const balls_at = std.mem.indexOf(u8, file, "\"name\": \"Balls\"").?;
    std.debug.print("\nball game: made in {d} agent calls; scene file {d} bytes, the spawner's entity {d} bytes, one saved ball {d}\n", .{ made_in, file.len, file.len - balls_at, balls_at - ball_at });
    try expect(file.len < 6 * 1024);
    // All 500 cost the file less than the one ball it saves as their template.
    try expect(file.len - balls_at < balls_at - ball_at);

    // Played: 500 real balls on the first frame, in the grid, with the
    // seed's colours; the same frame on every machine.
    const door = fixture.session.ops();
    try door.setPlayState(.playing);
    try door.step(1);
    try expectEqual(@as(usize, 500), fixture.copies());
    const first_frame = fixture.session.stateDigest();
    if (first_frame != ball_game_first_frame) std.debug.print("ball game: first frame digest 0x{x}\n", .{first_frame});
    try expectEqual(ball_game_first_frame, first_frame);
    // Two seconds of falling and bouncing: all 500 are still there.
    try door.step(120);
    try expectEqual(@as(usize, 500), fixture.copies());
    try door.setPlayState(.stopped);
    try expectEqual(@as(usize, 0), fixture.copies());
    _ = spawner;

    // The same game twice, and after the scene is read back: one digest.
    const once = try fixture.playFor(120);
    try expectEqual(once, try fixture.playFor(120));
    try door.loadScene("scenes/main.json");
    try expectEqual(once, try fixture.playFor(120));
}

test "the fifth spawn in a row with the same components names the Spawner in a next: line" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    for (0..Reminder.similar_first - 1) |index| {
        const answer = try fixture.callf("spawn", "{{\"name\":\"Tree {d}\",\"components\":{{\"Transform\":{{\"position\":[{d},0,0]}},\"MeshRenderer\":{{\"mesh\":\"cone\"}}}}}}", .{ index, index });
        try expect(std.mem.indexOf(u8, answer, "Spawner") == null);
    }
    const fifth = try fixture.call("spawn", "{\"name\":\"Tree 5\",\"components\":{\"MeshRenderer\":{\"mesh\":\"cone\"},\"Transform\":{\"position\":[5,0,0]}}}");
    try expect(has(fifth, "next: 5 spawns in a row with the same components. Many similar things are ONE Spawner"));
    // Other components start a new run; so does any other tool.
    const other = try fixture.call("spawn", "{\"name\":\"Rock\",\"components\":{\"Transform\":{}}}");
    try expect(std.mem.indexOf(u8, other, "ONE Spawner") == null);
}

test "unpack_spawner and a get_entities read by spawner, as the agent calls them" {
    const fixture = try Fixture.init();
    defer fixture.deinit();
    const template = try spawnedId(try fixture.call("spawn", "{\"name\":\"Ball\",\"components\":{\"Transform\":{\"position\":[0,-40,0]},\"MeshRenderer\":{\"mesh\":\"sphere\"},\"Material\":{}}}"));
    const spawner = try spawnedId(try fixture.callf("spawn",
        \\{{"name":"Balls","components":{{"Transform":{{}},"Spawner":{{"prefab":{d},"burst":8,"layout":"ring","radius":3,
        \\  "variations":[{{"field":"Material.base_color","min":[0,0,0,1],"max":[1,1,1,1]}}]}}}}}}
    , .{template}));

    // Stopped, a read by spawner says where the copies come from.
    const stopped = try fixture.callf("get_entities", "{{\"spawner\":{d}}}", .{spawner});
    try expect(has(stopped, "made at Play"));

    const door = fixture.session.ops();
    try door.setPlayState(.playing);
    try door.step(1);
    const read = try fixture.callf("get_entities", "{{\"spawner\":{d},\"components\":[\"Material\"]}}", .{spawner});
    try expect(has(read, "\"matched\":8"));
    try expect(has(read, "\"differs\":[\"Transform.position\",\"Material.base_color\"]"));
    const playing = try fixture.callf("unpack_spawner", "{{\"entity\":{d}}}", .{spawner});
    try expect(has(playing, "Nothing was unpacked: stop the game first"));
    try door.setPlayState(.stopped);

    const since = fixture.reminder.since.load(.monotonic);
    const unpacked = try fixture.callf("unpack_spawner", "{{\"entity\":{d}}}", .{spawner});
    try expect(has(unpacked, try std.fmt.allocPrint(fixture.arena_state.allocator(), "Spawner {d} made 8 ordinary entities", .{spawner})));
    try expectEqual(since + 1, fixture.reminder.since.load(.monotonic));
    try expectEqual(@as(usize, 0), fixture.copies());
}
