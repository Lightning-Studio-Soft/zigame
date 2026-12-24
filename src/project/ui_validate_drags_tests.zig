//! What `zigame check` says about dragging (`ui_validate_drags.zig`), word for word.
const std = @import("std");
const kit_mod = @import("../ops/screen_test_kit.zig");
const Session = @import("../ops/ops.zig").Session;

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;

const scene = kit_mod.gameScene("\"Screens\":{\"screens\":[]},\"Levels\":{\"levels\":[{\"name\":\"One\",\"scene\":\"scenes/main.json\"}]},\"Variables\":{\"vars\":[{\"name\":\"gold\",\"number\":3}]}");
const items =
    \\[{"id":"sword","name":"Long sword","slot":"hand","count":1},{"id":"rope","name":"Rope","slot":"","count":4}]
;
/// A screen with a thing to take, for a screen that has only slots.
const other_screen =
    \\{"zigame_scene":1,"entities":[{"id":0,"name":"Other","components":{"Screen":{}}},{"id":1,"name":"Shelf","parent":0,"components":{"List":{"items":"shelf"},"Draggable":{}}}]}
;

/// What `check` says about `ui/page.json` of these widgets, a line each, in order. `other`
/// is a second screen, empty for none.
fn said(screen: []const u8, widgets: []const u8, script: []const u8, other: []const u8) ![]u8 {
    const text = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\":1,\"entities\":[{{\"id\":0,\"name\":\"Root\",\"components\":{{\"Screen\":{s}}}}},{s}]}}", .{ screen, widgets });
    defer allocator.free(text);
    var files: std.ArrayList(kit_mod.File) = .empty;
    defer files.deinit(allocator);
    try files.appendSlice(allocator, &.{
        .{ .path = "scenes/main.json", .text = scene },
        .{ .path = "data/items.json", .text = items },
        .{ .path = "scripts/game.lua", .text = script },
        .{ .path = "ui/page.json", .text = text },
    });
    if (other.len != 0) try files.append(allocator, .{ .path = "ui/other.json", .text = other });
    var kit = try Kit.init(files.items);
    defer kit.deinit();
    const result = try kit.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (result.diagnostics) |diagnostic| {
        if (std.mem.eql(u8, diagnostic.path orelse "", "ui/page.json")) try out.print(allocator, "{s}\n", .{diagnostic.message});
    }
    return out.toOwnedSlice(allocator);
}

fn expectSaid(widgets: []const u8, script: []const u8, other: []const u8, expected: []const u8) !void {
    const text = try said("{}", widgets, script, other);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, text, "\n"));
}

const words = "\"components\":{\"Text\":{\"text\":\"{item.name}\"}}}";

test "project.ui_validate: a bag whose rows are dragged to slots that hear nothing says nothing here" {
    try expectSaid(
        \\{"id":1,"name":"Bag","parent":0,"components":{"List":{"items":"data/items.json"},"Draggable":{"when":"{item.slot}"},"DropSlot":{"adds":"count","most":"20"}}},
        \\{"id":2,"name":"Row","parent":1,
    ++ words ++
        \\,{"id":3,"name":"Hand","parent":0,"components":{"List":{"items":"worn"},"Draggable":{"away":"clear"},"DropSlot":{"accepts":"{drag.slot} = {item.place}; {drag.count} = 1","keeps":"place",
        \\ "reactions":[{"on":"refuse","do":"set_variable","target":"gold","value":"0"}]}}},
        \\{"id":4,"name":"Bin","parent":0,"components":{"Panel":{},"DropSlot":{"reactions":[{"on":"drop","do":"add_to_variable","target":"gold","value":"1"}]}}},
        \\{"id":5,"name":"Hint","parent":0,"components":{"Text":{"text":"{drag.name} from {drag.list}"}}},
        \\{"id":6,"name":"Row","parent":3,
    ++ words, "", "", "");
}

test "project.ui_validate: a slot's rule is asked of the thing and of the row it is put on" {
    try expectSaid(
        \\{"id":1,"name":"Bag","parent":0,"components":{"List":{"items":"data/items.json"},"Draggable":{"when":"{item.bound} = false","value":"{item.nam}"},
        \\ "DropSlot":{"accepts":"{drag.weight} < 5; {item.place}; {drag.slot} = hand or feet","keeps":"place","adds":"number"}}},
        \\{"id":2,"name":"Row","parent":1,
    ++ words, "", "",
        \\Bag asks for "bound" of a row, and no row of data/items.json has one (they have: id, name, slot, count)
        \\Bag asks for "nam" of a row, and no row of data/items.json has one (they have: id, name, slot, count)
        \\Bag shows {drag.weight}, and nothing that can be dragged has a "weight" (there are: list, value, id, name, slot, count)
        \\Bag asks for "place" of a row, and no row of data/items.json has one (they have: id, name, slot, count)
        \\Bag asks "{drag.weight} < 5; {item.place}; {drag.slot} = hand or feet": clauses that must all hold go between ; and there is no "or" (two widgets, each with a line of its own, say that)
        \\Bag asks for "place" of a row, and no row of data/items.json has one (they have: id, name, slot, count)
        \\Bag asks for "number" of a row, and no row of data/items.json has one (they have: id, name, slot, count)
    );
}

test "project.ui_validate: a thing no slot takes and a slot nothing comes to are named, and what is on another screen counts" {
    const bag =
        \\{"id":1,"name":"Bag","parent":0,"components":{"List":{"items":"data/items.json"},"Draggable":{}}},
        \\{"id":2,"name":"Row","parent":1,
    ++ words;
    const alone = "Bag can be dragged, and no screen has a DropSlot that takes anything";
    try expectSaid(bag, "", "", alone);
    try expectSaid(bag, "zigame.on('ui_discard', print)", "", "");
    // Another screen has things and no slot.
    try expectSaid(bag, "", other_screen, alone);
    const hand =
        \\{"id":1,"name":"Hand","parent":0,"components":{"List":{"items":"worn"},"DropSlot":{"accepts":"{drag.slot} = hand"}}},
        \\{"id":2,"name":"Row","parent":1,
    ++ words;
    try expectSaid(hand, "", "",
        \\Hand shows {drag.slot}, and no screen has a Draggable that can be taken
        \\Hand is a place to put things, and no screen has a Draggable that can be taken
    );
    try expectSaid(hand, "", other_screen, "");
}

test "project.ui_validate: what a slot does is for the rows of a list, and a drop that is only told has to be heard" {
    try expectSaid(
        \\{"id":1,"name":"Bin","parent":0,"components":{"Panel":{},"DropSlot":{"does":"move","adds":"count"}}},
        \\{"id":2,"name":"Bank","parent":0,"components":{"List":{"items":"bank"},"DropSlot":{"does":"none","adds":"count"}}},
        \\{"id":3,"name":"Queue","parent":0,"components":{"List":{"items":"queue"},"DropSlot":{"does":"move","most":"5"}}},
        \\{"id":4,"name":"Row","parent":2,
    ++ words ++
        \\,{"id":5,"name":"Row","parent":3,
    ++ words, "", other_screen,
        \\Bin is no List, so it has no row to change: does, keeps, adds and most are for the rows of a list, and here a drop is only told
        \\Bin takes things and nothing comes of it: a row with "on": "drop", or in a script zigame.on("ui_drop", function(event) if event.widget == "Bin" then ... end end)
        \\Bank adds up "count" and does none: only swap and copy add equal rows up
        \\Bank takes things and nothing comes of it: a row with "on": "drop", or in a script zigame.on("ui_drop", function(event) if event.widget == "Bank" then ... end end)
        \\Queue has most and no adds, which is the value it counts: "adds": "count"
    );
}

test "project.ui_validate: a component's rows are changed by the game alone, and a row's own widget is no row" {
    try expectSaid(
        \\{"id":1,"name":"Levels","parent":0,"components":{"List":{"items":"Levels.levels"},"Draggable":{"away":"clear"},"DropSlot":{}}},
        \\{"id":2,"name":"Row","parent":1,"components":{"Text":{"text":"{item.name}"},"Draggable":{}}}
    , "", "",
        \\Levels has "away": "clear", and its rows are Levels.levels, which only the game changes: a row with "on": "discard", or zigame.on("ui_discard"), does it
        \\Row is in a list's row and has a Draggable, so a drop changes no table: put the Draggable beside the List, for each of its rows
        \\Levels does swap with its rows, and they are Levels.levels, which only the game changes: "does": "none", and a script does it on ui_drop
    );
}

test "project.ui_validate: a row that waits for a drag needs a thing or a slot, and a hand needs a screen that takes input" {
    try expectSaid(
        \\{"id":1,"name":"Go","parent":0,"components":{"Button":{"label":"Go","reactions":[{"on":"drop","do":"quit_game"},{"on":"discard","do":"quit_game"}]}}}
    , "", "",
        \\Go waits for "drop", and there is no DropSlot on it or in it
        \\Go waits for "discard", and there is no Draggable on it or in it
    );
    const text = try said("{\"captures_input\":false,\"pauses_world\":false}",
        \\{"id":1,"name":"Bag","parent":0,"components":{"List":{"items":"bag"},"Draggable":{},"DropSlot":{}}},
        \\{"id":2,"name":"Row","parent":1,
    ++ words, "", "");
    defer allocator.free(text);
    try std.testing.expectEqualStrings(
        \\Bag has a Draggable, and its screen takes no input (interactive is none and captures_input is off)
        \\Bag has a DropSlot, and its screen takes no input (interactive is none and captures_input is off)
        \\
    , text);
}
