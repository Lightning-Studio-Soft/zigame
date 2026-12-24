//! What a play test asks of the screens by name, and what it hears: `screen_tests.zig`
//! against a host that writes down what it is asked.
const std = @import("std");
const runner_tests = @import("test_runner_tests.zig");
const screen_tests = @import("screen_tests.zig");
const test_runner = @import("test_runner.zig");

const testing = std.testing;
const Hands = runner_tests.FakeEngine.Hands;

/// Run one test whose body is `body`, with hands that give `answer`: what was asked, and
/// why it failed ("" when it passed). Both are the caller's.
fn play(body: []const u8, answer: screen_tests.Answer) !struct { asked: []const u8, failed: []const u8 } {
    var harness = try runner_tests.Harness.init();
    defer harness.deinit();
    var hands = Hands{ .answer = answer };
    errdefer hands.asked.deinit(testing.allocator);
    harness.engine.hands = &hands;
    const source = try std.fmt.allocPrint(testing.allocator, "test(\"it\", function(t)\n{s}\nend)\n", .{body});
    defer testing.allocator.free(source);
    try harness.write("screens.lua", source);
    const result = try harness.run(.{});
    defer test_runner.freeResult(testing.allocator, result);
    const failed = if (result.cases.len == 1 and result.cases[0].outcome == .failed) result.cases[0].message else "";
    return .{ .asked = try hands.asked.toOwnedSlice(testing.allocator), .failed = try testing.allocator.dupe(u8, failed) };
}

fn expectAsked(body: []const u8, expected: []const u8) !void {
    const said = try play(body, .done);
    defer testing.allocator.free(said.asked);
    defer testing.allocator.free(said.failed);
    try testing.expectEqualStrings("", said.failed);
    try testing.expectEqualStrings(expected, std.mem.trimEnd(u8, said.asked, "\n"));
}

fn expectFails(body: []const u8, answer: screen_tests.Answer, expected: []const u8) !void {
    const said = try play(body, answer);
    defer testing.allocator.free(said.asked);
    defer testing.allocator.free(said.failed);
    if (std.mem.indexOf(u8, said.failed, expected) != null) return;
    try testing.expectEqualStrings(expected, said.failed);
}

/// The test passes with this answer.
fn expectHeard(body: []const u8, answer: screen_tests.Answer) !void {
    const said = try play(body, answer);
    defer testing.allocator.free(said.asked);
    defer testing.allocator.free(said.failed);
    try testing.expectEqualStrings("", said.failed);
}

test "harness.screen_tests: a thing is named by a string, by a table with its row, piece and screen, or by a place" {
    try expectAsked("t.click('Buy')",
        \\{"click":{"target":{"name":"Buy","screen":"","row":{"none":{}},"part":""},"button":"left","times":1}}
    );
    try expectAsked("t.click{ 'Slot', row = 3, screen = 'bag', button = 'right', times = 2 }",
        \\{"click":{"target":{"name":"Slot","screen":"bag","row":{"number":3},"part":""},"button":"right","times":2}}
    );
    try expectAsked("t.click({ name = 'Slot', row = 'Main hand' }, { button = 'middle' })",
        \\{"click":{"target":{"name":"Slot","screen":"","row":{"text":"Main hand"},"part":""},"button":"middle","times":1}}
    );
    try expectAsked("t.drag({ 'Bag', part = 'title' }, { x = 40, y = 60 })",
        \\{"drag":{"from":{"name":"Bag","screen":"","row":{"none":{}},"part":"title"},"to":{"name":"","screen":"","row":{"none":{}},"part":"","at":[40,60]}}}
    );
    try expectAsked("t.drag('Loudness', { 'Loudness', along = 0.5 })",
        \\{"drag":{"from":{"name":"Loudness","screen":"","row":{"none":{}},"part":""},"to":{"name":"Loudness","screen":"","row":{"none":{}},"part":"","along":0.5}}}
    );
}

test "harness.screen_tests: hovering counts in seconds, the wheel in notches, and without any it brings a thing into sight" {
    try expectAsked("t.hover('Sword', 0.5) t.scroll('Goods', -3) t.scroll('Goods') t.type('hello') t.pad_to('Buy')",
        \\{"hover":{"target":{"name":"Sword","screen":"","row":{"none":{}},"part":""},"frames":30}}
        \\{"scroll":{"target":{"name":"Goods","screen":"","row":{"none":{}},"part":""},"notches":-3}}
        \\{"scroll":{"target":{"name":"Goods","screen":"","row":{"none":{}},"part":""}}}
        \\{"type":"hello"}
        \\{"pad_to":{"name":"Buy","screen":"","row":{"none":{}},"part":""}}
    );
}

test "harness.screen_tests: what is heard is a table of the thing, nil, whether it was taken, or how many presses" {
    try expectHeard(
        \\local sword = t.widget("Sword")
        \\t.expect(sword.text == "Sword" and sword.item.level == 3 and sword.item.kinds == nil and sword.seen == true, "read")
        \\t.expect(sword.item.bound == false, "a value that is no is no")
    , .{ .widget = "{\"text\":\"Sword\",\"item\":{\"level\":3,\"bound\":false},\"seen\":true}" });
    try expectHeard("t.expect(t.widget('Sword') == nil, 'not up')", .nothing);
    try expectHeard("t.expect(t.drag('Sword', 'Slot') == true, 'taken')", .{ .taken = true });
    try expectHeard("t.expect(t.drag('Sword', 'Slot') == false, 'refused')", .{ .taken = false });
    try expectHeard("t.expect(t.pad_to('Buy') == 4, 'four')", .{ .presses = 4 });
    try expectHeard("t.expect(t.click('Buy') == nil, 'nothing to hear')", .done);
}

test "harness.screen_tests: what cannot be done fails the test with the reason, and what was asked wrongly is told how to ask" {
    try expectFails("t.click('Buy')", .{ .refused = "\"Buy\" is disabled" }, "t.click: \"Buy\" is disabled");
    const long: [3000]u8 = @splat('x');
    try expectFails("t.click('Buy')", .{ .refused = "\u{E9}" ++ long }, "t.click: \u{E9}xxx");
    try expectFails("t.click()", .done, "t.click: say what by its name or by what it says, as in t.click(\"Buy\")");
    try expectFails("t.click{ row = 3 }", .done, "t.click: say what by its name");
    try expectFails("t.click{ 'Slot', row = 0 }", .done, "t.click: row is a number from 1, or something the row says");
    try expectFails("t.click{ 'Slot', row = true }", .done, "t.click: row is a number from 1");
    try expectFails("t.click{ 'Buy', times = 11 }", .done, "t.click: times is 1 to 10");
    try expectFails("t.click{ 'Buy', button = 3 }", .done, "t.click: button is a string");
    try expectFails("t.drag('Loudness', { 'Loudness', along = 2 })", .done, "t.drag: along is 0 to 1");
    try expectFails("t.scroll('Goods', 1e9)", .done, "t.scroll: at most 1000 notches at once");
}

test "harness.screen_tests: a host with no screens says so" {
    var harness = try runner_tests.Harness.init();
    defer harness.deinit();
    try harness.write("screens.lua", "test(\"it\", function(t) t.click(\"Buy\") end)");
    const result = try harness.run(.{});
    defer test_runner.freeResult(testing.allocator, result);
    try testing.expectEqual(test_runner.Outcome.failed, result.cases[0].outcome);
    try testing.expect(std.mem.indexOf(u8, result.cases[0].message, "t.click") != null);
}
