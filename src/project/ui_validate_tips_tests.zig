//! What `zigame check` says about tooltips (`ui_validate_tips.zig`), word for word.
const std = @import("std");
const kit_mod = @import("../ops/screen_test_kit.zig");
const Session = @import("../ops/ops.zig").Session;

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;

const scene = kit_mod.gameScene(
    "\"Screens\":{\"screens\":[]},\"Variables\":{\"vars\":[{\"name\":\"gold\",\"number\":3}]}",
);
const items =
    \\[{"id":"sword","name":"Long sword","slot":"hand","damage":14,"rarity":"rare"},
    \\ {"id":"rope","name":"Rope","slot":"","damage":0,"rarity":"odd"}]
;
const worn =
    \\[{"slot":"hand","name":"Dagger","damage":5}]
;

/// What `check` says about one screen of these widgets, a line each, in order.
fn said(screen: []const u8, widgets: []const u8) ![]u8 {
    const text = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\":1,\"entities\":[{{\"id\":0,\"name\":\"Root\",\"components\":{{\"Screen\":{s}}}}},{s}]}}", .{ screen, widgets });
    defer allocator.free(text);
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = scene },
        .{ .path = "data/items.json", .text = items },
        .{ .path = "data/worn.json", .text = worn },
        .{ .path = "ui/page.json", .text = text },
    });
    defer kit.deinit();
    const result = try kit.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (result.diagnostics) |diagnostic| {
        if (!std.mem.eql(u8, diagnostic.path orelse "", "ui/page.json")) continue;
        try out.print(allocator, "{s}\n", .{diagnostic.message});
    }
    return out.toOwnedSlice(allocator);
}

fn expectSaid(widgets: []const u8, expected: []const u8) !void {
    return expectSaidOn("{}", widgets, expected);
}

fn expectSaidOn(screen: []const u8, widgets: []const u8, expected: []const u8) !void {
    const text = try said(screen, widgets);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, text, "\n"));
}

test "project.ui_validate: tooltips that say something of a widget, a row and a link say nothing here" {
    try expectSaid(
        \\{"id":1,"name":"Buy","parent":0,"components":{"Button":{"label":"Buy"},"Tooltip":{"text":"You have {gold} gold"}}},
        \\{"id":2,"name":"Bag","parent":0,"components":{"List":{"items":"data/items.json"},"Tooltip":{"template":"Card","compare":"data/worn.json","compare_where":"slot = {item.slot}","compare_title":"Worn"}}},
        \\{"id":3,"name":"Row","parent":2,"components":{"Text":{"text":"{item.name}"}}},
        \\{"id":4,"name":"Card","parent":0,"components":{"Panel":{"visible":false}}},
        \\{"id":5,"name":"What","parent":4,"components":{"Text":{"text":"{item.name} {item.damage - other.damage:+}"}}},
        \\{"id":6,"name":"Better","parent":4,"components":{"Text":{"text":"Better than {other.name}"},"ShowWhen":{"when":"{other.damage} < {item.damage}"}}},
        \\{"id":7,"name":"Story","parent":0,"components":{"Text":{"text":"Take the [link=sword]sword[/link]","rich":true},"Tooltip":{"items":"data/items.json","where":"id = {link}","text":"{item.name} {item.damage}"}}},
        \\{"id":8,"name":"Glossary","parent":0,"components":{"Text":{"text":"[link=iron]iron[/link]","rich":true},"Tooltip":{"text":"What {link} is"}}}
    , "");
}

test "project.ui_validate: a tooltip that never comes, or has nothing to say, says why" {
    try expectSaid(
        \\{"id":1,"name":"Mute","parent":0,"components":{"Button":{"label":"Mute"},"Tooltip":{}}},
        \\{"id":2,"name":"Both","parent":0,"components":{"Button":{"label":"Both"},"Tooltip":{"text":"Words","template":"Card"}}},
        \\{"id":3,"name":"Card","parent":0,"components":{"Panel":{}}},
        \\{"id":4,"name":"Lost","parent":0,"components":{"Button":{"label":"Lost"},"Tooltip":{"template":"Crad"}}},
        \\{"id":5,"name":"Nothing","parent":0,"components":{"Tooltip":{"text":"Words"}}},
        \\{"id":6,"name":"Styled","parent":0,"components":{"Button":{"label":"Styled"},"Tooltip":{"text":"Words","style":"parchment"}}}
    ,
        \\Card is what Both says of itself, and it is on the screen too: set its visible to false
        \\Lost shows the panel "Crad", and no Panel on this screen is called that
        \\Mute has a Tooltip with nothing to say: give it text, or the name of a panel as its template
        \\Both has a Tooltip with text and a template: the panel is what it shows, and the text is never seen
        \\Nothing has a Tooltip and is no widget, so nobody can point at it
        \\Styled has a Tooltip of style "parchment", which the theme does not have, so it takes none (project.json theme.styles)
    );
    try expectSaidOn("{\"captures_input\":false,\"pauses_world\":false}",
        \\{"id":1,"name":"Health","parent":0,"components":{"Text":{"text":"Health"},"Tooltip":{"text":"What is left"}}}
    ,
        \\Health has a Tooltip that never comes: its screen takes no input (interactive is none and captures_input is off); interactive: pointer lets it be pointed at
    );
    try expectSaidOn("{\"captures_input\":false,\"pauses_world\":false,\"interactive\":\"pointer\"}",
        \\{"id":1,"name":"Health","parent":0,"components":{"Text":{"text":"Health"},"Tooltip":{"text":"What is left"}}}
    , "");
}

test "project.ui_validate: a tooltip that asks for a row or a value nobody has says so" {
    try expectSaid(
        \\{"id":1,"name":"Alone","parent":0,"components":{"Button":{"label":"Alone"},"Tooltip":{"text":"{item.name} {other.name} {link}"}}},
        \\{"id":2,"name":"Bag","parent":0,"components":{"List":{"items":"data/items.json"},"Tooltip":{"text":"{item.colour} {other.weight}","compare":"data/worn.json","compare_where":"place = {item.plcae}","style":"tip_{item.rarity}"}}},
        \\{"id":3,"name":"Row","parent":2,"components":{"Text":{"text":"{item.name}"}}},
        \\{"id":4,"name":"Halves","parent":0,"components":{"Button":{"label":"Halves"},"Tooltip":{"text":"Words","where":"id = 3","compare_title":"Worn"}}},
        \\{"id":5,"name":"Vague","parent":0,"components":{"Button":{"label":"Vague"},"Tooltip":{"text":"{item.name}","items":"data/items.json","where":"sword"}}},
        \\{"id":6,"name":"Astray","parent":0,"components":{"Button":{"label":"Astray"},"Tooltip":{"text":"{item.name}","items":"data/itmes.json"}}}
    ,
        \\Bag asks for "place" of a row, and no row of data/worn.json has one (they have: slot, name, damage)
        \\Bag asks for "plcae" of a row, and no row of data/items.json has one (they have: id, name, slot, damage, rarity)
        \\Halves says where but not items: where picks a row of that table, and with none it is about the row its widget is in
        \\Halves says how to compare but not with what: compare is the table to look in
        \\Vague looks for a row where "sword": a value of the row, a comparison and what it is held against, like id = {item.id}
        \\Astray lists "data/itmes.json", and data/itmes.json is not in the project
        \\Alone shows {item.name}, and only what is under a List has an item
        \\Alone shows {other.name}, and its Tooltip compares with nothing: compare is the table to look in
        \\Alone shows {link}, and only the links of a Text that is rich have one
        \\Bag asks for "colour" of a row, and no row of data/items.json has one (they have: id, name, slot, damage, rarity)
        \\Bag asks for "weight" of a row, and no row of data/worn.json has one (they have: slot, name, damage)
        \\Bag names style "tip_{item.rarity}", and the theme has no "tip_rare", which row 1 of data/items.json names, nor what 1 other row names (project.json theme.styles)
    );
}

test "project.ui_validate: a screen that begins nowhere says so" {
    const widgets =
        \\{"id":1,"name":"Find","parent":0,"components":{"TextField":{"placeholder":"Find a thing"}}},
        \\{"id":2,"name":"Foot","parent":0,"components":{"Panel":{}}},
        \\{"id":3,"name":"Buy","parent":2,"components":{"Button":{"label":"Buy"}}},
        \\{"id":4,"name":"Title","parent":0,"components":{"Text":{"text":"Shop"}}}
    ;
    try expectSaidOn("{\"focus\":\"Foot\"}", widgets, "");
    try expectSaidOn("{\"focus\":\"Find\"}", widgets, "");
    try expectSaidOn("{\"focus\":\"Goods\"}", widgets, "Root begins on \"Goods\", and no widget of it is called that");
    try expectSaidOn("{\"focus\":\"Title\"}", widgets, "Root begins on \"Title\", and the focus stops at nothing there");
}
