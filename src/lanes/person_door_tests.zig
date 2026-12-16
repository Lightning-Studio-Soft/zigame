//! The person's door's lines, both ways (`person_door.zig`). The worker that
//! runs them is proven in `person_door_e2e_tests.zig`.
const std = @import("std");
const person_door = @import("person_door.zig");

const testing = std.testing;
const allocator = testing.allocator;

test "person_door: a call line carries the tool and its arguments as they are, and a preview says quiet" {
    const text = try person_door.callLine(allocator, 7, "set_component", "{\"entity\":3,\"component\":\"Transform\",\"fields\":{\"position\":[1,2,3]}}", true);
    defer allocator.free(text);
    try testing.expectEqualStrings(
        "person {\"seq\":7,\"do\":\"call\",\"tool\":\"set_component\",\"arguments\":{\"entity\":3,\"component\":\"Transform\",\"fields\":{\"position\":[1,2,3]}},\"quiet\":true}\n",
        text,
    );
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const parsed = try std.json.parseFromSliceLeaky(person_door.Request, arena_state.allocator(), text[person_door.prefix.len .. text.len - 1], .{ .ignore_unknown_fields = true });
    try testing.expectEqual(person_door.Do.call, parsed.do);
    try testing.expectEqual(@as(u64, 7), parsed.seq);
    try testing.expect(parsed.quiet);
    try testing.expectEqual(@as(i64, 3), parsed.arguments.?.object.get("entity").?.integer);
}

test "person_door: a trail line round-trips the person's edit" {
    const text = try person_door.trailLine(allocator, 2, .{ .key = 99, .entity = 4, .name = "Crate", .component = "Transform", .field = "position", .old = "(1, 0, 0)", .new = "(3, 0, 0)" });
    defer allocator.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "person {"));
    try testing.expect(std.mem.endsWith(u8, text, "}\n"));
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const parsed = try std.json.parseFromSliceLeaky(person_door.Request, arena_state.allocator(), text[person_door.prefix.len .. text.len - 1], .{ .ignore_unknown_fields = true });
    const edit = parsed.edit.?;
    try testing.expectEqual(@as(u64, 99), edit.key);
    try testing.expectEqual(@as(?u32, 4), edit.entity);
    try testing.expectEqualStrings("(3, 0, 0)", edit.new);
}

test "person_door: what a worker says back is read as an answer or its world moving, and nothing else" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const reply = person_door.parseSaid(arena, "{\"reply\":{\"seq\":3,\"ok\":false,\"text\":\"Nothing to undo\",\"scene\":\"\",\"revision\":0}}").?;
    try testing.expectEqual(@as(u64, 3), reply.reply.seq);
    try testing.expect(!reply.reply.ok);
    try testing.expectEqualStrings("Nothing to undo", reply.reply.text);
    const moved = person_door.parseSaid(arena, "{\"revision\":42,\"playing\":true}").?;
    try testing.expectEqual(@as(u64, 42), moved.moved.revision);
    try testing.expect(moved.moved.playing);
    try testing.expect(person_door.parseSaid(arena, "{\"port\":1,\"pid\":2}") == null);
    try testing.expect(person_door.parseSaid(arena, "{\"reply\":nonsense") == null);
}
