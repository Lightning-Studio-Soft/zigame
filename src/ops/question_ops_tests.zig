//! A question with a yes and a no in a game that plays: from a menu of a bag, from a
//! script and from something in the game (docs/UI.md -> "Menus and questions").
const std = @import("std");
const question_ops = @import("question_ops.zig");
const screen_ops = @import("screen_ops.zig");
const components = @import("../components/mod.zig");
const kit_mod = @import("screen_test_kit.zig");
const layout = @import("../ui/layout.zig");

const Kit = kit_mod.Kit;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scene = kit_mod.gameScene(
    "\"Screens\":{\"screens\":[{\"name\":\"pause\",\"path\":\"ui/pause.json\"}],\"pause_screen\":\"pause\"}," ++
        "\"Script\":{\"path\":\"scripts/game.lua\"}," ++
        "\"Trigger\":{\"reactions\":[" ++
        "{\"on\":\"custom\",\"event\":\"door\",\"do\":\"ask\",\"target\":\"open\",\"value\":\"Open door {ticks}? {level.name}\"}," ++
        "{\"on\":\"yes\",\"event\":\"open\",\"do\":\"set_variable\",\"target\":\"answer\",\"value\":\"opened\"}]}," ++
        "\"Variables\":{\"vars\":[{\"name\":\"ticks\"},{\"name\":\"answer\",\"kind\":\"text\",\"text\":\"\"}]}",
);
const game_lua =
    \\local handle
    \\local function say(words) zigame.vars.set("answer", zigame.vars.get("answer") .. words .. ".") end
    \\function on_start()
    \\  zigame.ui.set_items("bag", { { name = "Sword" }, { name = "Rope" }, { name = "Lamp" } })
    \\end
    \\function on_update() zigame.vars.set("ticks", zigame.vars.get("ticks") + 1) end
    \\zigame.on("ui_yes", function(e) say("yes " .. e.value .. " " .. e.item.name) zigame.ui.remove_item("bag", e.row) end)
    \\zigame.on("ui_no", function(e) say("no " .. e.value .. " " .. e.item.name) end)
    \\zigame.on("cave", function()
    \\  zigame.ui.ask("Leave the cave?", { title = "The cave", yes = "Leave", no = "@stay" }, function(yes) say("cave " .. tostring(yes)) end)
    \\  zigame.ui.ask("Save first?", { focus = "yes" }, function(yes) say("save " .. tostring(yes)) end)
    \\end)
    \\zigame.on("rest", function()
    \\  handle = zigame.ui.ask("Rest here?", { pauses = false }, function(yes) say("rest " .. tostring(yes)) end) or say("not asked")
    \\end)
    \\zigame.on("move_on", function() zigame.cancel(handle) end)
    \\zigame.on("wait", function()
    \\  zigame.ui.ask("@go_on", { title = "@go_on", pauses = false }, function(yes) say("wait " .. tostring(yes)) end)
    \\  zigame.ui.ask("Is it called {ticks}?", { pauses = false }, function(yes) say("name " .. tostring(yes)) end)
    \\end)
;
const bag_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Bag","components":{"Screen":{"layer":"window","pauses_world":false,"captures_input":false,"interactive":"focus"}}},
    \\{"id":1,"name":"Things","parent":0,"components":{"List":{"items":"bag","anchor":"top_left","pivot":"top_left","offset":[100,100],"size":[400,400]},
    \\ "ContextMenu":{"options":[{"label":"Drop","value":"drop"},{"label":"Destroy","value":"destroy"}],
    \\  "reactions":[{"on":"menu","event":"destroy","do":"ask","target":"destroy","value":"Destroy {item.name}?"}]}}},
    \\{"id":2,"name":"Name","parent":1,"components":{"Text":{"text":"{item.name}","size":[100,40],"height_mode":"pixels"}}}]}
;
const pause_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Pause","components":{"Screen":{"order":950}}},
    \\{"id":1,"name":"Leave","parent":0,"components":{"Button":{"label":"Leave","size":[200,60],
    \\ "reactions":[{"on":"click","do":"ask","target":"leave","value":"@leave_it"},{"on":"yes","event":"leave","do":"set_variable","target":"answer","value":"left"}]}}}]}
;
const own_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Mine","components":{"Screen":{"name":"ask","layer":"dialog","focus":"No"}}},
    \\{"id":1,"name":"Words","parent":0,"components":{"Text":{"text":"Sir, {ask.question}"}}},
    \\{"id":2,"name":"Yes","parent":0,"components":{"Button":{"label":"{ask.yes}","anchor":"bottom_left","pivot":"bottom_left"}}},
    \\{"id":3,"name":"No","parent":0,"components":{"Button":{"label":"{ask.no}","anchor":"bottom_right","pivot":"bottom_right"}}}]}
;
const files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = scene },
    .{ .path = "scripts/game.lua", .text = game_lua },
    .{ .path = "ui/bag.json", .text = bag_json },
    .{ .path = "ui/pause.json", .text = pause_json },
    .{ .path = "strings.json", .text = "{\"stay\":\"Stay a while\",\"leave_it\":\"Leave the game?\",\"go_on\":\"Go on after {ticks} steps?\"}" },
};

/// The words a widget of what is shown has on it, copied into `buffer`.
fn said(kit: *Kit, name: []const u8, buffer: []u8) ![]const u8 {
    const node = try nodeOf(kit, name);
    if (node.text.len > buffer.len) return error.NoSpaceLeft;
    @memcpy(buffer[0..node.text.len], node.text);
    return buffer[0..node.text.len];
}

fn nodeOf(kit: *Kit, name: []const u8) !layout.Node {
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    try kit.session.presentationNodes(1920, 1080, &nodes);
    var at = nodes.items.len;
    while (at > 0) {
        at -= 1;
        if (std.mem.eql(u8, nodes.items[at].name, name) and nodes.items[at].part == .none) return nodes.items[at];
    }
    return error.NoSuchNode;
}

fn text(kit: *Kit, name: []const u8) []const u8 {
    return components.variables_mod.tableConst(&kit.session.world).?.get(name).?.getText();
}

fn number(kit: *Kit, name: []const u8) f64 {
    return components.variables_mod.tableConst(&kit.session.world).?.get(name).?.number;
}

/// Something in the game happens that a script or a row listens to.
fn tell(kit: *Kit, name: []const u8) !void {
    // About the game itself, whose script and rows hear it.
    var event = components.event_bus.Event{ .kind = .custom, .source = kit.session.world.entitiesWith(components.Variables)[0] };
    event.setName(name);
    kit.session.bus.emitNextFrame(event);
    try kit.step(2);
}

fn press(kit: *Kit, name: []const u8) !void {
    try kit.tap(.{ .kind = .gamepad_button, .name = name }, 2);
}

/// Down to the row at `place` of the bag, and the last line of its menu, with a pad.
fn destroyWithPad(kit: *Kit, place: usize) !void {
    const instance = kit.session.screens.find("bag").?;
    for (0..8) |_| {
        if (instance.view.focus_row != 0 and placeOfFocus(kit) == place) break;
        try press(kit, if (placeOfFocus(kit) > place) "dpup" else "dpdown");
    }
    try press(kit, "north");
    try press(kit, "dpdown");
    try press(kit, "south");
}

/// The place in its table of the row that has the focus.
fn placeOfFocus(kit: *Kit) usize {
    const instance = kit.session.screens.find("bag").?;
    const set = kit.session.screen_state.tables.find("bag") orelse return 0;
    return set.indexOf(instance.view.focus_row) orelse 0;
}

test "ops.question: what a menu destroys is asked for by name: back keeps it, and Yes takes that very row" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("bag");
    try kit.step(2);
    try destroyWithPad(&kit, 1);
    var buffer: [200]u8 = undefined;
    try expectEqualStrings("Destroy Rope?", try said(&kit, "Question", &buffer));
    try expectEqualStrings("Yes", try said(&kit, "Yes", &buffer));
    // Whoever presses twice destroys nothing.
    try expectEqualStrings("No", kit.focus("ask"));
    try kit.tap(.{ .kind = .key, .name = "Escape" }, 2);
    try expect(!kit.shown("ask") and kit.shown("bag") and !kit.shown("pause"));
    try expectEqualStrings("no destroy Rope.", text(&kit, "answer"));

    // The game goes on behind a window's question, and the focus is back on the row.
    const before = number(&kit, "ticks");
    try destroyWithPad(&kit, 1);
    try expect(kit.shown("ask") and number(&kit, "ticks") > before);
    try press(&kit, "dpleft");
    try expectEqualStrings("Yes", kit.focus("ask"));
    try press(&kit, "south");
    try expect(!kit.shown("ask"));
    try expectEqualStrings("no destroy Rope.yes destroy Rope.", text(&kit, "answer"));
    try expectEqual(@as(usize, 2), kit.session.screen_state.tables.find("bag").?.rows.items.len);
}

test "ops.question: a script's questions come one after the other, stand the game still, and tell their function once" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.step(1);
    const listeners = kit.session.scripts.?.listeners.items.len;
    try tell(&kit, "cave");
    var buffer: [200]u8 = undefined;
    try expectEqualStrings("Leave the cave?", try said(&kit, "Question", &buffer));
    try expectEqualStrings("The cave", try said(&kit, "Title", &buffer));
    try expectEqualStrings("Leave", try said(&kit, "Yes", &buffer));
    try expectEqualStrings("Stay a while", try said(&kit, "No", &buffer));
    const before = number(&kit, "ticks");
    try kit.step(10);
    try expectEqual(before, number(&kit, "ticks"));

    const yes = try nodeOf(&kit, "Yes");
    try kit.tap(.{ .kind = .mouse_button, .name = "left", .x = yes.rect.x + 20, .y = yes.rect.y + 20 }, 2);
    try expectEqualStrings("cave true.", text(&kit, "answer"));
    // The next one is up already, begins on Yes as it was told to, and has no title.
    try expectEqualStrings("Save first?", try said(&kit, "Question", &buffer));
    try expectEqualStrings("Yes", kit.focus("ask"));
    try std.testing.expectError(error.NoSuchNode, nodeOf(&kit, "Title"));
    try press(&kit, "east");
    try expectEqualStrings("cave true.save false.", text(&kit, "answer"));
    try expect(!kit.shown("ask") and number(&kit, "ticks") > before);
    try kit.step(2);
    try expectEqual(listeners, kit.session.scripts.?.listeners.items.len);
}

test "ops.question: something in the game asks with its own words filled in, and its rows hear the answer" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.step(3);
    try tell(&kit, "door");
    var buffer: [200]u8 = undefined;
    const question = try said(&kit, "Question", &buffer);
    try expect(std.mem.startsWith(u8, question, "Open door ") and std.mem.indexOfScalar(u8, question, '{') == null);
    try press(&kit, "dpleft");
    try press(&kit, "south");
    try kit.step(1);
    try expectEqualStrings("opened", text(&kit, "answer"));
}

test "ops.question: a question is over the menu that asks it, and that menu's own rows hear the answer" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("pause");
    try kit.step(2);
    try press(&kit, "south");
    var buffer: [200]u8 = undefined;
    try expectEqualStrings("Leave the game?", try said(&kit, "Question", &buffer));
    const front = kit.session.screens.front().?;
    try expectEqualStrings("ask", front.name());
    // The menu under it has nothing of the pointer and nothing of the keys.
    try press(&kit, "dpup");
    try expectEqualStrings("Leave", kit.focus("pause"));
    try press(&kit, "dpleft");
    try press(&kit, "south");
    try kit.step(1);
    try expectEqualStrings("left", text(&kit, "answer"));
    try expect(kit.shown("pause"));
}

test "ops.question: nobody is told when what asked is gone, and the question goes too" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("bag");
    try kit.step(2);
    try destroyWithPad(&kit, 0);
    try expect(kit.shown("ask"));
    try kit.session.ops().hideScreen(.{ .name = "bag" });
    try kit.step(2);
    try expect(!kit.shown("ask"));

    try tell(&kit, "rest");
    try expect(kit.shown("ask"));
    // The game goes on behind this one, so the script can take it back.
    try tell(&kit, "move_on");
    try kit.step(1);
    try expect(!kit.shown("ask"));
    try expectEqualStrings("", text(&kit, "answer"));
}

test "ops.question: a script that asks again while it waits asks once, and more than eight are not kept" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.step(1);
    const listeners = kit.session.scripts.?.listeners.items.len;
    for (0..12) |_| try tell(&kit, "rest");
    try expectEqual(@as(usize, 1), kit.session.screen_state.asks.count);
    try expectEqual(listeners + 1, kit.session.scripts.?.listeners.items.len);
    var buffer: [16]u8 = undefined;
    for (0..question_ops.max_waiting) |count| {
        const question = try std.fmt.bufPrint(&buffer, "Number {d}?", .{count});
        try expectEqual(count + 1 < question_ops.max_waiting, question_ops.ask(kit.session, .{ .entity = 1 }, .{ .question = question }));
    }
    // A row that is run twice asks once too.
    try expect(question_ops.ask(kit.session, .{ .entity = 1 }, .{ .question = "Number 0?" }));
    try expect(!question_ops.ask(kit.session, .{ .entity = 2 }, .{ .question = "Number 0?" }));
    try expectEqual(@as(usize, question_ops.max_waiting), kit.session.screen_state.asks.count);
}

test "ops.question: what a script asks by a key has the game's values in it, with other numbers it is the same question, and its own words stay as they are" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.step(5);
    try tell(&kit, "wait");
    var buffer: [200]u8 = undefined;
    var title: [200]u8 = undefined;
    const question = try said(&kit, "Question", &buffer);
    try expect(std.mem.startsWith(u8, question, "Go on after ") and std.mem.endsWith(u8, question, " steps?"));
    try expect(try std.fmt.parseInt(u32, question["Go on after ".len .. question.len - " steps?".len], 10) >= 5);
    try expectEqualStrings(question, try said(&kit, "Title", &title));
    // The game goes on behind it, so the number is another every time.
    try tell(&kit, "wait");
    try tell(&kit, "wait");
    try expectEqual(@as(usize, 2), kit.session.screen_state.asks.count);
    try press(&kit, "east");
    try expectEqualStrings("wait false.", text(&kit, "answer"));
    try expectEqualStrings("Is it called {ticks}?", try said(&kit, "Question", &buffer));
}

test "ops.question: a screen of the game's own called ask is the dialog" {
    const own = files ++ [_]kit_mod.File{.{ .path = "ui/ask.json", .text = own_json }};
    var kit = try Kit.init(&own);
    defer kit.deinit();
    try kit.step(1);
    try tell(&kit, "cave");
    var buffer: [200]u8 = undefined;
    try expectEqualStrings("Sir, Leave the cave?", try said(&kit, "Words", &buffer));
    try kit.step(1);
    try expectEqualStrings("No", kit.focus("ask"));
    try press(&kit, "dpleft");
    try press(&kit, "south");
    try expectEqualStrings("cave true.", text(&kit, "answer"));
    try expectEqualStrings("Sir, Save first?", try said(&kit, "Words", &buffer));
}

test "ops.question: in a match only a screen asks, for each machine would answer for itself" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("pause");
    try kit.step(2);
    const session = kit.session;
    const source = session.input_source;
    session.input_source = .network;
    defer session.input_source = source;
    question_ops.askRow(session, &session.world, 1, 0, "open", "Open it?");
    try expectEqual(@as(?u32, null), question_ops.scriptAsk(session, &.{ .question = "Rest here?" }, 1));
    try expectEqual(@as(usize, 0), session.screen_state.asks.count);
    const menu = &session.screens.find("pause").?.world;
    question_ops.askRow(session, menu, 1, 0, "leave", "Leave?");
    try expectEqual(@as(usize, 1), session.screen_state.asks.count);
    // And it holds up nobody else's game: the keys are this player's alone meanwhile.
    try expect(!session.screen_state.asks.waiting[0].pauses);
    question_ops.settle(session);
    try expect(session.screens.isShown("ask"));
    try expect(screen_ops.ownMenu(session) and !screen_ops.hasActions(session) and !screen_ops.stopsWorld(session));
}

test "ops.question: the engine's own dialog is measured like any screen, and shown by hand it is refused" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try std.testing.expectError(error.InvalidField, kit.session.ops().showScreen(.{ .name = "ask" }));
    const instance = try question_ops.openScratch(kit.session);
    defer {
        instance.deinit();
        kit.session.allocator.destroy(instance);
    }
    try expectEqualStrings("Are you sure?", question_ops.wordsOf(kit.session, "question").?);
    try expectEqual(@as(?[]const u8, null), question_ops.wordsOf(kit.session, "score"));
}
