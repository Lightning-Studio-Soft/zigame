//! `net_simulate` through the MCP tool on a real session: the `state_sync`
//! model answers the clients' corrections (max and mean, cm), their bandwidth,
//! the interpolation delay and the two replay checks as fields of the answer,
//! and a model that does not exist is refused with a problem naming the three.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const sync_project = @import("../net/state_sync_test_project.zig");

const allocator = std.testing.allocator;

fn call(ctx: tools.Context, arena: std.mem.Allocator, name: []const u8, arguments_json: []const u8) !std.json.ObjectMap {
    const arguments = try std.json.parseFromSlice(std.json.Value, arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(ctx, name, arguments.value.object, &out, &problem);
    const reply = try std.json.parseFromSlice(std.json.Value, arena, document.written(), .{});
    return reply.value.object;
}

fn text(reply: std.json.ObjectMap) []const u8 {
    return reply.get("content").?.array.items[0].object.get("text").?.string;
}

test "net_simulate in state_sync answers the corrections, the bandwidth per client, the delay and the replay checks" {
    var project = try sync_project.create();
    defer project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = project.root };

    const reply = try call(ctx, arena, "net_simulate", "{\"model\":\"state_sync\",\"peers\":3,\"players\":4,\"host_idle\":true,\"latency_ms\":50,\"jitter_ms\":10,\"loss_percent\":2,\"seconds\":3}");
    try std.testing.expect(reply.get("isError") == null);
    const answer = try std.json.parseFromSlice(std.json.Value, arena, text(reply), .{});
    const fields = answer.value.object;
    try std.testing.expect(fields.get("in_sync").?.bool);
    try std.testing.expect(fields.get("corrections").?.integer > 50);
    const max_cm = fields.get("correction_max_cm").?;
    try std.testing.expect((if (max_cm == .float) max_cm.float else @as(f64, @floatFromInt(max_cm.integer))) < 10);
    try std.testing.expect(fields.get("client_bytes_per_second") != null);
    try std.testing.expect(fields.get("interpolation_ms") != null);
    try std.testing.expectEqual(@as(i64, 0), fields.get("stream_mismatches").?.integer);
    try std.testing.expect(fields.get("replay_mismatch_tick").? == .null);
    // Nobody in this project starts one, and the tool says so in numbers.
    const started = fields.get("actions").?.object;
    try std.testing.expectEqual(@as(i64, 0), started.get("started").?.integer);
    try std.testing.expectEqual(@as(i64, 0), started.get("refused").?.integer);
    try std.testing.expectEqual(@as(i64, 0), fields.get("cues").?.object.get("late").?.integer);

    const bad = try std.json.parseFromSlice(std.json.Value, arena, "{\"model\":\"snapshots\"}", .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try std.testing.expectError(error.InvalidParams, tools.call(ctx, "net_simulate", bad.value.object, &out, &problem));
    try std.testing.expect(std.mem.indexOf(u8, problem, "state_sync") != null);
}

test "judged_shots answers in words on a host that judges fairly, and net_simulate lists its own host's" {
    var project = try sync_project.createWith(.{ .players = 2, .crates = 0, .dropper = false, .net = "{\"fair_hits\":true}" });
    defer project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = project.root };
    try std.testing.expect((try call(ctx, arena, "judged_shots", "{}")).get("isError").?.bool);
    session.actions.shots.note(.{ .tick = 7, .slot = 2, .kind = .ray, .verdict = .missed });
    session.actions.shots.note(.{ .tick = 9, .slot = 1, .kind = .ray, .verdict = .missed });
    const one = text(try call(ctx, arena, "judged_shots", "{\"player\":2,\"max\":5}"));
    try std.testing.expect(std.mem.indexOf(u8, one, "tick 7, player 2, a ray: met nobody") != null);
    try std.testing.expect(std.mem.indexOf(u8, one, "player 1") == null);
    try std.testing.expect((try call(ctx, arena, "judged_shots", "{\"max\":33}")).get("isError").?.bool);

    const reply = try call(ctx, arena, "net_simulate", "{\"model\":\"state_sync\",\"latency_ms\":20,\"seconds\":1,\"shots\":5}");
    const answer = try std.json.parseFromSlice(std.json.Value, arena, text(reply), .{});
    try std.testing.expectEqual(@as(i64, 0), answer.value.object.get("hits").?.object.get("covered").?.integer);
    // Nobody shoots in this project.
    try std.testing.expect(std.mem.endsWith(u8, answer.value.object.get("summary").?.string, "None yet."));
}

test "who_is_told answers in words, and refuses what is not in the world" {
    var project = try sync_project.createWith(.{ .players = 2, .crates = 2, .dropper = false, .net = "{\"relevance\":2}" });
    defer project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, project.root);
    defer session.deinit();
    try session.loadDefaultScene();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = project.root };

    const all = text(try call(ctx, arena, "who_is_told", "{}"));
    try std.testing.expect(std.mem.indexOf(u8, all, "player 1, One: told of ") != null);
    try std.testing.expect(std.mem.indexOf(u8, all, "player 2, Two: told of ") != null);
    const one = text(try call(ctx, arena, "who_is_told", "{\"player\":2,\"max\":1}"));
    try std.testing.expect(std.mem.indexOf(u8, one, "player 1") == null);
    try std.testing.expect(std.mem.indexOf(u8, one, "too far away") != null);

    // Why it refuses is a line of the log, which a test's log does not keep.
    for ([_][]const u8{ "{\"entity\":9999}", "{\"player\":7}", "{\"max\":0}" }) |arguments| {
        try std.testing.expect((try call(ctx, arena, "who_is_told", arguments)).get("isError").?.bool);
    }
}
