//! The `replay` tool's own part when another zigame made the recording
//! (docs/TESTING.md → "Who plays a recording"): what it asks the op for, and
//! that the answer says who recorded it and who played it.
const std = @import("std");
const tools = @import("tools.zig");
const api = @import("../ops/api.zig");
const StubOps = @import("stub_ops.zig").StubOps;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The op, played: keeps what it was asked and answers `answers`.
const Op = struct {
    var asked: ?api.ReplayRequest = null;
    var answers: api.ReplayResult = undefined;

    fn replay(_: *anyopaque, _: std.mem.Allocator, request: api.ReplayRequest) api.Error!api.ReplayResult {
        asked = request;
        return answers;
    }
};

/// The tool's answer to `arguments`, parsed.
fn call(arena: std.mem.Allocator, stub: *StubOps, arguments: []const u8) !std.json.ObjectMap {
    var vtable = stub.ops().vtable.*;
    vtable.replay = Op.replay;
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = .{ .ctx = stub.ops().ctx, .vtable = &vtable }, .project_dir = "" };
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments, .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(ctx, "replay", parsed.object, &out, &problem);
    const reply = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
    try expect(reply.object.get("isError") == null);
    const text = reply.object.get("content").?.array.items[0].object.get("text").?.string;
    return (try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{})).object;
}

test "the replay tool says which zigame made a recording and which played it, and asks for this one when told to" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stub = try StubOps.create(allocator, std.testing.io);
    defer stub.destroy();
    Op.answers = .{
        .frames = 60,
        .diverged_frame = null,
        .diverged_digest = null,
        .expected_digest = null,
        .final_digest = 7,
        .digests = &.{},
        .project_changed = false,
        .skipped_inputs = 0,
        .recorded_on = "1.0.0",
        .played_on = "1.1.0",
        .note = "recorded on 1.0.0, played here: 1.0.0 is not on this computer",
    };
    const plain = try call(arena, stub, "{\"path\":\"replays/a.replay\"}");
    try expect(!Op.asked.?.this_engine);
    try expectEqualStrings("replays/a.replay", Op.asked.?.path);
    try expectEqualStrings("1.0.0", plain.get("recorded_on").?.string);
    try expectEqualStrings("1.1.0", plain.get("played_on").?.string);
    try expectEqualStrings(Op.answers.note, plain.get("note").?.string);

    _ = try call(arena, stub, "{\"path\":\"replays/a.replay\",\"this_engine\":true}");
    try expect(Op.asked.?.this_engine);

    // This version's own recording: nothing to say about versions.
    Op.answers.recorded_on = "";
    const own = try call(arena, stub, "{\"path\":\"replays/a.replay\",\"this_engine\":false}");
    try expect(!Op.asked.?.this_engine);
    for ([_][]const u8{ "recorded_on", "played_on", "note" }) |member| try expectEqual(null, own.get(member));
}
