//! What `zigame check` says about sliders, tick boxes, tabs and drop-downs
//! (`ui_validate_values.zig`), word for word.
const std = @import("std");
const kit_mod = @import("../ops/screen_test_kit.zig");
const Session = @import("../ops/ops.zig").Session;

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;

const scene = kit_mod.gameScene(
    "\"Screens\":{\"screens\":[]},\"Health\":{\"current\":5},\"CharacterBody\":{},\"Light\":{}," ++
        "\"Variables\":{\"vars\":[{\"name\":\"gold\",\"number\":3},{\"name\":\"title\",\"kind\":\"text\"},{\"name\":\"ready\",\"kind\":\"flag\"}]}",
);

/// What `check` says about one screen of these widgets, a line each, in order.
fn said(widgets: []const u8) ![]u8 {
    const text = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\":1,\"entities\":[{{\"id\":0,\"name\":\"Root\",\"components\":{{\"Screen\":{{}}}}}},{s}]}}", .{widgets});
    defer allocator.free(text);
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = scene },
        .{ .path = "data/heroes.json", .text = "[{\"id\":\"ada\",\"name\":\"Ada\"}]" },
        .{ .path = "art/bag.png", .text = "a picture" },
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
    const text = try said(widgets);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, text, "\n"));
}

test "project.ui_validate: widgets bound to what takes them say nothing" {
    try expectSaid(
        \\{"id":1,"name":"Gold","parent":0,"components":{"Slider":{"bind":"gold","max":10,"step":1}}},
        \\{"id":2,"name":"Music","parent":0,"components":{"Slider":{"bind":"setting.volume.music"}}},
        \\{"id":3,"name":"Full","parent":0,"components":{"Toggle":{"bind":"setting.fullscreen"}}},
        \\{"id":13,"name":"Still","parent":0,"components":{"Toggle":{"bind":"setting.still"}}},
        \\{"id":4,"name":"Ready","parent":0,"components":{"Toggle":{"bind":"ready"}}},
        \\{"id":5,"name":"Life","parent":0,"components":{"Slider":{"bind":"Game/Health.current","max":100}}},
        \\{"id":6,"name":"One","parent":0,"components":{"Toggle":{"kind":"radio","bind":"gold","value":"1"}}},
        \\{"id":7,"name":"Two","parent":0,"components":{"Toggle":{"kind":"radio","bind":"gold","value":"2"}}},
        \\{"id":8,"name":"Pages","parent":0,"components":{"Tabs":{"bind":"screen.page","value":"bag","tabs":[{"label":"Bag","value":"bag","icon":"art/bag.png"},{"label":"Map","value":"map","when":"{gold} > 2"}]}}},
        \\{"id":9,"name":"Page","parent":0,"components":{"Panel":{},"ShowWhen":{"when":"{screen.page} = bag; {Pages.value} = bag; {Ready.on}"}}},
        \\{"id":10,"name":"Hero","parent":0,"components":{"Dropdown":{"items":"data/heroes.json","bind":"title"}}},
        \\{"id":11,"name":"Said","parent":0,"components":{"Text":{"text":"{Gold.value} {Hero.label} {Pages.label} {screen.page}"}}},
        \\{"id":12,"name":"Level","parent":0,"components":{"Bar":{"source":"{Gold.value}","max":10}}}
    , "");
}

test "project.ui_validate: a widget bound to nothing, or to what cannot be changed, says so" {
    try expectSaid(
        \\{"id":1,"name":"Typo","parent":0,"components":{"Slider":{"bind":"glod"}}},
        \\{"id":2,"name":"Braces","parent":0,"components":{"Slider":{"bind":"{gold}"}}},
        \\{"id":3,"name":"Level","parent":0,"components":{"Slider":{"bind":"level.number"}}},
        \\{"id":4,"name":"Bright","parent":0,"components":{"Slider":{"bind":"setting.brightness"}}},
        \\{"id":5,"name":"Bus","parent":0,"components":{"Slider":{"bind":"setting.volume.drums"}}},
        \\{"id":6,"name":"Other","parent":0,"components":{"Slider":{"bind":"Typo.value"}}},
        \\{"id":7,"name":"Who","parent":0,"components":{"Slider":{"bind":"Player/Health.current"}}},
        \\{"id":8,"name":"Field","parent":0,"components":{"Slider":{"bind":"Game/Health.curent"}}},
        \\{"id":9,"name":"Row","parent":0,"components":{"Slider":{"bind":"item.count"}}}
    ,
        \\Typo is bound to "glod", and no scene or script has a variable called that, so it changes nothing
        \\Braces is bound to "{gold}": bind is the name alone, gold
        \\Level is bound to "level.number", which can be shown and not changed
        \\Bright is bound to "setting.brightness", and the player's options are setting.fullscreen, setting.render_scale, setting.frame_rate, setting.still, setting.language and setting.volume.<bus>
        \\Bus changes the volume of "drums", a bus this project does not have (master, sfx, music, ui, voice, or one in project.json audio.buses)
        \\Other is bound to "Typo.value", which is another widget's own: bind both to one name of the screen, like screen.typo
        \\Who is bound to "Player/Health.current", and nothing in the open scene is called "Player"
        \\Field is bound to "Game/Health.curent", and Health has no field "curent"
        \\Row is bound to "item.count", and only what is under a List has an item
    );
}

test "project.ui_validate: how large the scene is drawn and its frame rate are the player's options too" {
    try expectSaid(
        \\{"id":1,"name":"Fine","parent":0,"components":{"Slider":{"bind":"setting.render_scale"}}},
        \\{"id":2,"name":"Rate","parent":0,"components":{"Dropdown":{"bind":"setting.frame_rate","options":[{"label":"Off","value":"0"},{"label":"60","value":"60"}]}}}
    , "");
    try expectSaid(
        \\{"id":2,"name":"Rate","parent":0,"components":{"Dropdown":{"bind":"setting.frame_rate","options":[{"label":"60","value":"60"},{"label":"Off","value":"off"}]}}}
    , "Rate offers the frame rate \"off\": it is 0 for none, or 15 to 500");
}

test "project.ui_validate: a widget that gives what nobody takes says what would be right" {
    try expectSaid(
        \\{"id":1,"name":"Words","parent":0,"components":{"Slider":{"bind":"title"}}},
        \\{"id":2,"name":"Yes","parent":0,"components":{"Slider":{"bind":"ready"}}},
        \\{"id":3,"name":"Still","parent":0,"components":{"Slider":{"min":2,"max":2}}},
        \\{"id":4,"name":"Life","parent":0,"components":{"Toggle":{"bind":"Game/Health.current"}}},
        \\{"id":5,"name":"Gold","parent":0,"components":{"Dropdown":{"bind":"gold","options":[{"label":"One","value":"1"},{"label":"Lots"}]}}},
        \\{"id":6,"name":"Kind","parent":0,"components":{"Dropdown":{"bind":"Game/Light.kind","options":[{"label":"Sun","value":"directional"},{"label":"Moon"}]}}}
    ,
        \\Words is bound to "title", which is a text, and a slider gives a number
        \\Yes is bound to "ready", which is yes or no, and a slider gives a number
        \\Still has min == max, so its knob has nowhere to go
        \\Life is bound to "Game/Health.current", which is a number, and a tick box gives true or false: a Dropdown or two radio buttons give the numbers
        \\Gold gives "Lots" to "gold", which is a number
        \\Kind gives "Moon" to "Game/Light.kind", which is one of directional, point, spot
    );
}

test "project.ui_validate: tabs, radio buttons and drop-downs with nothing in them, or the same twice" {
    try expectSaid(
        \\{"id":1,"name":"Alone","parent":0,"components":{"Toggle":{"kind":"radio","label":"Alone"}}},
        \\{"id":2,"name":"Side","parent":0,"components":{"Panel":{}}},
        \\{"id":3,"name":"First","parent":2,"components":{"Toggle":{"kind":"radio","label":"Same"}}},
        \\{"id":4,"name":"Second","parent":2,"components":{"Toggle":{"kind":"radio","label":"Same"}}},
        \\{"id":5,"name":"Third","parent":2,"components":{"Toggle":{"kind":"radio"}}},
        \\{"id":6,"name":"Empty","parent":0,"components":{"Tabs":{}}},
        \\{"id":7,"name":"Pages","parent":0,"components":{"Tabs":{"value":"shop","tabs":[{"label":"Bag","icon":"art/none.png"},{"label":"Bag"},{"label":"Map","when":"gold > 2"}]}}},
        \\{"id":8,"name":"Nothing","parent":0,"components":{"Dropdown":{}}},
        \\{"id":9,"name":"Both","parent":0,"components":{"Dropdown":{"items":"data/heroes.json","item_label":"{item.title}","options":[{"label":"One"}]}}},
        \\{"id":10,"name":"Begins","parent":0,"components":{"Dropdown":{"value":"three","options":[{"label":"One"},{"label":"Two"}]}}}
    ,
        \\Alone is a radio button alone, which nobody can turn off again: kind tick or switch is for yes and no (radio buttons go together by one bind, or by standing in one panel)
        \\Second stands for "Same" and so does First, so both are on at once: give each a value of its own
        \\Third is a radio button with no label and no value, so it stands for nothing and is never on
        \\Empty has no tabs, so nothing of it is seen: tabs takes rows of label and value
        \\Pages shows "art/none.png", which is not in the project
        \\Pages asks about the word "gold", which is always the same: {gold} is the value called that
        \\two of what Pages has to choose from stand for "Bag": give each a value of its own
        \\Pages begins with "shop", which none of its tabs stands for
        \\Nothing has nothing to choose from: give it options (rows of label and value), or items (a table)
        \\Both has items and options: the table is what it shows, and its options are never seen
        \\Both asks for "title" of a row, and no row of data/heroes.json has one (they have: id, name)
        \\Begins begins with "three", which none of its options stands for
    );
}

test "project.ui_validate: a name of the screen, a widget's own and a style are asked for too" {
    try expectSaid(
        \\{"id":1,"name":"Volume","parent":0,"components":{"Slider":{"style":"silver"}}},
        \\{"id":2,"name":"Tick","parent":0,"components":{"Toggle":{"label":"@no.such.line"}}},
        \\{"id":3,"name":"Said","parent":0,"components":{"Text":{"text":"{screen.page} {Volume.on} {Tick.label}"}}}
    ,
        \\Tick shows "@no.such.line", and strings.json has no "no.such.line"
        \\Said shows {screen.page}, and no slider, tick box, tabs, drop-down or 3D model of this screen is bound to screen.page
        \\Said shows {Volume.on}, and that widget says value
        \\Said shows {Tick.label}, and that widget says value and on
        \\Volume names style "silver", and the theme has neither that nor "silver_knob", so it takes none (project.json theme.styles)
    );
}
