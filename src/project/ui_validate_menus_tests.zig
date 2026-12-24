//! What `zigame check` says about menus and questions (`ui_validate_menus.zig`), word for
//! word.
const std = @import("std");
const kit_mod = @import("../ops/screen_test_kit.zig");
const Session = @import("../ops/ops.zig").Session;

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;

const scene = kit_mod.gameScene("\"Screens\":{\"screens\":[]},\"Variables\":{\"vars\":[{\"name\":\"gold\",\"number\":3}]}");
const items =
    \\[{"id":"sword","name":"Long sword","slot":"hand","price":14},{"id":"rope","name":"Rope","slot":"","price":0}]
;

/// What `check` says about `ui/<name>.json` of these widgets, a line each, in order.
fn said(name: []const u8, screen: []const u8, widgets: []const u8, script: []const u8) ![]u8 {
    const text = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\":1,\"entities\":[{{\"id\":0,\"name\":\"Root\",\"components\":{{\"Screen\":{s}}}}},{s}]}}", .{ screen, widgets });
    defer allocator.free(text);
    const path = try std.fmt.allocPrint(allocator, "ui/{s}.json", .{name});
    defer allocator.free(path);
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = scene },
        .{ .path = "data/items.json", .text = items },
        .{ .path = "scripts/game.lua", .text = script },
        .{ .path = path, .text = text },
    });
    defer kit.deinit();
    const result = try kit.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (result.diagnostics) |diagnostic| {
        if (std.mem.eql(u8, diagnostic.path orelse "", path)) try out.print(allocator, "{s}\n", .{diagnostic.message});
    }
    return out.toOwnedSlice(allocator);
}

fn expectSaid(widgets: []const u8, script: []const u8, expected: []const u8) !void {
    return expectSaidOn("{}", widgets, script, expected);
}

fn expectSaidOn(screen: []const u8, widgets: []const u8, script: []const u8, expected: []const u8) !void {
    const text = try said("page", screen, widgets, script);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, text, "\n"));
}

test "project.ui_validate: a bag's menu whose lines are heard, and a question that is answered, say nothing here" {
    const bag =
        \\{"id":1,"name":"Window","parent":0,"components":{"Panel":{}}},
        \\{"id":2,"name":"Bag","parent":1,"components":{"List":{"items":"data/items.json"},"ContextMenu":{"title":"{item.name}","options":[
        \\ {"label":"Wear","value":"wear","when":"{item.slot}"},{"label":"Sell for {item.price}","value":"sell","when":"{item.price} > 0","effect":"enable"},{"label":"Destroy","value":"destroy"}],
        \\ "reactions":[{"on":"menu","event":"sell","do":"add_to_variable","target":"gold","value":"{item.price}"},{"on":"menu","event":"destroy","do":"ask","target":"destroy","value":"Destroy {item.name}?"}]}}},
        \\{"id":3,"name":"Row","parent":2,"components":{"Text":{"text":"{item.name}"}}}
    ;
    try expectSaidOn("{\"reactions\":[{\"on\":\"yes\",\"event\":\"destroy\",\"do\":\"set_variable\",\"target\":\"gold\",\"value\":\"0\"}]}", bag, "", "");
}

test "project.ui_validate: what a menu says and shows is asked of its row" {
    try expectSaid(
        \\{"id":1,"name":"Bag","parent":0,"components":{"List":{"items":"data/items.json"},"ContextMenu":{"title":"{item.nam}","style":"odd","options":[
        \\ {"label":"Sell for {item.price}"},{"value":"nothing"},{"label":"Look","icon":"art/eye.png","when":"{item.weight} > 2"},{"label":"Lock","effect":"select"},
        \\ {"label":"Send","value":"send_it_to_the_first_friend_on_the_list"}]}}},
        \\{"id":2,"name":"Row","parent":1,"components":{"Text":{"text":"{item.name}"}}},
        \\{"id":3,"name":"Door","parent":0,"components":{"Panel":{},"ContextMenu":{}}}
    , "zigame.on('ui_menu', print)",
        \\Bag names style "odd", and the theme has neither that nor "odd_option", so it takes none (project.json theme.styles)
        \\Bag asks for "nam" of a row, and no row of data/items.json has one (they have: id, name, slot, price)
        \\Bag: "Sell for {item.price}" is called by its words when it is taken, and those change: give the line a value
        \\Bag: line 2 of its menu says nothing: label is what it says
        \\Bag asks for "weight" of a row, and no row of data/items.json has one (they have: id, name, slot, price)
        \\Bag shows "art/eye.png", which is not in the project
        \\Bag: "Lock" has effect select and no when, which is what it goes by
        \\Bag: "send_it_to_the_first_friend_on_the_list" is more than the 31 letters a row's event holds, so only zigame.on("ui_menu") can tell it from others
        \\Door has a ContextMenu with no options, so nothing opens: {"label": "Sell", "value": "sell"} is one
    );
}

test "project.ui_validate: a row that waits for a line no menu has, or for the answer to what nobody asks, is named" {
    try expectSaid(
        \\{"id":1,"name":"Bag","parent":0,"components":{"Panel":{},"ContextMenu":{"options":[{"label":"Sell","value":"sell"}],
        \\ "reactions":[{"on":"menu","event":"sel","do":"set_variable","target":"gold","value":"1"},{"on":"menu","event":"sell","do":"ask","target":"sell","value":"Sell it?"}]}}},
        \\{"id":2,"name":"Beside","parent":0,"components":{"Button":{"label":"Beside","reactions":[{"on":"menu","event":"sell","do":"set_variable","target":"gold","value":"2"},{"on":"yes","event":"sell","do":"set_variable","target":"gold","value":"3"}]}}},
        \\{"id":3,"name":"Quit","parent":0,"components":{"Button":{"label":"Quit","reactions":[{"on":"click","do":"ask","value":"Leave the game?"},{"on":"no","event":"stay","do":"quit_game"}]}}}
    , "",
        \\Beside waits for "sell" of a menu, and no ContextMenu on it or in it has a line of that value
        \\Beside waits for the answer to "sell", and nothing on it or in it asks that: an ask row's target is what the question is called
        \\Quit asks "Leave the game?", and nothing hears the answer: a row beside it with "on": "yes" (and a target to call the question by), or in a script zigame.on("ui_yes", function(event) if event.value == "leave" then ... end end)
        \\Quit waits for the answer to "stay", and nothing on it or in it asks that: an ask row's target is what the question is called
        \\Bag waits for "sel" of a menu, and no ContextMenu on it or in it has a line of that value
        \\Bag asks "Sell it?", and nothing hears the answer: a row beside it with "on": "yes", "event": "sell", or in a script zigame.on("ui_yes", function(event) if event.value == "sell" then ... end end)
    );
}

test "project.ui_validate: a script that listens for the answer is somebody who hears it" {
    const quit =
        \\{"id":1,"name":"Quit","parent":0,"components":{"Button":{"label":"Quit","reactions":[{"on":"click","do":"ask","target":"quit","value":"Leave the game?"}]}}}
    ;
    try expectSaid(quit, "zigame.on(\"ui_yes\", function(event) if event.value == \"quit\" then zigame.app.quit() end end)", "");
}

test "project.ui_validate: a menu on a screen that takes no input never opens, and a dialog without its two buttons cannot be answered" {
    const hud = try said("page", "{\"interactive\":\"none\",\"captures_input\":false,\"pauses_world\":false}",
        \\{"id":1,"name":"Icon","parent":0,"components":{"Panel":{},"ContextMenu":{"options":[{"label":"Drop"}]}}}
    , "zigame.on('ui_menu', print)");
    defer allocator.free(hud);
    try std.testing.expectEqualStrings("Icon has a ContextMenu that never opens: its screen takes no input (interactive is none and captures_input is off)\n", hud);
    const dialog = try said("ask", "{}",
        \\{"id":1,"name":"Words","parent":0,"components":{"Text":{"text":"{ask.question}"}}},
        \\{"id":2,"name":"Yes","parent":0,"components":{"Button":{"label":"{ask.yes}"}}}
    , "");
    defer allocator.free(dialog);
    try std.testing.expectEqualStrings("this is the dialog the game asks its questions with, and it has no Button called No, so nobody can answer that (it shows {ask.question}, {ask.title}, {ask.yes} and {ask.no})\n", dialog);
}
