//! The four crowd tools on a real session through the agent's handler
//! (docs/SCALE.md → "The doors"): `crowd_stats`, `crowd_spawn`, `crowd_query`
//! and `crowd_damage` answer JSON the way the CLI and the `/` rows print it,
//! a missing argument is the caller's mistake by name, and a read-only turn
//! refuses the two that change the rows and lets the two that read through.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scene_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,30,40]},"Camera":{"active":true}}},
    \\{"id":1,"name":"Base","parent":null,"components":{"Transform":{"position":[20,0,0]},"Tag":{"value":"base"}}},
    \\{"id":2,"name":"Swarm","parent":null,"components":{"Transform":{"position":[0,0,0]},"Crowd":{"capacity":200,"spawn_at_start":30,"spawn_radius":2,"region_size":60,"target_tag":"base"}}}
    \\]}
;

/// What `AgentSession.toolGate` does during a read-only turn.
const Gate = struct {
    fn refuses(_: *anyopaque, name: []const u8) bool {
        return tools.mutates(name);
    }
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    arena_state: std.heap.ArenaAllocator,
    gate: Gate = .{},

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "proj/scenes/main.json", .data = scene_json });
        const session = try ops_mod.Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        session.crowds.threads = 2;
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session, .arena_state = .init(allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn call(self: *Fixture, read_only: bool, name: []const u8, arguments_json: []const u8) !std.json.ObjectMap {
        const arena = self.arena_state.allocator();
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        tools.call(.{
            .arena = arena,
            .io = std.testing.io,
            .ops = self.session.agentOps(),
            .project_dir = self.root,
            .gate = if (read_only) .{ .ctx = &self.gate, .refuses = Gate.refuses } else null,
        }, name, arguments.object, &out, &problem) catch |err| {
            if (problem.len > 0) std.debug.print("{s}: {s}\n", .{ name, problem });
            return err;
        };
        return (try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{})).object;
    }

    /// The first text block of a reply, parsed as JSON.
    fn answer(self: *Fixture, reply: std.json.ObjectMap) !std.json.Value {
        const text = reply.get("content").?.array.items[0].object.get("text").?.string;
        return std.json.parseFromSliceLeaky(std.json.Value, self.arena_state.allocator(), text, .{});
    }
};

fn isError(reply: std.json.ObjectMap) bool {
    const flag = reply.get("isError") orelse return false;
    return flag.bool;
}

test "crowd_stats, crowd_spawn, crowd_query and crowd_damage answer JSON through the agent's handler" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const stats = try fixture.answer(try fixture.call(false, "crowd_stats", "{}"));
    try expect(stats.object.get("threads").?.integer >= 1);
    const crowds = stats.object.get("crowds").?.array.items;
    try expectEqual(@as(usize, 1), crowds.len);
    try expectEqual(@as(i64, 2), crowds[0].object.get("entity").?.integer);
    try expectEqualStrings("Swarm", crowds[0].object.get("name").?.string);
    try expectEqual(@as(i64, 30), crowds[0].object.get("alive").?.integer);
    try expectEqual(@as(i64, 200), crowds[0].object.get("capacity").?.integer);
    try expect(crowds[0].object.get("phase_ms").?.object.get("steer") != null);

    const spawned = try fixture.answer(try fixture.call(false, "crowd_spawn", "{\"entity\":2,\"count\":20,\"position\":[8,0,8],\"radius\":1}"));
    try expectEqual(@as(i64, 20), spawned.object.get("spawned").?.integer);
    try expectEqual(@as(i64, 50), spawned.object.get("alive").?.integer);

    const query = try fixture.answer(try fixture.call(false, "crowd_query", "{\"entity\":2,\"position\":[8,0,8],\"radius\":2,\"max\":3}"));
    try expectEqual(@as(i64, 20), query.object.get("count").?.integer);
    const units = query.object.get("units").?.array.items;
    try expectEqual(@as(usize, 3), units.len);
    try expect(units[0].object.get("id").?.integer > 0);
    try expect(units[0].object.get("health") != null);

    const damaged = try fixture.answer(try fixture.call(false, "crowd_damage", "{\"entity\":2,\"position\":[8,0,8],\"radius\":2}"));
    try expectEqual(@as(i64, 20), damaged.object.get("affected").?.integer);
    try expectEqual(@as(i64, 20), damaged.object.get("killed").?.integer);
    try expectEqual(@as(i64, 30), damaged.object.get("alive").?.integer);
    // …and the trace has their rows.
    const rows = try fixture.session.ops().events(allocator, .{ .kind = "crowd_death", .max = 100 });
    defer ops_mod.Session.freeEventRecords(allocator, rows);
    try expectEqual(@as(usize, 16), rows.len);

    // A wrong entity is the op's refusal, in the reply rather than a protocol error.
    const wrong = try fixture.call(false, "crowd_query", "{\"entity\":1,\"position\":[0,0,0],\"radius\":2}");
    try expect(isError(wrong));
    // A missing position is the caller's mistake, named.
    try std.testing.expectError(error.InvalidParams, fixture.call(false, "crowd_damage", "{\"entity\":2,\"radius\":2}"));
    try std.testing.expectError(error.InvalidParams, fixture.call(false, "crowd_query", "{\"entity\":2,\"position\":[0,0,0],\"radius\":2,\"max\":5000}"));
}

test "a read-only turn refuses crowd_spawn and crowd_damage and lets crowd_stats and crowd_query through" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expect(tools.mutates("crowd_spawn"));
    try expect(tools.mutates("crowd_damage"));
    try expect(!tools.mutates("crowd_stats"));
    try expect(!tools.mutates("crowd_query"));
    const before = fixture.session.stateDigest();
    for ([_][2][]const u8{
        .{ "crowd_spawn", "{\"entity\":2,\"count\":1}" },
        .{ "crowd_damage", "{\"entity\":2,\"position\":[0,0,0],\"radius\":1}" },
    }) |refused| {
        const reply = try fixture.call(true, refused[0], refused[1]);
        try expect(isError(reply));
        try expectEqualStrings(tools.read_only_turn_refusal, reply.get("content").?.array.items[0].object.get("text").?.string);
    }
    try expectEqual(before, fixture.session.stateDigest());
    const stats = try fixture.answer(try fixture.call(true, "crowd_stats", "{}"));
    try expectEqual(@as(i64, 30), stats.object.get("crowds").?.array.items[0].object.get("alive").?.integer);
    const query = try fixture.answer(try fixture.call(true, "crowd_query", "{\"entity\":2,\"position\":[0,0,0],\"radius\":5}"));
    try expectEqual(@as(i64, 30), query.object.get("count").?.integer);
}
