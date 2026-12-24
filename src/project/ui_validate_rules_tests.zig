//! What `zigame check` says about lists, conditions and names (`ui_validate_rules.zig`),
//! word for word: the words are what a person or an agent goes by.
const std = @import("std");
const components = @import("../components/mod.zig");
const kit_mod = @import("../ops/screen_test_kit.zig");
const Session = @import("../ops/ops.zig").Session;
const SpokenNames = @import("spoken_names.zig").SpokenNames;

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;

const gear =
    \\{"version":1,"weapons":[{"id":"sword","name":"Iron sword","price":120},{"id":"bow","name":"Bow","price":90,"range":30}],"armour":[]}
;
const spells =
    \\[{"name":"Fire","icon":"fire","rank":"title","shade":"#fff"},{"name":"Ice","icon":"ice","rank":"rare"},{"name":"Sleep"},{"name":"Wind","icon":"wind"},{"name":"Frost","icon":"ice","rank":"epic"}]
;
const scene = kit_mod.gameScene(
    "\"Screens\":{\"screens\":[]},\"Script\":{\"path\":\"scripts/game.lua\"},\"Health\":{\"current\":5},\"Variables\":{\"vars\":[{\"name\":\"gold\",\"number\":3}]}",
);
const script =
    \\function on_start(self) zigame.vars.set("combo", 0) end
;
const lines =
    \\{"bought":"It is yours","sure":"Melt {item.nmae} down?","melted":"{item.name} is gone"}
;

/// What `check` says about one screen of these widgets, a line each, in order.
fn said(widgets: []const u8) ![]u8 {
    const text = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\":1,\"entities\":[{{\"id\":0,\"name\":\"Root\",\"components\":{{\"Screen\":{{}}}}}},{s}]}}", .{widgets});
    defer allocator.free(text);
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = scene },
        .{ .path = "scripts/game.lua", .text = script },
        .{ .path = "data/gear.json", .text = gear },
        .{ .path = "data/broken.json", .text = "{\"weapons\":" },
        .{ .path = "data/spells.json", .text = spells },
        .{ .path = "art/fire.png", .text = "a picture" },
        .{ .path = "strings.json", .text = lines },
        .{ .path = "ui/shop.json", .text = text },
    });
    defer kit.deinit();
    const result = try kit.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (result.diagnostics) |diagnostic| {
        if (!std.mem.eql(u8, diagnostic.path orelse "", "ui/shop.json")) continue;
        try out.print(allocator, "{s}\n", .{diagnostic.message});
    }
    return out.toOwnedSlice(allocator);
}

fn expectSaid(widgets: []const u8, expected: []const u8) !void {
    const text = try said(widgets);
    defer allocator.free(text);
    try std.testing.expectEqualStrings(expected, std.mem.trimEnd(u8, text, "\n"));
}

test "project.ui_validate: a list, its row, its conditions and its names that are right say nothing" {
    try expectSaid(
        \\{"id":1,"name":"Goods","parent":0,"components":{"List":{"items":"data/gear.json#weapons","sort":"-price, name","filter":"name ~ {search_word}; price <= {gold}; range","reactions":[{"on":"activate","do":"set_variable","target":"gold","value":"{item.price}"}]}}},
        \\{"id":2,"name":"Row","parent":1,"components":{"Panel":{}}},
        \\{"id":3,"name":"What","parent":2,"components":{"Text":{"text":"{index}. {item.name} {item.price:,} gold {{{gold:k}"}}},
        \\{"id":4,"name":"Reach","parent":2,"components":{"Bar":{"source":"{item.range}","max":50,"safe_area":false},"ShowWhen":{"when":"{item.range} > 0; {Goods.selected.price} == 90"}}},
        \\{"id":5,"name":"More","parent":0,"components":{"Text":{"text":"{Goods.count} {Goods.selected.name} {combo} {Game/Health.current} {level.time:clock}"}}},
        \\{"id":6,"name":"Bag","parent":0,"components":{"List":{"items":"bag","filter":"weight < 5"}}},
        \\{"id":7,"name":"Thing","parent":6,"components":{"Text":{"text":"{item.whatever}"}}}
    , "Goods shows {search_word}, and no scene or script has a variable called that, so it stays as written");
}

test "project.ui_validate: the files a name is looked for in are read once a check, however many names there are" {
    var kit = try Kit.init(&.{
        .{ .path = "scripts/game.lua", .text = "-- it's one\nzigame.vars.set(\"combo\", 0) zigame.vars.set('best', 1)" },
        .{ .path = "scripts/deep/more.lua", .text = "zigame.vars.set(\"far\", 0)" },
        .{ .path = "prefabs/coin.json", .text = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Coin\"}]}" },
    });
    defer kit.deinit();
    var spoken = SpokenNames.init(allocator, &kit.session.project);
    defer spoken.deinit();
    for ([_][]const u8{ "combo", "best", "far", "Coin" }) |name| try std.testing.expect(try spoken.has(name));
    for ([_][]const u8{ "", "com", "combos", "zigame.vars.set" }) |name| try std.testing.expect(!try spoken.has(name));
    // What it has read it keeps: a check asks for hundreds of names, and reads no file twice.
    try kit.save("scripts/game.lua", "zigame.vars.set(\"other\", 0)");
    try std.testing.expect(try spoken.has("combo") and !try spoken.has("other"));
}

test "project.ui_validate: a list says which table, file or component it cannot read" {
    try expectSaid(
        \\{"id":1,"name":"None","parent":0,"components":{"List":{"layout":"table","columns":[{"title":"A","value":"a"}]}}},
        \\{"id":2,"name":"Gone","parent":0,"components":{"List":{"items":"data/shop.json","layout":"table","columns":[{"title":"A","value":"a"}]}}},
        \\{"id":3,"name":"Broken","parent":0,"components":{"List":{"items":"data/broken.json","layout":"table","columns":[{"title":"A","value":"a"}]}}},
        \\{"id":4,"name":"Member","parent":0,"components":{"List":{"items":"data/gear.json#potions","layout":"table","columns":[{"title":"A","value":"a"}]}}},
        \\{"id":5,"name":"Kind","parent":0,"components":{"List":{"items":"Player/Inventory.items","layout":"table","columns":[{"title":"A","value":"a"}]}}},
        \\{"id":6,"name":"Table","parent":0,"components":{"List":{"items":"Player/Variables.items","layout":"table","columns":[{"title":"A","value":"name"}]}}},
        \\{"id":7,"name":"Who","parent":0,"components":{"List":{"items":"Chest/Variables.vars","layout":"table","columns":[{"title":"A","value":"name"}]}}}
    ,
        \\None lists nothing: name a table in items (one a script sets with zigame.ui.set_items, data/shop.json, or Player/Inventory.items)
        \\Gone lists "data/shop.json", and data/shop.json is not in the project
        \\Broken lists "data/broken.json", which is not JSON
        \\Member lists "data/gear.json#potions", and data/gear.json has no "potions" in it
        \\Kind lists "Player/Inventory.items", and there is no component called "Inventory"
        \\Table lists "Player/Variables.items", and Variables has no table "items" (it has: vars)
        \\Who lists "Chest/Variables.vars", and nothing in the open scene is called "Chest"
    );
}

test "project.ui_validate: a list with no row, two rows or no columns, and a value its rows do not have" {
    try expectSaid(
        \\{"id":1,"name":"Bare","parent":0,"components":{"List":{"items":"bag"}}},
        \\{"id":2,"name":"Two","parent":0,"components":{"List":{"items":"bag"}}},
        \\{"id":3,"name":"First","parent":2,"components":{"Text":{"text":"a"}}},
        \\{"id":4,"name":"Second","parent":2,"components":{"Text":{"text":"b"}}},
        \\{"id":5,"name":"Table","parent":0,"components":{"List":{"items":"bag","layout":"table"}}},
        \\{"id":6,"name":"Goods","parent":0,"components":{"List":{"items":"data/gear.json#weapons","layout":"table","select":"one","sort":"-pirce","filter":"weight < 5","columns":[{"title":"Name","value":"nmae"},{"title":"Cost","value":"{item.cost:,} g"},{"title":"Empty"}],"reactions":[{"on":"select","do":"set_variable","target":"gold","value":"{item.key}"}]}}},
        \\{"id":7,"name":"Chosen","parent":0,"components":{"Text":{"text":"{Goods.selected.cost} {Goods.item.name} {item.name}"}}}
    ,
        \\Bare has nothing under it to draw a row with: its first child is the row, with {item.name} for the row's values
        \\Second is under Two, and only the first thing there, First, is drawn, once for every row: put both in one Panel
        \\Table is a table with no columns, so its rows show nothing
        \\Goods asks for "nmae" of a row, and no row of data/gear.json has one (they have: id, name, price, range)
        \\Goods asks for "cost" of a row, and no row of data/gear.json has one (they have: id, name, price, range)
        \\Goods: the column "Empty" has no value to show (price, or {item.price:,} gold)
        \\Goods asks for "pirce" of a row, and no row of data/gear.json has one (they have: id, name, price, range)
        \\Goods asks for "weight" of a row, and no row of data/gear.json has one (they have: id, name, price, range)
        \\Chosen asks for "cost" of a row, and no row of data/gear.json has one (they have: id, name, price, range)
        \\Chosen shows {Goods.item.name}, and a list says count, chosen, selected and selected.<value>
        \\Chosen shows {item.name}, and only what is under a List has an item
        \\Goods asks for "key" of a row, and no row of data/gear.json has one (they have: id, name, price, range)
    );
}

test "project.ui_validate: a list sorted by what a drop-down says is right, and by a value nobody has is named" {
    try expectSaid(
        \\{"id":1,"name":"Goods","parent":0,"components":{"List":{"items":"data/gear.json#weapons","sort":"{Order.value}"}}},
        \\{"id":2,"name":"What","parent":1,"components":{"Text":{"text":"{item.name}"}}},
        \\{"id":3,"name":"Order","parent":0,"components":{"Dropdown":{"options":[{"label":"As they came","value":"came"},{"label":"The dearest first","value":"-price"}],"value":"came"}}},
        \\{"id":4,"name":"More","parent":0,"components":{"List":{"items":"data/gear.json#weapons","sort":"{order_word}"}}},
        \\{"id":5,"name":"Which","parent":4,"components":{"Text":{"text":"{item.name}"}}}
    , "More shows {order_word}, and no scene or script has a variable called that, so it stays as written");
}

test "project.ui_validate: a condition that can never change, and a name or a format nobody has" {
    try expectSaid(
        \\{"id":1,"name":"Word","parent":0,"components":{"Text":{"text":"a"},"ShowWhen":{"when":"gold >= 5"}}},
        \\{"id":2,"name":"Both","parent":0,"components":{"Text":{"text":"b"},"ShowWhen":{"when":"{gold} > 1 and {gold} < 9"}}},
        \\{"id":3,"name":"Half","parent":0,"components":{"Text":{"text":"c"},"ShowWhen":{"when":"{gold} >="}}},
        \\{"id":4,"name":"Many","parent":0,"components":{"Text":{"text":"d"},"ShowWhen":{"when":"{gold}>1;{gold}>2;{gold}>3;{gold}>4;{gold}>5;{gold}>6;{gold}>7;{gold}>8;{gold}>9"}}},
        \\{"id":5,"name":"Names","parent":0,"components":{"Text":{"text":"{golds} {gold:dollars} {Game/Health.curent} {Game/Wealth.gold} {gold"}}}
    ,
        \\Names shows {golds}, and no scene or script has a variable called that, so it stays as written
        \\Names writes {gold:dollars}, and there is no way of writing called "dollars": + a sign, "," thousands, .2 decimals, % a share, k short, clock, @ a key, rich
        \\Names shows {Game/Health.curent}, and Health has no field "curent"
        \\Names shows {Game/Wealth.gold}, and there is no component or list called "Wealth"
        \\Names says "{golds} {gold:dollars} {Game/Health.curent} {Game/Wealth.gold} {gold", where a { is never closed ({{ writes one)
        \\Word asks about the word "gold", which is always the same: {gold} is the value called that
        \\Both asks "{gold} > 1 and {gold} < 9": clauses that must all hold go between ; and there is no "or" (two widgets, each with a line of its own, say that)
        \\Half asks "{gold} >=", which holds something against nothing
        \\Many asks 9 things at once, and only the first 8 are asked
    );
}

test "project.ui_validate: a picture or a style a row names is looked for in every row of the file" {
    try expectSaid(
        \\{"id":1,"name":"Spells","parent":0,"components":{"List":{"items":"data/spells.json"}}},
        \\{"id":2,"name":"Card","parent":1,"components":{"Panel":{"style":"{item.rank}","image":"art/fire.png","color":"{item.shade}"}}},
        \\{"id":3,"name":"Icon","parent":2,"components":{"Image":{"texture":"art/{item.icon}.png","tint":"{item.tint}"}}},
        \\{"id":4,"name":"Learn","parent":2,"components":{"Button":{"label":"Learn","style":"{item.rank}"}}},
        \\{"id":5,"name":"Bag","parent":0,"components":{"List":{"items":"bag"}}},
        \\{"id":6,"name":"Thing","parent":5,"components":{"Image":{"texture":"{item.icon}"}}},
        \\{"id":7,"name":"Loose","parent":0,"components":{"Image":{"texture":"{item.icon}"}}},
        \\{"id":8,"name":"Fixed","parent":0,"components":{"Image":{"texture":"art/water.png"}}}
    ,
        \\Fixed shows "art/water.png", which is not in the project
        \\Card names style "{item.rank}", and the theme has no "rare", which row 2 of data/spells.json names, nor what 1 other row names (project.json theme.styles)
        \\Icon shows "art/{item.icon}.png", and "art/ice.png" in row 2 of data/spells.json is not in the project, nor what 2 other rows name
        \\Icon asks for "tint" of a row, and no row of data/spells.json has one (they have: name, icon, rank, shade)
        \\Loose shows {item.icon}, and only what is under a List has an item
        \\Learn names style "{item.rank}", and the theme has no "rare", which row 2 of data/spells.json names, nor what 1 other row names (project.json theme.styles)
    );
}

test "project.ui_validate: a menu that is also a window, and a panel that can never scroll" {
    try expectSaid(
        \\{"id":1,"name":"Box","parent":0,"components":{"Panel":{"scroll":"both","width_mode":"fit","height_mode":"fit","layout":"column"}}}
    ,
        \\Box scrolls and is as tall as what is in it (height_mode fit), so it never has to: give it a height
        \\Box scrolls and is as wide as what is in it (width_mode fit), so it never has to: give it a width
    );
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = scene },
        .{ .path = "scripts/game.lua", .text = script },
        .{ .path = "ui/bag.json", .text = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Bag\",\"components\":{\"Screen\":{\"interactive\":\"pointer\"}}}]}" },
    });
    defer kit.deinit();
    const result = try kit.session.ops().check(allocator);
    defer Session.freeCheckResult(allocator, result);
    var hits: usize = 0;
    for (result.diagnostics) |diagnostic| hits += @intFromBool(std.mem.indexOf(u8, diagnostic.message, "Bag is interactive and captures input too") != null);
    try std.testing.expectEqual(@as(usize, 1), hits);
    try std.testing.expect(result.ok);
}

test "project.ui_validate: a field whose pattern is none, or can never be right, or that nobody can type in" {
    try expectSaid(
        \\{"id":1,"name":"Fine","parent":0,"components":{"TextField":{"placeholder":"Name of {Game/Health.current}","pattern":"\\w{3,16}|admin","max_length":16}}},
        \\{"id":2,"name":"Open","parent":0,"components":{"TextField":{"pattern":"[a-z"}}},
        \\{"id":3,"name":"Group","parent":0,"components":{"TextField":{"pattern":"(ab)+"}}},
        \\{"id":4,"name":"Long","parent":0,"components":{"TextField":{"pattern":"\\w{8,}|\\d{10}","max_length":6}}},
        \\{"id":5,"name":"Goods","parent":0,"components":{"List":{"items":"data/gear.json#weapons","filter":"name ~ {Fine.value}"}}},
        \\{"id":6,"name":"Row","parent":5,"components":{"TextField":{"text":"{item.name}"}}},
        \\{"id":7,"name":"Left","parent":0,"components":{"Text":{"text":"{Fine.length} of 16, {Fine.right}"},"ShowWhen":{"when":"{Fine.valid} == 1"}}},
        \\{"id":8,"name":"Room","parent":0,"components":{"Bar":{"source":"{Fine.length}","max":16}}},
        \\{"id":9,"name":"Dressed","parent":0,"components":{"TextField":{"style":"velvet"}}}
    ,
        \\Dressed names style "velvet", which the theme does not have, so it takes none (project.json theme.styles)
        \\Left shows {Fine.right}, and a field that is typed in says value, length and valid
        \\Open's pattern "[a-z" has a [ with no ] after it, so whatever is typed counts as right
        \\Group's pattern "(ab)+" has a ( or a ): there are no groups, only | between whole patterns, so whatever is typed counts as right
        \\Long's pattern "\w{8,}|\d{10}" asks for 8 letters or more and its max_length lets 6 in, so nothing that is typed is ever right
        \\Row is in a list's row, where nobody can type in it: put one field beside the list, for the row that is chosen
    );
}

test "project.ui_validate: every name of a sum is looked for, and the clock is always there" {
    try expectSaid(
        \\{"id":1,"name":"Goods","parent":0,"components":{"List":{"items":"data/gear.json#weapons","reactions":[{"on":"activate","do":"set_variable","target":"gold","value":"{gold - item.price * 2}"}]}}},
        \\{"id":2,"name":"Price","parent":1,"components":{"Text":{"text":"{item.price * 2:,} {item.price - item.rebate}"}}},
        \\{"id":3,"name":"Left","parent":0,"components":{"Text":{"text":"{90 - time:.0} {gold - Goods.selected.price} {gold - silver} {Game/Health.current / Game/Health.maximum:%}"}}},
        \\{"id":4,"name":"Rich","parent":0,"components":{"Text":{"text":"!"},"ShowWhen":{"when":"{gold - Goods.selected.cost} >= 0"}}}
    ,
        \\Price asks for "rebate" of a row, and no row of data/gear.json has one (they have: id, name, price, range)
        \\Left shows {silver}, and no scene or script has a variable called that, so it stays as written
        \\Left shows {Game/Health.maximum}, and Health has no field "maximum"
        \\Rich asks for "cost" of a row, and no row of data/gear.json has one (they have: id, name, price, range)
    );
}

test "project.ui_validate: an emit_event on a screen that nothing hears is named, with the line that does it" {
    try expectSaid(
        \\{"id":1,"name":"Play","parent":0,"components":{"Button":{"label":"Play","reactions":[{"on":"click","do":"emit_event","target":"game_start"},{"on":"click","do":"hide_screen"}]}}},
        \\{"id":2,"name":"Twice","parent":0,"components":{"Button":{"label":"Twice","reactions":[{"on":"click","do":"emit_event","target":"again"},{"on":"custom","event":"again","do":"add_to_variable","target":"gold"}]}}},
        \\{"id":3,"parent":0,"components":{"Button":{"label":"Nameless","reactions":[{"on":"click","do":"emit_event","target":"game_start"}]}}},
        \\{"id":4,"name":"Loudness","parent":0,"components":{"Slider":{"value":0.5,"reactions":[{"on":"change","do":"emit_event","target":"louder"}]}}},
        \\{"id":5,"name":"Curtain","parent":0,"components":{"Button":{"label":"Curtain","reactions":[{"on":"custom","event":"screen_shown","do":"emit_event","target":"opened"},{"on":"custom","event":"gone","do":"emit_event","target":"over"}]}}}
    ,
        \\Play emits "game_start", and nothing hears it: a screen's emit_event stays on the widget it is on. Take the row out: a script is told without a row: zigame.on("ui_click", function(event) if event.widget == "Play" then ... end end). The game's own rows hear a variable: set_variable
        \\Button emits "game_start", and nothing hears it: a screen's emit_event stays on the widget it is on. Give the widget a name and take the row out: a script is told without a row: zigame.on("ui_click", function(event) if event.widget == "its name" then ... end end). The game's own rows hear a variable: set_variable
        \\Curtain emits "opened", and nothing hears it: a screen's emit_event stays on the widget it is on. Take the row out: a script is told without a row: zigame.on("screen_shown", function(event) if event.screen == "shop" then ... end end). The game's own rows hear a variable: set_variable
        \\Curtain emits "over", and nothing hears it: a screen's emit_event stays on the widget it is on. Write a variable instead (set_variable): the game's rows and zigame.on("variable") hear that
        \\Loudness emits "louder", and nothing hears it: a screen's emit_event stays on the widget it is on. Take the row out: a script is told without a row: zigame.on("ui_change", function(event) if event.widget == "Loudness" then ... end end). The game's own rows hear a variable: set_variable
    );
}

test "project.ui_validate: a line shown in something that says none is named, with what changes a button's words" {
    try expectSaid(
        \\{"id":1,"name":"Play","parent":0,"components":{"Button":{"label":"Play","reactions":[{"on":"click","do":"show_text","target":"Hint","value":"@bought"},{"on":"click","do":"show_text","target":"Banner","value":"Go"},{"on":"focus","do":"show_text","value":"Play now"},{"on":"focus","do":"show_text","target":"Box","value":"Here"}]}}},
        \\{"id":2,"name":"Hint","parent":0,"components":{"Text":{"text":"Press it"}}},
        \\{"id":3,"name":"Box","parent":0,"components":{"Panel":{}}}
    ,
        \\Play shows a line in Play, which is no Text: a Button's words are changed with "do": "set_field", "target": "Play/Button.label"
        \\Play shows a line in Box, which is no Text: nothing is said
    );
}

test "project.ui_validate: a line of the game's strings that a row says is there, and asks its row for what it has" {
    try expectSaid(
        \\{"id":1,"name":"Goods","parent":0,"components":{"List":{"items":"data/gear.json#weapons","select":"one","reactions":[{"on":"activate","do":"ask","target":"melt","value":"@sure"},{"on":"yes","event":"melt","do":"show_text","target":"Hint","value":"@melted"},{"on":"no","event":"melt","do":"show_text","target":"Hint","value":"@kept"},{"on":"select","do":"show_text","target":"Hint","value":"@{item.id}"}]}}},
        \\{"id":2,"name":"What","parent":1,"components":{"Text":{"text":"{item.name}"}}},
        \\{"id":3,"name":"Hint","parent":0,"components":{"Text":{"text":"Choose one"}}}
    ,
        \\Goods asks for "nmae" of a row, and no row of data/gear.json has one (they have: id, name, price, range)
        \\Goods says "@kept", and strings.json has no "kept"
    );
}

test "project.ui_validate: a bar in another widget that still keeps clear of the window's edge says so" {
    try expectSaid(
        \\{"id":1,"name":"Life","parent":0,"components":{"Bar":{"source":"{gold}"}}},
        \\{"id":2,"name":"Box","parent":0,"components":{"Panel":{}}},
        \\{"id":3,"name":"Shade","parent":2,"components":{"Bar":{"source":"{gold}","shape":"sweep"}}},
        \\{"id":4,"name":"Right","parent":2,"components":{"Bar":{"source":"{gold}","safe_area":false,"offset":[0,0]}}},
        \\{"id":5,"name":"Column","parent":0,"components":{"Panel":{"layout":"column"}}},
        \\{"id":6,"name":"First","parent":5,"components":{"Bar":{"source":"{gold}"}}}
    , "Shade is a Bar in Box and still keeps clear of the window's edge, which puts it beside its place: say \"safe_area\": false, and an \"offset\" (it begins at 24, 24)");
}

test "project.ui_validate: a bar whose largest value or style is not there, and a button whose picture is not" {
    try expectSaid(
        \\{"id":1,"name":"Life","parent":0,"components":{"Bar":{"source":"Game/Health.current","max_source":"Game/Health.max","min":0,"max":0,"shape":"ring"}}},
        \\{"id":2,"name":"Ready","parent":0,"components":{"Bar":{"source":"{gold - time}","max_source":"{gold}","shape":"sweep"}}},
        \\{"id":3,"name":"Wrong","parent":0,"components":{"Bar":{"source":"{gold}","max_source":"Game/Health.most"}}},
        \\{"id":4,"name":"Dressed","parent":0,"components":{"Bar":{"source":"{gold}","style":"gauge"}}},
        \\{"id":5,"name":"Fire","parent":0,"components":{"Button":{"icon":"art/fire.png"}}},
        \\{"id":6,"name":"Water","parent":0,"components":{"Button":{"icon":"art/water.png","label":"Water"}}},
        \\{"id":7,"name":"Spells","parent":0,"components":{"List":{"items":"data/spells.json"}}},
        \\{"id":8,"name":"Cast","parent":7,"components":{"Button":{"icon":"art/{item.icon}.png"}}}
    ,
        \\Water shows "art/water.png", which is not in the project
        \\Cast shows "art/{item.icon}.png", and "art/ice.png" in row 2 of data/spells.json is not in the project, nor what 2 other rows name
        \\Dressed names style "gauge", and the theme has neither that nor "gauge_filled", so it takes none (project.json theme.styles)
        \\Wrong reads "Game/Health.most", and Health has no field "most"
    );
}
