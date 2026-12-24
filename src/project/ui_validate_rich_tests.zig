//! What `zigame check` says of the marks in a rich text (`ui_validate_rich.zig`), word
//! for word.
const std = @import("std");
const kit_mod = @import("../ops/screen_test_kit.zig");
const Session = @import("../ops/ops.zig").Session;

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;

const project_json =
    \\{"name":"Marks","theme":{"styles":{"epic":{"color":"#a335ee"},"key":{"fill":"surface"}}}}
;

/// What `check` says about one screen of these widgets, a line each, in order.
fn expectSaid(widgets: []const u8, expected: []const u8) !void {
    const text = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\":1,\"entities\":[{{\"id\":0,\"name\":\"Root\",\"components\":{{\"Screen\":{{}}}}}},{s}]}}", .{widgets});
    defer allocator.free(text);
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[]},\"Variables\":{\"vars\":[{\"name\":\"gold\",\"number\":3}]}") },
        .{ .path = "art/coin.png", .text = "a picture" },
        .{ .path = "data/gear.json", .text = "[{\"name\":\"Bow\",\"icon\":\"art/coin.png\",\"rare\":\"epic\"},{\"name\":\"Axe\",\"icon\":\"art/axe.png\",\"rare\":\"rare\"}]" },
        .{ .path = "ui/page.json", .text = text },
        .{ .path = "strings.json", .text = "{\"tip\":\"Press [b]E\"}" },
        .{ .path = "project.json", .text = project_json },
    });
    defer kit.deinit();
    const result = try kit.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    for (result.diagnostics) |diagnostic| {
        if (!std.mem.eql(u8, diagnostic.path orelse "", "ui/page.json")) continue;
        try out.print(allocator, "{s}\n", .{diagnostic.message});
    }
    try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, out.items, "\n"));
}

test "project.ui_validate_rich: marks that are right say nothing" {
    try expectSaid(
        \\{"id":1,"name":"Loot","parent":0,"components":{"Text":{"rich":true,"text":"You have [b]{gold}[/b] [icon=art/coin.png] and [link=quest:12][color=danger]a quest[/][/link], [size=40]big[/size] [color=#ff8800]warm[/] [[J]"}}},
        \\{"id":2,"name":"Words","parent":0,"components":{"Text":{"text":"[Sword] of [nothing"}}}
    , "");
}

test "project.ui_validate_rich: a mark there is none of, one left open and one closed twice are told" {
    try expectSaid(
        \\{"id":1,"name":"Key","parent":0,"components":{"Text":{"rich":true,"text":"Press [J] to open"}}},
        \\{"id":2,"name":"Open","parent":0,"components":{"Text":{"rich":true,"text":"[b]loud"}}},
        \\{"id":3,"name":"Twice","parent":0,"components":{"Text":{"rich":true,"text":"loud[/b]"}}},
        \\{"id":4,"name":"Size","parent":0,"components":{"Text":{"rich":true,"text":"[size=huge]loud[/size]"}}}
    ,
        \\Key says [J], which is no mark, so it is shown as it is written: b, color, size, font, style, icon and link are ([[ writes one [)
        \\Open opens [b] and never closes it
        \\Twice closes [/b], and nothing there is open
        \\Size says [size=huge], and a size is a number of pixels, up to 512
    );
}

test "project.ui_validate_rich: a line of the strings table is read by its key" {
    try expectSaid(
        \\{"id":1,"name":"Tip","parent":0,"components":{"Text":{"rich":true,"text":"@tip"}}}
    , "Tip opens [b] and never closes it");
}

test "project.ui_validate_rich: what the rows of a file bring is looked at too" {
    try expectSaid(
        \\{"id":1,"name":"Gear","parent":0,"components":{"List":{"items":"data/gear.json"}}},
        \\{"id":2,"name":"Row","parent":1,"components":{"Text":{"rich":true,"text":"[icon={item.icon}] [style={item.rare}]{item.name}[/style]"}}}
    ,
        \\Row shows "{item.icon}", and "art/axe.png" in row 2 of data/gear.json is not in the project
        \\Row names style "{item.rare}", and the theme has no "rare", which row 2 of data/gear.json names (project.json theme.styles)
    );
}

test "project.ui_validate_rich: a picture, a style and a colour that are not there are told once" {
    try expectSaid(
        \\{"id":1,"name":"Loot","parent":0,"components":{"Text":{"rich":true,"text":"[icon=art/gem.png] [icon=art/gem.png] [style=epik]x[/] [color=purple]y[/]"}}}
    ,
        \\Loot shows "art/gem.png", which is not in the project
        \\Loot names style "epik", and the theme has none called that (project.json theme.styles)
        \\Loot asks for the colour "purple", and there is none: text, accent, danger, muted, focus, surface, background or #rrggbb
    );
}
