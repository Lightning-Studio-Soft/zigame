//! What `zigame check` says about movements (`ui_validate_motions.zig`), word for word.
const std = @import("std");
const kit_mod = @import("../ops/screen_test_kit.zig");
const Session = @import("../ops/ops.zig").Session;

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;

const scene = kit_mod.gameScene("\"Screens\":{\"screens\":[]},\"Levels\":{\"levels\":[{\"name\":\"One\",\"scene\":\"scenes/main.json\"}]},\"Variables\":{\"vars\":[{\"name\":\"gold\"},{\"name\":\"health\"}]}");

/// What `check` says about `ui/page.json` of these widgets, a line each, in order.
fn said(screen: []const u8, widgets: []const u8) ![]u8 {
    const text = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\":1,\"entities\":[{{\"id\":0,\"name\":\"Root\",\"components\":{{\"Screen\":{s}}}}},{s}]}}", .{ screen, widgets });
    defer allocator.free(text);
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = scene },
        .{ .path = "ui/page.json", .text = text },
        .{ .path = "data/bag.json", .text = "{\"rows\":[{\"id\":1,\"name\":\"Rope\",\"count\":2}]}" },
        .{ .path = "strings.json", .text = "{\"owned\":\"{gold} gold\"}" },
    });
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

fn expectSaid(screen: []const u8, widgets: []const u8, expected: []const u8) !void {
    const text = try said(screen, widgets);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, text, "\n"));
}

test "project.ui_validate: movements that are seen say nothing" {
    try expectSaid("{}",
        \\{"id":1,"name":"Card","parent":0,"components":{"Panel":{},"Motion":{"moves":[{"kind":"slide","by":[0,60]},{"on":"hide"},{"each":0.05},{"on":"change","of":"{gold}","kind":"pulse"}]}}},
        \\{"id":2,"name":"Gold","parent":1,"components":{"Text":{"text":"{gold:,}"},"Motion":{"moves":[{"on":"change","kind":"count"},{"on":"rise","kind":"pulse","amount":1.3}]}}},
        \\{"id":3,"name":"Life","parent":1,"components":{"Bar":{"source":"{health}","max":100,"safe_area":false},"Motion":{"moves":[{"on":"fall","kind":"shake"},{"kind":"count"},{"on":"always","kind":"blink","when":"{health} < 25"}]}}},
        \\{"id":4,"name":"Play","parent":1,"components":{"Button":{"label":"Play"},"Motion":{"moves":[{"on":"hover","kind":"grow","amount":1.1,"seconds":0},{"on":"focus","kind":"grow"},{"on":"press","kind":"grow","amount":0.9}]}}},
        \\{"id":8,"name":"Owned","parent":1,"components":{"Text":{"text":"@owned"},"Motion":{"moves":[{"on":"change","kind":"count"}]}}},
        \\{"id":5,"name":"Goods","parent":0,"components":{"List":{"items":"data/bag.json"},"Motion":{"moves":[{"each":0.03},{"on":"hide"}]}}},
        \\{"id":6,"name":"Row","parent":5,"components":{"Panel":{},"Motion":{"moves":[{"on":"change","kind":"blink"},{"on":"hover","kind":"grow"},{"on":"focus","kind":"grow"}]}}},
        \\{"id":7,"name":"Many","parent":6,"components":{"Text":{"text":"{item.count}"},"Motion":{"moves":[{"on":"change","kind":"count"},{"on":"fall","of":"{item.count}","kind":"shake"}]}}},
        \\{"id":9,"name":"Doll","parent":0,"components":{"ModelView":{"model":"cube","turnable":true},"Motion":{"moves":[{"on":"focus","kind":"grow"},{"on":"press","kind":"grow"}]}}}
    , "");
}

test "project.ui_validate: movements nothing begins" {
    try expectSaid("{\"captures_input\":false}",
        \\{"id":1,"name":"Nowhere","components":{"Transform":{},"Motion":{"moves":[{}]}}},
        \\{"id":2,"name":"Idle","parent":0,"components":{"Panel":{},"Motion":{}}},
        \\{"id":3,"name":"Card","parent":0,"components":{"Panel":{},"Motion":{"moves":[{"on":"rise","kind":"pulse"},{"on":"fall","of":"health","kind":"shake"},{"on":"focus","kind":"grow"},{"on":"press","kind":"grow"},{"on":"hover","kind":"grow"}]}}},
        \\{"id":4,"name":"Goods","parent":0,"components":{"List":{"items":"data/bag.json"}}},
        \\{"id":5,"name":"Row","parent":4,"components":{"Panel":{},"Motion":{"moves":[{"on":"hide"}]}}},
        \\{"id":6,"name":"Typo","parent":0,"components":{"Text":{"text":"{gold}"},"Motion":{"moves":[{"on":"rise","of":"{glod}","kind":"pulse"},{"kind":"blink","when":"{heath} < 2"}]}}},
        \\{"id":7,"name":"Prize","parent":0,"components":{"ModelView":{"model":"cube"},"Motion":{"moves":[{"on":"focus","kind":"grow"}]}}}
    ,
        \\Nowhere has a Motion and is no widget, so there is nothing to move: put it beside the Panel, Text or Button that moves
        \\Idle has a Motion with no "moves", so it stands still
        \\Card moves on "rise", and a Panel shows nothing that changes: say what to watch, like "of": "{health}"
        \\Card watches "health", which never changes: a name goes in braces, "of": "{health}"
        \\Card moves on "focus", and a Panel is never come to with the keys: put it on the Button itself
        \\Card moves on "press", and a Panel is never pressed: put it on the Button itself
        \\Card moves on "hover", and its screen takes no input, so nothing on it is pointed at
        \\Row has an "on": "hide" and is in a list's row, and a row is gone at once: put it on the List, for when that goes
        \\Typo shows {glod}, and no scene or script has a variable called that, so it stays as written
        \\Typo shows {heath}, and no scene or script has a variable called that, so it stays as written
        \\Prize moves on "focus", and a ModelView is never come to with the keys: put it on the Button itself
    );
}

test "project.ui_validate: movements nobody sees, and numbers with nowhere to run" {
    try expectSaid("{}",
        \\{"id":1,"name":"Card","parent":0,"components":{"Panel":{},"Motion":{"moves":[{"seconds":0},{"kind":"slide","amount":40},{"kind":"grow","by":[0,20]},{"on":"change","of":"{gold}","kind":"count"}]}}},
        \\{"id":2,"name":"Title","parent":1,"components":{"Text":{"text":"The bag"},"Motion":{"moves":[{"kind":"count"},{"each":0.1}]}}},
        \\{"id":3,"name":"Gold","parent":1,"components":{"Text":{"text":"{gold}"},"Motion":{"moves":[{"on":"always","kind":"count"},{"on":"change","kind":"count","each":0.1}]}}}
    ,
        \\Card has a fade that takes 0 seconds, so nobody sees it: "seconds": 0.25
        \\Card has a slide with an "amount", and how far it goes is "by": [right, down], in pixels
        \\Card has a grow with a "by", which is for slide and shake: how much is "amount"
        \\Card counts, and a Panel has no number that runs: that is for a Text, a Button or a Bar
        \\Title counts, and there is no number in "The bag": the name of one goes in braces, like {gold}
        \\Title moves what is in it ("each"), and there is nothing in a Text: "each" is for a List or a Panel
        \\Gold counts on "always", and a number runs when it is shown and when it changes: "on": "change"
        \\Gold counts with "each", and the numbers of what is in it are not its own: put a Motion on each Text that counts
    );
}
