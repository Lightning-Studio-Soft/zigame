//! `merge_lane` through the agent's door and `zigame lanes <dir> merge`
//! through the terminal's, on the op tests' fixture (a real lane, no worker):
//! a conflict answers with the item, both values and how to choose, and
//! changes nothing; a choice merges; a bad side is refused; the tool is
//! answered by the main copy whatever `lane` says; the flags parse.
const std = @import("std");
const tools = @import("tools.zig");
const lane_route = @import("lane_route.zig");
const lanes_commands = @import("../cli/lanes_commands.zig");
const cli_args = @import("../cli/args.zig");
const Fixture = @import("../ops/merge_lane_ops_tests.zig").Fixture;

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

fn context(fixture: *Fixture) tools.Context {
    return .{ .arena = fixture.arena(), .io = testing.io, .ops = fixture.ops(), .project_dir = fixture.root };
}

/// One tool call; the reply's text and whether it is an error.
fn call(fixture: *Fixture, name: []const u8, arguments_json: []const u8) !struct { text: []const u8, failed: bool } {
    const arena = fixture.arena();
    const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(context(fixture), name, arguments.object, &out, &problem);
    const reply = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
    const flag = reply.object.get("isError");
    return .{
        .text = reply.object.get("content").?.array.items[0].object.get("text").?.string,
        .failed = flag != null and flag.? == .bool and flag.?.bool,
    };
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

/// A lane `sun` that moved the Sun to [5,5,5] while the main copy moved it to
/// [7,7,7]: one conflict.
fn conflicted(fixture: *Fixture) ![]const u8 {
    const folder = try fixture.newLane("sun");
    try fixture.setPosition(folder, 1, "[5,5,5]");
    try fixture.laneCheckpoint(folder, "agent: sun over there");
    try fixture.setPosition(fixture.root, 1, "[7,7,7]");
    try fixture.session.reloadScene();
    try fixture.checkpoint("sun over here");
    return fixture.head();
}

test "merge_lane tool: a conflict is named with both values and how to choose, a plan writes nothing, a choice merges" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const head_before = try conflicted(&fixture);

    const asked = try call(&fixture, "merge_lane", "{\"name\":\"sun\"}");
    try expect(!asked.failed);
    try testing.expectStringStartsWith(asked.text, "Not merged: 1 conflict(s) between lane sun and the main copy; nothing was written.\nCall merge_lane again with take \"lane\" or \"main\"");
    try expect(contains(asked.text, "scenes/main.json#1.Transform.position (Sun)"));
    try expect(contains(asked.text, "lane [5, 5, 5], main [7, 7, 7]"));
    try expectEqualStrings(head_before, try fixture.head());

    const planned = try call(&fixture, "merge_lane", "{\"name\":\"sun\",\"plan\":true,\"take\":\"lane\"}");
    try testing.expectStringStartsWith(planned.text, "Plan for lane sun (nothing written): \"merge: sun: sun over there\", 1 file(s).");
    try expect(contains(planned.text, "-> lane"));
    try expectEqualStrings(head_before, try fixture.head());

    // Main for its only conflict leaves the lane nothing to bring.
    const kept = try call(&fixture, "merge_lane", "{\"name\":\"sun\",\"take\":\"main\"}");
    try testing.expectStringStartsWith(kept.text, "Nothing to merge from lane sun: its 1 conflict(s) were decided for the main copy, which already has them:\n  scenes/main.json#1.Transform.position (Sun)");
    try expectEqualStrings(head_before, try fixture.head());

    const merged = try call(&fixture, "merge_lane", "{\"name\":\"sun\",\"choices\":{\"scenes/main.json#1\":\"lane\"}}");
    try expect(!merged.failed);
    try testing.expectStringStartsWith(merged.text, "Merged lane sun: \"merge: sun: sun over there\" (");
    try expect(std.mem.endsWith(u8, merged.text, "Undo takes the merge back. The lane stays until it is removed."));
    try expectEqualStrings("[5, 5, 5]", try fixture.position(1));
    try expectEqualStrings("merge: sun: sun over there", try fixture.git(fixture.root, &.{ "log", "-1", "--format=%s" }));
}

test "merge_lane tool: an unknown lane is an error naming the lanes, a side that is neither is refused, and the main copy answers it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    _ = try fixture.newLane("sky");

    const unknown = try call(&fixture, "merge_lane", "{\"name\":\"sea\"}");
    try expect(unknown.failed);
    try expectEqualStrings("Not merged: no lane 'sea'; the lanes are: sky.", unknown.text);

    try testing.expectError(error.InvalidParams, call(&fixture, "merge_lane", "{\"name\":\"sky\",\"take\":\"both\"}"));
    try testing.expectError(error.InvalidParams, call(&fixture, "merge_lane", "{\"name\":\"sky\",\"choices\":{\"a.txt\":\"mine\"}}"));
    try testing.expectError(error.InvalidParams, call(&fixture, "merge_lane", "{\"name\":\"sky\",\"choices\":[\"a.txt\"]}"));

    // A lane's worker never merges itself: `merge_lane` stays on the main copy.
    try expect(!lane_route.routable("merge_lane"));
}

test "zigame lanes merge: a conflict exits 1 naming --take, an item's choice merges, and --json says the same" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const head_before = try conflicted(&fixture);
    const arena = fixture.arena();
    var printed: std.Io.Writer.Allocating = .init(arena);
    const out = &printed.writer;

    try expectEqual(lanes_commands.exit_failure, try lanes_commands.run(arena, fixture.ops(), .{ .merge = .{ .name = "sun" } }, false, out));
    try expect(contains(printed.written(), "Run it again with --take lane|main for every conflict, or --take <item>=lane|main per item"));
    try expectEqualStrings(head_before, try fixture.head());

    printed.clearRetainingCapacity();
    try expectEqual(lanes_commands.exit_failure, try lanes_commands.run(arena, fixture.ops(), .{ .merge = .{ .name = "sun", .take = "scenes/main.json#1=both" } }, false, out));
    try expectEqualStrings("zigame: --take scenes/main.json#1=both: the side is lane or main\n", printed.written());

    printed.clearRetainingCapacity();
    try expectEqual(lanes_commands.exit_ok, try lanes_commands.run(arena, fixture.ops(), .{ .merge = .{ .name = "sun", .plan = true, .take = "main" } }, true, out));
    const plan = try std.json.parseFromSliceLeaky(std.json.Value, arena, printed.written(), .{});
    try expect(plan.object.get("planned").?.bool);
    try expectEqualStrings("main", plan.object.get("conflicts").?.array.items[0].object.get("chosen").?.string);
    try expectEqualStrings(head_before, try fixture.head());

    printed.clearRetainingCapacity();
    try expectEqual(lanes_commands.exit_ok, try lanes_commands.run(arena, fixture.ops(), .{ .merge = .{ .name = "sun", .take = "scenes/main.json#1=lane" } }, false, out));
    try testing.expectStringStartsWith(printed.written(), "Merged lane sun: ");
    try expectEqualStrings("[5, 5, 5]", try fixture.position(1));

    const parsed = try cli_args.parse(&.{ "lanes", ".", "merge", "sun", "--plan", "--take", "lane", "--files", "a.txt,b.png", "--entities", "scenes/main.json#4" });
    try expectEqual(cli_args.LanesAction.merge, parsed.lanes_action.?);
    try expectEqualStrings("sun", parsed.rest()[0]);
    try expect(parsed.merge_plan);
    try expectEqualStrings("lane", parsed.merge_take.?);
    try expectEqualStrings("a.txt,b.png", parsed.merge_files.?);
    try expectEqualStrings("scenes/main.json#4", parsed.merge_entities.?);
    try testing.expectError(error.MissingArgument, cli_args.parse(&.{ "lanes", ".", "merge" }));
}
