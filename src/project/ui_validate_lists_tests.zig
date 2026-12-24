//! What `zigame check` says about a list in which nobody can choose, and about one that
//! stands in another list's row (`ui_validate_lists.zig`), word for word.
const std = @import("std");
const kit_mod = @import("../ops/screen_test_kit.zig");
const Session = @import("../ops/ops.zig").Session;

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;

const scene = kit_mod.gameScene("\"Screens\":{\"screens\":[{\"name\":\"hud\",\"path\":\"ui/hud.json\"}]},\"Variables\":{\"vars\":[{\"name\":\"gold\",\"number\":3}]}");
const party =
    \\[{"id":"ann","name":"Ann","health":40},{"id":"ben","name":"Ben","health":12}]
;
const buffs =
    \\[{"who":"ann","name":"Haste","left":12},{"who":"ben","name":"Thorns","left":3}]
;
/// People in a list, and in the row of each a list of what works on them.
const members =
    \\{"id":1,"name":"Party","parent":0,"components":{"List":{"items":"data/party.json","select":"one"}}},
    \\{"id":2,"name":"Member","parent":1,"components":{"Panel":{"layout":"column","height_mode":"fit"}}},
    \\{"id":3,"name":"Who","parent":2,"components":{"Text":{"text":"{item.name}"}}},
;

/// What `check` says about `ui/hud.json` of these widgets, a line each, in order.
fn expectSaid(widgets: []const u8, expected: []const u8) !void {
    const text = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\":1,\"entities\":[{{\"id\":0,\"name\":\"Root\",\"components\":{{\"Screen\":{{}}}}}},{s}]}}", .{widgets});
    defer allocator.free(text);
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = scene },
        .{ .path = "data/party.json", .text = party },
        .{ .path = "data/buffs.json", .text = buffs },
        .{ .path = "ui/hud.json", .text = text },
    });
    defer kit.deinit();
    const result = try kit.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    for (result.diagnostics) |diagnostic| {
        if (std.mem.eql(u8, diagnostic.path orelse "", "ui/hud.json")) try out.print(allocator, "{s}\n", .{diagnostic.message});
    }
    try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, out.items, "\n"));
}

test "project.ui_validate: a list in a list's row goes by its own table on the left and by the row it is in on the right" {
    // One in a tooltip's panel is about the row that is.
    try expectSaid(members ++
        \\{"id":4,"name":"Buffs","parent":2,"components":{"List":{"items":"data/buffs.json","layout":"grid","filter":"who = {item.id}; left > 0","sort":"-left","empty_text":"{item.name} is on their own"}}},
        \\{"id":5,"name":"Buff","parent":4,"components":{"Text":{"text":"{item.name} {item.left}"}}},
        \\{"id":6,"name":"Done","parent":5,"components":{"Toggle":{"enabled":false}}},
        \\{"id":7,"name":"Goods","parent":0,"components":{"List":{"items":"data/party.json"},"Tooltip":{"template":"Card"}}},
        \\{"id":8,"name":"One","parent":7,"components":{"Text":{"text":"{item.name}"}}},
        \\{"id":9,"name":"Card","parent":0,"components":{"Panel":{"visible":false}}},
        \\{"id":10,"name":"Works","parent":9,"components":{"List":{"items":"data/buffs.json","filter":"who = {item.id}"}}},
        \\{"id":11,"name":"Work","parent":10,"components":{"Text":{"text":"{item.name}"}}}
    , "");
    // Whichever of the two the file has first.
    try expectSaid(
        \\{"id":4,"name":"Buffs","parent":2,"components":{"List":{"items":"data/buffs.json","filter":"who = {item.id}"}}},
        \\{"id":5,"name":"Buff","parent":4,"components":{"Text":{"text":"{item.name} {item.left}"}}},
    ++ "\n" ++ members ++
        \\{"id":6,"name":"Title","parent":0,"components":{"Text":{"text":"The party"}}}
    , "");
    try expectSaid(members ++
        \\{"id":4,"name":"Buffs","parent":2,"components":{"List":{"items":"data/buffs.json","filter":"id = {item.who}"}}},
        \\{"id":5,"name":"Buff","parent":4,"components":{"Text":{"text":"{item.health}"}}},
        \\{"id":6,"name":"Plain","parent":0,"components":{"List":{"items":"data/buffs.json","filter":"who = {item.id}"}}},
        \\{"id":7,"name":"One","parent":6,"components":{"Text":{"text":"{item.name}"}}}
    ,
        \\Buffs asks for "id" of a row, and no row of data/buffs.json has one (they have: who, name, left)
        \\Buffs asks for "who" of a row, and no row of data/party.json has one (they have: id, name, health)
        \\Plain shows {item.id}, and only what is under a List has an item
        \\Buff asks for "health" of a row, and no row of data/buffs.json has one (they have: who, name, left)
    );
}

test "project.ui_validate: what is pressed in a list in a list's row never is, and the check says where it goes instead" {
    try expectSaid(members ++
        \\{"id":4,"name":"Buffs","parent":2,"components":{"List":{"items":"data/buffs.json","filter":"who = {item.id}"}}},
        \\{"id":5,"name":"Buff","parent":4,"components":{"Panel":{}}},
        \\{"id":6,"name":"Drop","parent":5,"components":{"Button":{"label":"x"}}}
    ,
        \\Drop can never be pressed, chosen or dragged: Buffs is a list in a row of Party, which is only looked at. Put it in the row itself, beside that list (or "enabled": false on one that only shows something)
    );
    try expectSaid(members ++
        \\{"id":4,"name":"Buffs","parent":2,"components":{"List":{"items":"data/buffs.json","select":"one","filter":"who = {item.id}"}}},
        \\{"id":5,"name":"Buff","parent":4,"components":{"Text":{"text":"{item.name}"}}}
    ,
        \\Buffs can never be pressed, chosen or dragged: Buffs is a list in a row of Party, which is only looked at. Put it in the row itself, beside that list (or "enabled": false on one that only shows something)
    );
}

test "project.ui_validate: a list in a list's row says nothing of itself, and nothing there scrolls" {
    try expectSaid(members ++
        \\{"id":4,"name":"Buffs","parent":2,"components":{"List":{"items":"data/buffs.json","filter":"who = {item.id}"}}},
        \\{"id":5,"name":"Buff","parent":4,"components":{"Text":{"text":"{item.name}"}}},
        \\{"id":6,"name":"Total","parent":0,"components":{"Text":{"text":"{Buffs.count}"}}},
        \\{"id":7,"name":"Notes","parent":2,"components":{"Panel":{"scroll":"vertical","height_mode":"pixels"}}}
    ,
        \\Notes scrolls in a list's row, and the one of every row would scroll with it: leave scroll out, and let the row be as tall as what is in it (height_mode fit)
        \\Total shows {Buffs.count}, and Buffs is in a row of Party: there is one for every row, and it says nothing of itself
    );
}

test "project.ui_validate: a list in a row of a list in a row is named, since none of its rows is drawn" {
    try expectSaid(members ++
        \\{"id":4,"name":"Buffs","parent":2,"components":{"List":{"items":"data/buffs.json","filter":"who = {item.id}"}}},
        \\{"id":5,"name":"Buff","parent":4,"components":{"Panel":{}}},
        \\{"id":6,"name":"Again","parent":5,"components":{"List":{"items":"data/buffs.json","filter":"who = {item.who}"}}},
        \\{"id":7,"name":"One","parent":6,"components":{"Text":{"text":"{item.name}"}}}
    ,
        \\Again is in a row of Buffs, which is in a list's row itself, so none of its rows is drawn: one list in a row is as deep as it goes
    );
}

test "project.ui_validate: a list that does something when a row is chosen, and where nobody can choose one" {
    const row =
        \\{"id":2,"name":"One","parent":1,"components":{"Text":{"text":"{item.name}"}}}
    ;
    const says = "Party does something on select, and nobody can choose a row of it: \"select\": \"one\", or \"on\": \"activate\" for what a press does at once";
    for ([_]struct { select: []const u8, on: []const u8, expected: []const u8 }{
        .{ .select = "", .on = "select", .expected = says },
        .{ .select = "\"select\":\"none\",", .on = "select", .expected = says },
        .{ .select = "\"select\":\"one\",", .on = "select", .expected = "" },
        .{ .select = "\"select\":\"focused\",", .on = "select", .expected = "" },
        .{ .select = "", .on = "activate", .expected = "" },
    }) |case| {
        const widgets = try std.fmt.allocPrint(allocator, "{{\"id\":1,\"name\":\"Party\",\"parent\":0,\"components\":{{\"List\":{{\"items\":\"data/party.json\",{s}\"reactions\":[{{\"on\":\"{s}\",\"do\":\"set_variable\",\"target\":\"gold\",\"value\":\"{{item.health}}\"}}]}}}}}},{s}", .{ case.select, case.on, row });
        defer allocator.free(widgets);
        try expectSaid(widgets, case.expected);
    }
}
