//! What a play test by name must not do, and what a script is told, tried on purpose.
const std = @import("std");
const kit_mod = @import("screen_test_kit.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const Session = @import("ops.zig").Session;

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;

const scene = kit_mod.gameScene(
    "\"Screens\":{\"screens\":[]},\"Script\":{\"path\":\"scripts/game.lua\"}," ++
        "\"Variables\":{\"vars\":[{\"name\":\"clicks\"},{\"name\":\"sold\"}]}",
);
/// I opens the bag, what is worn and the bin; O the counter; Q a menu over everything.
const game_lua =
    \\function on_start()
    \\  zigame.ui.set_items("bag", { { id = 11, name = "Sword" }, { id = 12, name = "Boots" }, {} })
    \\  zigame.ui.set_items("worn", { { place = "hand", label = "Main hand" } })
    \\  zigame.ui.set_items("loose", { { name = "Nameless" }, { id = "b", name = "Second" } })
    \\end
    \\function on_update()
    \\  if zigame.input.pressed("I") then zigame.ui.show("trade") end
    \\  if zigame.input.pressed("O") then zigame.ui.show("counter") end
    \\  if zigame.input.pressed("Q") then zigame.ui.show("menu") end
    \\end
;
const window = "\"Screen\":{\"layer\":\"window\",\"pauses_world\":false,\"captures_input\":false,\"interactive\":\"focus\"}";
/// The bin lies over all of what is worn: nothing can be put there.
const trade_json = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Trade\",\"components\":{" ++ window ++ "}}," ++
    \\{"id":1,"name":"Items","parent":0,"components":{"List":{"items":"bag","select":"one","anchor":"top_left","pivot":"top_left","offset":[100,100],"size":[400,300],"row_height":60},"Draggable":{},"DropSlot":{}}},
    \\{"id":2,"name":"Words","parent":1,"components":{"Text":{"text":"{item.name}","size":[100,40],"height_mode":"pixels"}}},
    \\{"id":3,"name":"Worn","parent":0,"components":{"List":{"items":"worn","anchor":"top_left","pivot":"top_left","offset":[700,100],"size":[400,200],"row_height":60},"DropSlot":{"keeps":"place, label"}}},
    \\{"id":4,"name":"What","parent":3,"components":{"Text":{"text":"{item.label} {item.name}","size":[100,40],"height_mode":"pixels"}}},
    \\{"id":5,"name":"Bin","parent":0,"components":{"Panel":{"anchor":"top_left","pivot":"top_left","offset":[680,80],"size":[440,240]},"DropSlot":{"does":"none"}}}]}
;
/// Sell all is under a cover that takes nothing itself; Gone is far beside the window.
const counter_json = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Counter\",\"components\":{" ++ window ++ "}}," ++
    \\{"id":1,"name":"Under","parent":0,"components":{"Button":{"label":"Sell all","anchor":"top_left","pivot":"top_left","offset":[700,840],"size":[200,56]}}},
    \\{"id":2,"name":"Over","parent":0,"components":{"Button":{"label":"Not now","anchor":"top_left","pivot":"top_left","offset":[690,830],"size":[240,80]}}},
    \\{"id":3,"name":"Gone","parent":0,"components":{"Button":{"label":"Far away","anchor":"top_left","pivot":"top_left","offset":[5000,100],"size":[200,56]}}},
    \\{"id":4,"name":"Plain","parent":0,"components":{"Button":{"label":"In the middle","anchor":"top_left","pivot":"top_left","offset":[700,400],"size":[300,56]}}}]}
;
const menu_json =
    \\{"zigame_scene":1,"entities":[{"id":0,"name":"Menu","components":{"Screen":{}}},
    \\{"id":1,"name":"Wall","parent":0,"components":{"Panel":{"color":"background","size":[100,100],"width_mode":"percent","height_mode":"percent"}}},
    \\{"id":2,"name":"Leave","parent":1,"components":{"Button":{"label":"Leave","size":[260,60],"anchor":"bottom","pivot":"bottom","reactions":[{"on":"click","do":"hide_screen"}]}}}]}
;
const files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = scene },
    .{ .path = "scripts/game.lua", .text = game_lua },
    .{ .path = "ui/trade.json", .text = trade_json },
    .{ .path = "ui/counter.json", .text = counter_json },
    .{ .path = "ui/menu.json", .text = menu_json },
};

/// What a test does after the game has begun, and what its failure says: "" when it passes.
const Case = struct { does: []const u8, says: []const u8 = "" };

fn expectPlayed(cases: []const Case) !void {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    for (cases, 0..) |case, index| {
        try source.print(allocator, "test(\"{d}\", function(t)\n  t.load(\"scenes/main.json\")\n  t.step(2)\n{s}\nend)\n", .{ index, case.does });
    }
    try kit.save("tests/play.lua", source.items);
    const result = try kit.session.ops().runTests(allocator, .{});
    defer Session.freeTestRunResult(allocator, result);
    try expectEqual(cases.len, result.cases.len);
    var wrong: usize = 0;
    for (cases, result.cases) |case, played| {
        const is_right = if (case.says.len == 0) played.outcome == .passed else played.outcome == .failed and std.mem.indexOf(u8, played.message, case.says) != null;
        if (is_right) continue;
        wrong += 1;
        std.debug.print("{s}\n  wanted: {s}\n  got: {t} {s}\n", .{ case.does, if (case.says.len == 0) "it passes" else case.says, played.outcome, played.message });
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "ops.play_hands: a drag to a place that something else covers says what is in the way, and not that the place took it" {
    try expectPlayed(&.{.{ .does = "t.key('I') t.step(2) t.drag('Sword', { 'Worn', row = 1 })", .says = "is under" }});
}

test "ops.play_hands: the pointer does not rest on what another widget covers, nor does its right button" {
    try expectPlayed(&.{
        .{ .does = "t.key('O') t.step(2) t.click('Sell all')", .says = "\"Under\" is under \"Over\"" },
        .{ .does = "t.key('O') t.step(2) t.hover('Sell all')", .says = "is under" },
        .{ .does = "t.key('O') t.step(2) t.click{ 'Sell all', button = 'right' }", .says = "is under" },
    });
}

test "ops.play_hands: what is beside the window is not seen" {
    try expectPlayed(&.{.{ .does =
        \\t.key("O")
        \\t.step(2)
        \\t.expect(t.widget("Plain").seen == true, "in the middle of the window it is")
        \\t.expect(t.widget("Gone").seen == false, "beside the window it is said to be seen, at x " .. t.widget("Gone").x)
    }});
}

test "ops.play_hands: what a menu covers whole is not seen" {
    try expectPlayed(&.{.{ .does =
        \\t.key("O")
        \\t.step(2)
        \\t.key("Q")
        \\t.step(2)
        \\t.expect(t.widget("Leave") ~= nil, "the menu is up")
        \\t.expect(t.widget("Plain").seen == false, "under a menu that hides all of it, it is said to be seen")
    }});
}

test "ops.play_hands: looking for nothing finds nothing" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.step(2);
    try kit.expectLua("return zigame.ui.find_item('loose', 'b')", "2");
    try kit.expectLua("return zigame.ui.find_item('loose', 'nobody')", "null");
    try kit.expectLua("return zigame.ui.find_item('loose', nil)", "null");
    try kit.expectLua("return zigame.ui.find_item('bag', nil)", "null");
}

/// A click whose script takes the screen away at once, and goes on asking about it.
const leaving_lua =
    \\function on_start() zigame.ui.show("counter") end
    \\zigame.on("ui_click", function(event)
    \\  zigame.vars.set("clicks", zigame.vars.get("clicks") + 1)
    \\  zigame.ui.hide(event.screen)
    \\  zigame.ui.set_text(event.screen, event.widget, "gone")
    \\  zigame.ui.set_visible(event.screen, event.widget, true)
    \\  zigame.ui.set_focus(event.screen, event.widget)
    \\  local value = zigame.ui.value(event.screen, event.widget)
    \\  zigame.ui.show(event.screen)
    \\  zigame.ui.hide(event.screen)
    \\end)
;

test "ops.play_hands: a click whose script closes its screen is heard once" {
    var with = files;
    with[1].text = leaving_lua;
    var kit = try Kit.init(&with);
    defer kit.deinit();
    try kit.step(3);
    try kit.tap(.{ .kind = .mouse_button, .name = "left", .x = 800, .y = 428 }, 3);
    try kit.step(5);
    try kit.expectLua("return zigame.vars.get('clicks')", "1");
    try std.testing.expect(kit.session.screens.find("counter") == null);
}

const strange_window_json = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Bag\",\"components\":{" ++ window ++ "}}," ++
    \\{"id":1,"name":"Box","parent":0,"components":{"Panel":{"anchor":"top_left","pivot":"top_left","offset":[100,100],"size":[400,300]},"Window":{"title":"Bag","resizes":true}}},
    \\{"id":2,"name":"Leave","parent":1,"components":{"Button":{"label":"Leave","size":[200,60]}}}]}
;

test "ops.play_hands: a player's file that says nonsense of a window leaves the window where a hand can take it, and costs nothing else" {
    var with = files;
    with[2] = .{ .path = "ui/trade.json", .text = strange_window_json };
    for ([_][]const u8{
        "{\"zigame_progress\":1,\"settings\":{\"volume\":{\"music\":0.25}},\"windows\":[{\"screen\":\"trade\",\"window\":\"Box\",\"offset\":[-1e30,1e30],\"size\":[-5,1e30]}]}",
        "{\"zigame_progress\":1,\"settings\":{\"volume\":{\"music\":0.25}},\"windows\":[{\"screen\":\"trade\",\"window\":\"Box\",\"offset\":[\"x\",null]},{\"screen\":7},null,[],{}]}",
        "{\"zigame_progress\":1,\"settings\":{\"volume\":{\"music\":0.25}},\"windows\":{\"screen\":\"trade\"}}",
        "{\"zigame_progress\":1,\"settings\":{\"volume\":{\"music\":0.25}},\"windows\":[{\"screen\":\"trade\",\"window\":\"Box\",\"offset\":[1e999,-1e999],\"size\":[0,0]}]}",
    }) |text| {
        var kit = try Kit.init(&with);
        defer kit.deinit();
        const path = try gameflow_ops.progressPath(kit.session, allocator);
        defer allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = text });
        kit.session.gameflow.loaded = false;
        try kit.show("trade");
        try kit.step(2);
        var laid = try kit.session.ops().runLua(allocator, .{ .source = "local at = zigame.ui.window('trade', 'Box') return at.x .. ' ' .. at.y .. ' ' .. at.w .. ' ' .. at.h" });
        defer laid.deinit();
        errdefer std.debug.print("{s}\n  -> window {s} {s}\n", .{ text, laid.value_json, laid.err });
        try expectEqual(@as(f32, 0.25), gameflow_ops.progressOf(kit.session).volume("music"));
        // Taken by its title and moved to the middle: a hand can do that wherever it was put.
        try kit.expectLua("local at = zigame.ui.window('trade', 'Box') return at.x > -at.w and at.x < 1920 and at.y > -at.h and at.y < 1080 and at.w >= 40 and at.h >= 40", "true");
    }
}

const desk_json = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Desk\",\"components\":{" ++ window ++ "}}," ++
    \\{"id":1,"name":"Items","parent":0,"components":{"List":{"items":"bag","select":"one","anchor":"top_left","pivot":"top_left","offset":[100,100],"size":[400,300],"row_height":60,"width_mode":"pixels","height_mode":"pixels"},"Draggable":{},"DropSlot":{}}},
    \\{"id":2,"name":"Words","parent":1,"components":{"Text":{"text":"{item.name}","size":[100,40],"height_mode":"pixels"}}},
    \\{"id":3,"name":"Worn","parent":0,"components":{"List":{"items":"worn","anchor":"top_left","pivot":"top_left","offset":[700,100],"size":[400,200],"row_height":60,"width_mode":"pixels","height_mode":"pixels"},"DropSlot":{"keeps":"place, label"}}},
    \\{"id":4,"name":"What","parent":3,"components":{"Text":{"text":"{item.label} {item.name}","size":[100,40],"height_mode":"pixels"}}},
    \\{"id":5,"name":"Line","parent":0,"components":{"TextField":{"anchor":"top_left","pivot":"top_left","offset":[100,600],"size":[400,60],"width_mode":"pixels","height_mode":"pixels"}}}]}
;
const desk_lua =
    \\function on_start()
    \\  zigame.ui.set_items("bag", { { id = 11, name = "Sword" }, { id = 12, name = "Boots" }, {} })
    \\  zigame.ui.set_items("worn", { { place = "hand", label = "Main hand" } })
    \\end
    \\zigame.on("ui_drop", function(event) zigame.vars.set("sold", event.drag.item.id) end)
    \\zigame.on("ui_submit", function(event) zigame.vars.set("clicks", #event.value) end)
;

/// The state a recording of a drag and a typed line ends in, played in a session whose own window is `size`.
fn deskEnds(size: [2]u32, drags: bool, types: bool) !u64 {
    const harness = @import("../harness/harness.zig");
    var with = files;
    with[1].text = desk_lua;
    with[2] = .{ .path = "ui/desk.json", .text = desk_json };
    var kit = try Kit.initSized(&with, size[0], size[1]);
    defer kit.deinit();
    var recording = try harness.Replay.init(allocator, .{ .project = "Screens", .scene = "scenes/main.json" });
    defer recording.deinit();
    var names: [harness.replay.max_initial_screens][]const u8 = @splat("");
    names[0] = "desk";
    try recording.setInitialScreens(names);
    // A third of the screen file's pixels off: 1280 x 720 against 1080p.
    recording.header.viewport = .{ 1280, 720 };
    const scale: f32 = 720.0 / 1080.0;
    if (drags) {
        try recording.addInput(10, .{ .kind = .mouse_move, .x = 300 * scale, .y = 130 * scale });
        try recording.addInput(12, .{ .kind = .mouse_button, .name = "left", .phase = .hold, .x = 300 * scale, .y = 130 * scale });
        for (0..10) |index| try recording.addInput(14 + index, .{ .kind = .mouse_move, .x = (300 + 60 * @as(f32, @floatFromInt(index + 1))) * scale, .y = 130 * scale });
        try recording.addInput(28, .{ .kind = .mouse_button, .name = "left", .phase = .release, .x = 900 * scale, .y = 130 * scale });
    }
    if (types) {
        try recording.addInput(40, .{ .kind = .mouse_button, .name = "left", .phase = .press, .frames = 2, .x = 300 * scale, .y = 630 * scale });
        try recording.addInput(50, .{ .kind = .text, .name = "Ada, and a line of words that is longer than one row of a recording holds: \u{e9}\u{e9}\u{e9}\u{e9}\u{e9}\u{e9}" });
        try recording.addInput(60, .{ .kind = .key, .name = "Return", .phase = .press, .frames = 2 });
    }
    const written = try recording.toOwnedText(allocator);
    defer allocator.free(written);
    try kit.save("replays/desk.replay", written);
    const result = try kit.session.ops().replay(allocator, .{ .path = "replays/desk.replay", .until = 90 });
    defer Session.freeReplayResult(allocator, result);
    try expectEqual(@as(u32, 0), result.skipped_inputs);
    return result.final_digest;
}

test "ops.play_hands: a recording of a drag and a typed line ends the same in a window of any size" {
    const whole = try deskEnds(.{ 1280, 720 }, true, true);
    try expectEqual(whole, try deskEnds(.{ 1920, 1080 }, true, true));
    try expectEqual(whole, try deskEnds(.{ 800, 600 }, true, true));
    // Each of the two did something.
    try std.testing.expect(whole != try deskEnds(.{ 1280, 720 }, false, true));
    try std.testing.expect(whole != try deskEnds(.{ 1280, 720 }, true, false));
}

const lid_files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[]},\"Script\":{\"path\":\"scripts/game.lua\"}") },
    .{ .path = "scripts/game.lua", .text =
    \\function on_start()
    \\  zigame.ui.set_items("bag", { { id = 11, name = "Sword" }, {} })
    \\  zigame.ui.set_items("worn", { { place = "hand", label = "Main hand" } })
    \\  zigame.ui.show("trade")
    \\end
    },
    .{ .path = "ui/trade.json", .text =
    \\{"zigame_scene":1,"entities":[{"id":0,"name":"Trade","components":{"Screen":{"layer":"window","pauses_world":false,"captures_input":false,"interactive":"focus"}}},
    \\{"id":1,"name":"Items","parent":0,"components":{"List":{"items":"bag","select":"one","anchor":"top_left","pivot":"top_left","offset":[100,100],"size":[400,300],"row_height":60},"Draggable":{},"DropSlot":{}}},
    \\{"id":2,"name":"Words","parent":1,"components":{"Text":{"text":"{item.name}","size":[100,40],"height_mode":"pixels"}}},
    \\{"id":3,"name":"Worn","parent":0,"components":{"List":{"items":"worn","anchor":"top_left","pivot":"top_left","offset":[700,100],"size":[400,200],"row_height":60},"DropSlot":{"keeps":"place, label"}}},
    \\{"id":4,"name":"What","parent":3,"components":{"Text":{"text":"{item.label} {item.name}","size":[100,40],"height_mode":"pixels"}}},
    \\{"id":5,"name":"Lid","parent":0,"components":{"Panel":{"color":"background","anchor":"top_left","pivot":"top_left","offset":[680,80],"size":[440,240]}}}]}
    },
};

test "ops.play_hands: a drag to a place under a plain box says what is in the way" {
    var kit = try Kit.init(&lid_files);
    defer kit.deinit();
    try kit.save("tests/play.lua",
        \\test("lid", function(t)
        \\  t.load("scenes/main.json")
        \\  t.step(4)
        \\  t.drag("Sword", { "Worn", row = 1 })
        \\end)
    );
    const result = try kit.session.ops().runTests(allocator, .{});
    defer Session.freeTestRunResult(allocator, result);
    try std.testing.expectEqual(@as(usize, 1), result.cases.len);
    try std.testing.expect(result.cases[0].outcome == .failed);
    try std.testing.expect(std.mem.indexOf(u8, result.cases[0].message, "is under \"Lid\"") != null);
}
