//! The `run_lua` tool on a real session (the rule as amended
//! 2026-09-27): the agent's chunk writes the world and answers its value and
//! what it touched as one JSON block; a Lua error is the tool's error, its
//! words first, and what the chunk had done is taken back; a read-only turn's
//! gate (the one `AgentSession.toolGate` is) refuses it and nothing runs; the
//! budget stops a loop and `io` is not there; and it is a mutating tool the
//! hosted CLI asks about rather than one its allowlist takes silently.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const agent_api = @import("../agent/api.zig");
const components = @import("../components/mod.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// What `AgentSession.toolGate` does during a read-only turn: refuse every
/// tool `tools.mutates` names.
const Gate = struct {
    closed: bool = true,

    fn refuses(ctx: *anyopaque, name: []const u8) bool {
        const self: *Gate = @ptrCast(@alignCast(ctx));
        if (!self.closed) return false;
        return tools.mutates(name);
    }
};

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    arena_state: std.heap.ArenaAllocator,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "platformer", "proj", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session, .arena_state = .init(allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn context(self: *Fixture, gate: ?*Gate) tools.Context {
        return .{
            .arena = self.arena_state.allocator(),
            .io = std.testing.io,
            // The agent's door, as the mailbox runs it.
            .ops = self.session.agentOps(),
            .project_dir = self.root,
            .gate = if (gate) |closed| .{ .ctx = closed, .refuses = Gate.refuses } else null,
        };
    }

    fn call(self: *Fixture, gate: ?*Gate, arguments_json: []const u8) !std.json.ObjectMap {
        const arena = self.arena_state.allocator();
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        try tools.call(self.context(gate), "run_lua", arguments.object, &out, &problem);
        return (try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{})).object;
    }
};

fn block(reply: std.json.ObjectMap, index: usize) []const u8 {
    return reply.get("content").?.array.items[index].object.get("text").?.string;
}

fn isError(reply: std.json.ObjectMap) bool {
    const flag = reply.get("isError") orelse return false;
    return flag.bool;
}

test "the run_lua tool writes the world and answers the chunk's value and every entity it touched" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const player = fixture.session.findEntityByName("Player").?;

    const reply = try fixture.call(null, "{\"code\":\"local p = zigame.world.find('Player') p:set('Transform', { position = { y = 4 } }) for i = 1, 2 do zigame.world.spawn('Marker ' .. i) end return { player = p, markers = 2 }\"}");
    try expect(!isError(reply));
    const answer = try std.json.parseFromSliceLeaky(std.json.Value, fixture.arena_state.allocator(), block(reply, 0), .{});
    const value = answer.object.get("value").?.object;
    try expectEqual(@as(i64, @intCast(player)), value.get("player").?.integer);
    try expectEqual(@as(i64, 2), value.get("markers").?.integer);
    const touched = answer.object.get("touched").?.array.items;
    try expectEqual(@as(usize, 3), touched.len);
    try expectEqualStrings("Player", touched[0].object.get("name").?.string);
    try expectEqualStrings("Transform", touched[0].object.get("set").?.array.items[0].string);
    try expectEqualStrings("Marker 1", touched[1].object.get("name").?.string);
    try expectEqual(true, touched[1].object.get("spawned").?.bool);
    try expect(answer.object.get("playing") == null);
    // The World, read back.
    try expectEqual(@as(f32, 4), fixture.session.world.getComponent(player, components.Transform).?.position[1]);
    try expect(fixture.session.findEntityByName("Marker 2") != null);
}

test "a Lua error is the tool's error, its words first, and what the chunk had done is taken back" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const code = "zigame.world.spawn('Half')\\nzigame.save.write('slot')\\nzigame.world.find('Nobody'):set('Transform', {})";
    const reply = try fixture.call(null, "{\"code\":\"" ++ code ++ "\"}");
    try expect(isError(reply));
    const words = block(reply, 0);
    try expect(std.mem.startsWith(u8, words, "run_lua:3:"));
    try expect(std.mem.endsWith(u8, words, "\nThe game is as it was before the chunk (1 change taken back): correct it and send all of it again. Not taken back: zigame.save.write."));
    const answer = (try std.json.parseFromSliceLeaky(std.json.Value, arena, block(reply, 1), .{})).object;
    try expect(std.mem.startsWith(u8, answer.get("error").?.string, "run_lua:3:"));
    try expectEqual(@as(usize, 0), answer.get("touched").?.array.items.len);
    try expectEqual(@as(i64, 1), answer.get("taken_back").?.integer);
    try expectEqualStrings("zigame.save.write", answer.get("not_taken_back").?.array.items[0].string);
    try expect(fixture.session.findEntityByName("Half") == null);

    // Asked to, it keeps what the chunk did and lists it.
    const kept = try fixture.call(null, "{\"keep_changes\":true,\"code\":\"" ++ code ++ "\"}");
    try expect(isError(kept));
    try expect(std.mem.indexOf(u8, block(kept, 0), "taken back") == null);
    const listed = (try std.json.parseFromSliceLeaky(std.json.Value, arena, block(kept, 1), .{})).object;
    try expectEqualStrings("Half", listed.get("touched").?.array.items[0].object.get("name").?.string);
    try expect(listed.get("taken_back") == null);
    try expect(fixture.session.findEntityByName("Half") != null);
}

test "a read-only turn's gate refuses run_lua and nothing runs" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var gate: Gate = .{};
    const before = fixture.session.stateDigest();
    const reply = try fixture.call(&gate, "{\"code\":\"zigame.world.spawn('Sneaky')\"}");
    try expect(isError(reply));
    try expectEqualStrings(tools.read_only_turn_refusal, block(reply, 0));
    try expectEqual(before, fixture.session.stateDigest());
    try expect(fixture.session.findEntityByName("Sneaky") == null);
    // The turn over, the same call runs.
    gate.closed = false;
    const later = try fixture.call(&gate, "{\"code\":\"zigame.world.spawn('Sneaky')\"}");
    try expect(!isError(later));
    try expect(fixture.session.findEntityByName("Sneaky") != null);
}

test "through the tool the budget stops a runaway loop, io is not there, and the world is as it was" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const before = fixture.session.stateDigest();
    const loop = try fixture.call(null, "{\"code\":\"while true do pcall(function() while true do end end) end\"}");
    try expect(isError(loop));
    try expect(std.mem.indexOf(u8, block(loop, 0), "exceeded 5000000 instructions") != null);
    const file = try fixture.call(null, "{\"code\":\"io.open('project.json', 'w'):write('gone')\"}");
    try expect(isError(file));
    try expect(std.mem.indexOf(u8, block(file, 0), "global 'io'") != null);
    const nothing = try fixture.call(null, "{\"code\":\"return io, os, load, require, debug, package\"}");
    try expect(!isError(nothing));
    try expect(std.mem.startsWith(u8, block(nothing, 0), "{\"value\":[null,null,null,null,null,null]"));
    try expectEqual(before, fixture.session.stateDigest());
}

test "the example in the tool's own schema runs as written (it named a component that does not exist)" {
    // Found by driving `zigame lua` on the platformer: the schema's example
    // said `e:has("Pickup")`, and there is no Pickup — the chunk failed with
    // `unknown component "Pickup"`. The example is read from the table here,
    // so it cannot drift from the engine again.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const gem = try fixture.session.ops().spawn(.{ .name = "Gem", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"sphere\",\"material\":\"blue\"},\"Collectible\":{}}" });
    const arena = fixture.arena_state.allocator();
    const tool = for (@import("../ops/api.zig").tools) |candidate| {
        if (std.mem.eql(u8, candidate.name, "run_lua")) break candidate;
    } else return error.NoRunLua;
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena, tool.input_schema, .{});
    const described = schema.object.get("properties").?.object.get("code").?.object.get("description").?.string;
    const marker = "e.g. ";
    const example = described[(std.mem.indexOf(u8, described, marker) orelse return error.NoExample) + marker.len ..];
    var arguments: std.json.ObjectMap = .empty;
    try arguments.put(arena, "code", .{ .string = example });
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(fixture.context(null), "run_lua", arguments, &out, &problem);
    const reply = (try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{})).object;
    if (isError(reply)) {
        std.debug.print("the schema's example failed: {s}\n", .{block(reply, 0)});
        return error.ExampleFailed;
    }
    try expect(std.mem.startsWith(u8, block(reply, 0), "{\"value\":1,"));
    try expectEqualStrings("gold", fixture.session.world.getComponent(gem, components.MeshRenderer).?.getMaterial());
}

test "run_lua mutates, so the hosted CLI asks about it and a read-only turn refuses it" {
    try expect(tools.mutates("run_lua"));
    for (agent_api.engine_tool_names) |name| try expect(!std.mem.eql(u8, name, "run_lua"));
    // …while eval, the read-only watch, stays allowlisted.
    var eval_listed = false;
    for (agent_api.engine_tool_names) |name| {
        if (std.mem.eql(u8, name, "eval")) eval_listed = true;
    }
    try expect(eval_listed);
}

test "run_lua's description says it asks the person and points a read at eval, which never asks" {
    // The Mac session on the 1.0 candidate (2026-12-05): the agent ran
    // `return zigame.world.find("Golden 1"):get("Transform").rotation` through
    // run_lua, and the person got an "Allow run_lua?" card for a read; eval,
    // the read-only watch, answers that with no card.
    const api = @import("../ops/api.zig");
    var run_lua: ?[]const u8 = null;
    var eval: ?[]const u8 = null;
    for (api.tools) |row| {
        if (std.mem.eql(u8, row.name, "run_lua")) run_lua = row.description;
        if (std.mem.eql(u8, row.name, "eval")) eval = row.description;
    }
    try expect(std.mem.indexOf(u8, run_lua.?, "asks the person") != null);
    try expect(std.mem.indexOf(u8, run_lua.?, "use eval") != null);
    try expect(std.mem.indexOf(u8, eval.?, "never asks the person") != null);
}
