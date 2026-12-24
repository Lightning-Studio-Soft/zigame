//! Play tests that go by name, played against real screens: `named_hands.zig`
//! (docs/TESTING.md -> "Screens by name").
const std = @import("std");
const kit_mod = @import("screen_test_kit.zig");
const Session = @import("ops.zig").Session;

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;

const scene = kit_mod.gameScene(
    "\"Screens\":{\"screens\":[]},\"Script\":{\"path\":\"scripts/game.lua\"}," ++
        "\"Variables\":{\"vars\":[{\"name\":\"heard\",\"kind\":\"text\",\"text\":\"\"},{\"name\":\"bought\"}]}",
);
/// I opens what is worn and the bag, O the shop, P the options, U the hero on a stand, M the market,
/// N who is in the party, T somebody speaks and the game has the mouse.
const game_lua =
    \\function on_start()
    \\  local goods = {}
    \\  for index = 1, 40 do goods[index] = { id = index, name = "Thing " .. index, price = index * 10 } end
    \\  goods[34].name = "Lantern"
    \\  zigame.ui.set_items("goods", goods)
    \\  zigame.ui.set_items("bag", { { id = 11, name = "Sword", slot = "hand", level = 3 }, { id = 12, name = "Boots", slot = "feet" }, {} })
    \\  zigame.ui.set_items("worn", { { place = "hand", label = "Main hand" }, { place = "feet", label = "Feet" } })
    \\  zigame.ui.set_items("party", { { id = "ann", name = "Ann" }, { id = "ben", name = "Ben" }, { id = "cleo", name = "Cleo" } })
    \\  zigame.ui.set_items("works", { { who = "ann", what = "Haste" }, { who = "cleo", what = "Haste" }, { who = "ann", what = "Ward" } })
    \\end
    \\function on_update()
    \\  if zigame.input.pressed("I") then zigame.ui.show("hero") zigame.ui.show("bag") end
    \\  if zigame.input.pressed("O") then zigame.ui.show("shop") end
    \\  if zigame.input.pressed("P") then zigame.ui.show("options") end
    \\  if zigame.input.pressed("U") then zigame.ui.show("stand") end
    \\  if zigame.input.pressed("M") then zigame.ui.show("market") end
    \\  if zigame.input.pressed("N") then zigame.ui.show("party") end
    \\  if zigame.input.pressed("T") then zigame.input.set_cursor_locked(true) zigame.talk.start("gate") end
    \\end
    \\zigame.on("ui_click", function(event)
    \\  zigame.vars.set("heard", event.widget .. (event.item and (" " .. event.item.name) or ""))
    \\end)
;
const window = "\"Screen\":{\"layer\":\"window\",\"pauses_world\":false,\"captures_input\":false,\"interactive\":\"focus\"}";
const bag_json = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Bag\",\"components\":{" ++ window ++ "}}," ++
    \\{"id":1,"name":"Items","parent":0,"components":{"List":{"items":"bag","select":"one","anchor":"top_left","pivot":"top_left","offset":[100,100],"size":[400,300],"row_height":60},"Draggable":{},"DropSlot":{}}},
    \\{"id":2,"name":"Words","parent":1,"components":{"Text":{"text":"{item.name}","size":[100,40],"height_mode":"pixels"}}}]}
;
const hero_json = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Hero\",\"components\":{" ++ window ++ "}}," ++
    \\{"id":1,"name":"HeroBox","parent":0,"components":{"Panel":{"layout":"column","justify":"start","anchor":"top_left","pivot":"top_left","offset":[700,100],"size":[440,360],"width_mode":"pixels","height_mode":"pixels"},"Window":{"title":"What is worn","resizes":true,"snap":0}}},
    \\{"id":2,"name":"Worn","parent":1,"components":{"List":{"items":"worn","size":[100,200],"width_mode":"percent","height_mode":"pixels","row_height":60},"Draggable":{},"DropSlot":{"accepts":"{drag.slot} = {item.place}","keeps":"place, label"}}},
    \\{"id":3,"name":"Slot","parent":2,"components":{"Panel":{"layout":"row","justify":"start","padding":0,"color":"none","border":0,"size":[100,56],"height_mode":"pixels"}}},
    \\{"id":4,"name":"Place","parent":3,"components":{"Text":{"text":"{item.label}","size":[40,40],"height_mode":"pixels"}}},
    \\{"id":5,"name":"What","parent":3,"components":{"Text":{"text":"{item.name}","size":[40,40],"height_mode":"pixels"}}}]}
;
const shop_json = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Shop\",\"components\":{" ++ window ++ "}}," ++
    \\{"id":1,"name":"Goods","parent":0,"components":{"List":{"items":"goods","select":"one","anchor":"top_left","pivot":"top_left","offset":[100,500],"size":[500,300],"row_height":60}}},
    \\{"id":2,"name":"Line","parent":1,"components":{"Panel":{"layout":"row","justify":"start","padding":0,"color":"none","border":0,"size":[100,56],"height_mode":"pixels"}}},
    \\{"id":3,"name":"Name","parent":2,"components":{"Text":{"text":"{item.name}","size":[50,40],"height_mode":"pixels"}}},
    \\{"id":4,"name":"Take","parent":2,"components":{"Button":{"label":"Take","size":[120,48],"reactions":[{"on":"click","do":"add_to_variable","target":"bought","value":"{item.price}"}]}}},
    \\{"id":5,"name":"Leave","parent":0,"components":{"Button":{"label":"Leave the shop","anchor":"top_left","pivot":"top_left","offset":[100,840],"size":[320,56],"reactions":[{"on":"click","do":"hide_screen"}]}}},
    \\{"id":6,"name":"Under","parent":0,"components":{"Button":{"label":"Sell all","anchor":"top_left","pivot":"top_left","offset":[700,840],"size":[200,56]}}},
    \\{"id":7,"name":"Over","parent":0,"components":{"Button":{"label":"Not now","anchor":"top_left","pivot":"top_left","offset":[690,830],"size":[240,80]}}}]}
;
const options_json = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Options\",\"components\":{" ++ window ++ "}}," ++
    \\{"id":1,"name":"Page","parent":0,"components":{"Panel":{"layout":"column","justify":"start","gap":12,"scroll":"vertical","anchor":"top_left","pivot":"top_left","offset":[1200,100],"size":[500,480],"width_mode":"pixels","height_mode":"pixels"}}},
    \\{"id":2,"name":"Loud","parent":1,"components":{"Slider":{}}},
    \\{"id":3,"name":"Invert","parent":1,"components":{"Toggle":{"label":"Turn it round"}}},
    \\{"id":4,"name":"Detail","parent":1,"components":{"Dropdown":{"options":[{"label":"Low","value":"low"},{"label":"High","value":"high"}],"value":"low"}}},
    \\{"id":5,"name":"Name","parent":1,"components":{"TextField":{}}},
    \\{"id":6,"name":"Locked","parent":1,"components":{"Button":{"label":"Only later"},"ShowWhen":{"when":"{bought} > 0","effect":"enable"}}},
    \\{"id":7,"name":"Hidden","parent":1,"components":{"Button":{"label":"Not yet"},"ShowWhen":{"when":"{bought} > 0"}}},
    \\{"id":8,"name":"Hint","parent":1,"components":{"Text":{"text":"Only words","size":[100,40],"height_mode":"pixels"}}},
    \\{"id":9,"name":"Room","parent":1,"components":{"Panel":{"size":[100,600],"height_mode":"pixels"}}},
    \\{"id":10,"name":"Last","parent":1,"components":{"Button":{"label":"Far down"}}}]}
;
const stand_json = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Stand\",\"components\":{" ++ window ++ "}}," ++
    \\{"id":1,"name":"Doll","parent":0,"components":{"ModelView":{"entity":"Game","turnable":true,"yaw":0,"size":[400,600]}}},
    \\{"id":2,"name":"Statue","parent":0,"components":{"ModelView":{"model":"cube","anchor":"top_left","pivot":"top_left"}}}]}
;
const market_json = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Market\",\"components\":{" ++ window ++ "}}," ++
    \\{"id":1,"name":"Order","parent":0,"components":{"Dropdown":{"anchor":"top_left","pivot":"top_left","offset":[100,40],"options":[{"label":"As it came","value":"came"},{"label":"The dearest first","value":"-price"}],"value":"came"}}},
    \\{"id":2,"name":"Stalls","parent":0,"components":{"List":{"items":"goods","layout":"table","select":"one","sort":"{Order.value}","anchor":"top_left","pivot":"top_left","offset":[100,120],"size":[500,300],"row_height":60,"columns":[{"title":"What","value":"name"},{"title":"Cost","value":"price"}]}}}]}
;
const party_json = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Party\",\"components\":{" ++ window ++ "}}," ++
    \\{"id":1,"name":"Friends","parent":0,"components":{"List":{"items":"party","select":"one","anchor":"top_left","pivot":"top_left","offset":[100,100],"size":[400,500]}}},
    \\{"id":2,"name":"Friend","parent":1,"components":{"Panel":{"layout":"column","justify":"start","gap":0,"padding":0,"color":"none","border":0,"size":[100,100],"height_mode":"fit"}}},
    \\{"id":3,"name":"Called","parent":2,"components":{"Text":{"text":"{item.name}","size":[100,40],"height_mode":"pixels"}}},
    \\{"id":4,"name":"Works","parent":2,"components":{"List":{"items":"works","filter":"who = {item.id}","gap":0,"padding":0,"size":[100,100],"width_mode":"percent","height_mode":"fit"}}},
    \\{"id":5,"name":"Work","parent":4,"components":{"Text":{"text":"{item.what}","size":[100,40],"height_mode":"pixels"}}},
    \\{"id":6,"name":"Later","parent":0,"components":{"List":{"items":"works","visible":false,"anchor":"top_left","pivot":"top_left","offset":[700,100],"size":[400,300]}}}]}
;
const files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = scene },
    .{ .path = "scripts/game.lua", .text = game_lua },
    .{ .path = "ui/bag.json", .text = bag_json },
    .{ .path = "ui/hero.json", .text = hero_json },
    .{ .path = "ui/shop.json", .text = shop_json },
    .{ .path = "ui/options.json", .text = options_json },
    .{ .path = "ui/stand.json", .text = stand_json },
    .{ .path = "ui/market.json", .text = market_json },
    .{ .path = "ui/party.json", .text = party_json },
    .{ .path = "talks/gate.talk.json", .text = gate_json },
};
const gate_json =
    \\{ "speakers": [ { "id": "guard", "name": "Gatekeeper" } ], "lines": [
    \\  { "who": "guard", "say": "What is it?", "choices": [
    \\    { "say": "To see the harbour.", "go": "end" }, { "say": "To sleep.", "do": "bought = 7", "go": "end" } ] } ] }
;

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
    // In the place of the one a new project has.
    try kit.save("tests/play.lua", source.items);
    const result = try kit.session.ops().runTests(allocator, .{});
    defer Session.freeTestRunResult(allocator, result);
    try expectEqual(cases.len, result.cases.len);
    var wrong: usize = 0;
    for (cases, result.cases) |case, played| {
        const is_right = if (case.says.len == 0) played.outcome == .passed else played.outcome == .failed and std.mem.indexOf(u8, played.message, case.says) != null;
        if (is_right) continue;
        wrong += 1;
        std.debug.print("{s}\n  wanted: {s}\n  got: {s}\n", .{ case.does, if (case.says.len == 0) "it passes" else case.says, played.message });
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "ops.named_hands: a test picks an answer by what it says, in a game that has the mouse for itself" {
    try expectPlayed(&.{
        .{ .does =
        \\t.key("T")
        \\t.step(60)
        \\t.click("To sleep.")
        \\t.step(10)
        \\t.expect(t.var("bought") == 7, "the second answer is taken")
        \\t.expect(t.widget("To sleep.") == nil, "and the conversation is over")
        },
    });
}

test "ops.named_hands: a test opens the bag, drags the sword to the main hand and reads that it is equipped" {
    try expectPlayed(&.{
        .{ .does =
        \\t.key("I")
        \\t.step(2)
        \\t.expect(t.widget("Worn").rows == 2, "two places")
        \\t.expect(t.widget{ "Worn", row = "Main hand" }.item.name == nil, "nothing is worn yet")
        \\t.expect(t.drag("Sword", { "Worn", row = "Main hand" }) == true, "the main hand takes a sword")
        \\local hand = t.widget{ "Worn", row = "Main hand" }
        \\t.expect(hand.item.name == "Sword" and hand.item.level == 3, "the sword is equipped")
        \\t.expect(hand.text == "Main hand\nSword", "and it says so: " .. hand.text)
        \\t.expect(t.widget("Items").rows == 3 and t.widget{ "Items", row = 1 }.item.name == nil, "it is out of the bag")
        \\t.expect(t.drag("Boots", { "Worn", row = "Main hand" }) == false, "no boots on a hand")
        \\t.expect(t.widget{ "Items", row = 2 }.item.name == "Boots", "they stay in the bag")
        },
        // The same with a pad alone: west takes what has the focus and puts it down.
        .{ .does =
        \\t.key("I")
        \\t.step(2)
        \\t.pad_to("Sword")
        \\t.key("west") t.step(2)
        \\t.pad_to{ "Worn", row = "Main hand" }
        \\t.key("west") t.step(2)
        \\t.expect(t.widget{ "Worn", row = "Main hand" }.item.name == "Sword", "the sword is equipped")
        },
    });
}

test "ops.named_hands: a drop-down that says what a list is sorted by does it with no script" {
    try expectPlayed(&.{
        .{ .does =
        \\t.key("M")
        \\t.step(2)
        \\t.expect(t.widget{ "Stalls", row = 1 }.item.name == "Thing 1", "as they came")
        \\t.click("Order") t.step(2)
        \\t.click("The dearest first") t.step(2)
        \\t.expect(t.widget{ "Stalls", row = 1 }.item.name == "Thing 40", "the dearest is the first: " .. t.widget{ "Stalls", row = 1 }.item.name)
        \\t.click("What") t.step(2)
        \\t.expect(t.widget{ "Stalls", row = 1 }.item.name == "Lantern", "a pressed column goes before it: " .. t.widget{ "Stalls", row = 1 }.item.name)
        \\t.click("Order") t.step(2)
        \\t.click("As it came") t.step(2)
        \\t.expect(t.widget{ "Stalls", row = 1 }.item.name == "Thing 1", "and as they came again")
        },
    });
}

test "ops.named_hands: what is in a list of a row is asked for by that row" {
    try expectPlayed(&.{
        .{ .does =
        \\t.key("N")
        \\t.step(2)
        \\local hers = t.widget{ "Works", row = "Ann" }
        \\t.expect(hers.shown == 2 and hers.rows == 3, "two of the three are Ann's: " .. hers.shown)
        \\t.expect(hers.text == "Haste\nWard", "they are: " .. hers.text)
        \\t.expect(hers.row == 1 and hers.item.name == "Ann", "the list stands in her row")
        \\t.expect(t.widget{ "Works", row = 2 }.shown == 0, "nothing works on Ben")
        \\t.expect(t.widget{ "Haste", row = "Cleo" }.item.who == "cleo", "by what it says and whose it is")
        \\t.expect(t.widget{ "Work", row = 3 }.text == "Haste", "by its name, where that row has one")
        \\t.expect(t.widget("Ward").item.who == "ann", "with no row, where only one says it")
        \\t.expect(t.widget{ "Friends", row = "Ward" }.item.name == "Ann", "and a row by what its list says")
        \\t.click("Ward")
        \\t.expect(t.widget{ "Friends", row = "Ann" }.selected, "a press on it is one on the row it stands in")
        },
        .{ .does = "t.key('N') t.step(2) t.click('Haste')", .says = "there are 2 of \"Haste\" on party, in the rows 1, 3 of Friends: say which with row = 1" },
        .{ .does = "t.key('N') t.step(2) t.click{ 'Work', row = 'Ann' }", .says = "there are 2 of \"Work\" in row 1 of Friends, in the list Works there: ask for one by what it says" },
        .{ .does = "t.key('N') t.step(2) t.click{ 'Works', row = 'Zoe' }", .says = "no row of Friends says \"Zoe\"" },
        .{ .does = "t.key('N') t.step(2) t.click{ 'Later', row = 1 }", .says = "Later is not shown now, so it has no rows" },
    });
}

test "ops.named_hands: a click is where a player's would be, on a row far down a list and on what a page hides" {
    try expectPlayed(&.{
        .{ .does =
        \\t.key("O")
        \\t.step(2)
        \\t.click{ "Take", row = 2 }
        \\t.expect(t.var("bought") == 20, "the second")
        \\t.expect(t.widget{ "Goods", row = "Lantern" }.seen == false, "the lantern is far down")
        \\t.click{ "Take", row = "Lantern" }
        \\t.expect(t.var("bought") == 360, "and the lantern's own button: " .. t.var("bought"))
        \\t.click{ "Goods", row = "Lantern" }
        \\t.expect(t.widget("Goods").chosen == 1 and t.widget{ "Goods", row = 34 }.selected, "its row is chosen")
        \\t.click("Leave the shop")
        \\t.expect(t.widget("Goods") == nil, "by what it says")
        },
        .{ .does =
        \\t.key("P")
        \\t.step(2)
        \\t.click("Far down")
        \\t.expect(t.var("heard") == "Last", "below the page's edge: " .. t.var("heard"))
        \\t.scroll("Page", -20)
        \\t.expect(t.widget("Last").seen == false and t.widget("Loud").seen, "the wheel turns it back")
        \\t.scroll("Last")
        \\t.expect(t.widget("Last").seen, "into sight again")
        },
    });
}

test "ops.named_hands: a slider, a tick box, a list that opens and a field are worked and read" {
    try expectPlayed(&.{.{ .does =
        \\t.key("P")
        \\t.step(2)
        \\t.click{ "Loud", along = 0.75 }
        \\t.expect_near(t.widget("Loud").value, 0.75, 0.02, "a press on its track")
        \\t.drag("Loud", { "Loud", along = 0.25 })
        \\t.expect_near(t.widget("Loud").value, 0.25, 0.02, "its knob")
        \\t.expect(t.widget("Invert").value == false, "not ticked")
        \\t.click("Invert")
        \\t.expect(t.widget("Invert").value == true, "ticked")
        \\t.click("Detail")
        \\t.click("High")
        \\t.expect(t.widget("Detail").value == "high", "chosen")
        \\t.click("Name")
        \\t.type("Ada")
        \\t.expect(t.widget("Name").value == "Ada", "typed")
        \\t.expect(t.widget("Hint").text == "Only words" and t.widget("Hint").kind == "Text", "read")
    }});
}

test "ops.named_hands: a test reads which model a panel shows, and turns it round" {
    try expectPlayed(&.{
        .{ .does =
        \\t.key("U")
        \\t.step(2)
        \\local doll = t.widget("Doll")
        \\t.expect(doll.model == "Game" and doll.kind == "ModelView" and doll.value == 0, "the hero from the front")
        \\t.expect(t.widget("Statue").model == "cube" and t.widget("Statue").value == 25, "a statue, a little to the side")
        \\t.drag("Doll", { x = doll.x + doll.w * 0.725, y = doll.y + doll.h / 2 })
        \\t.expect_near(t.widget("Doll").value, 45, 0.5, "dragged by 90 pixels at 1080p")
        \\t.key("Right")
        \\t.step(2)
        \\t.expect_near(t.widget("Doll").value, 60, 0.5, "an arrow")
        },
        .{ .does = "t.key('U') t.step(2) t.drag('Statue', { x = 900, y = 500 })", .says = "a press on \"Statue\" does nothing: it is a ModelView that is not turnable" },
    });
}

test "ops.named_hands: a window is taken by its title, made bigger at its corner and closed by its cross" {
    try expectPlayed(&.{.{ .does =
        \\t.key("I")
        \\t.step(2)
        \\local before = t.widget("HeroBox")
        \\t.drag({ "HeroBox", part = "title" }, { x = 1200, y = 700 })
        \\local after = t.widget("HeroBox")
        \\t.expect(after.x > before.x + 100 and after.y > before.y + 100 and after.w == before.w, "moved")
        \\t.drag({ "HeroBox", part = "corner" }, { x = after.x + after.w + 100, y = after.y + after.h + 40 })
        \\t.expect(t.widget("HeroBox").w > after.w + 80, "bigger")
        \\t.click{ "HeroBox", part = "close" }
        \\t.expect(t.widget("HeroBox") == nil and t.widget("Items") ~= nil, "gone, and the bag is not")
    }});
}

test "ops.named_hands: what a player could not do is refused, with what is in the way" {
    try expectPlayed(&.{
        .{ .does = "t.click('Buy')", .says = "t.click: nothing that is up is called \"Buy\" or says it; no screen is up" },
        .{ .does = "t.key('O') t.step(2) t.click('Buy')", .says = "nothing that is up is called \"Buy\" or says it; up are shop (Goods, Leave, Under, Over)" },
        .{ .does = "t.key('O') t.step(2) t.click('Sell all')", .says = "t.click: \"Under\" is under \"Over\", which takes the press at 800, 868" },
        .{ .does = "t.key('O') t.step(2) t.click('Take')", .says = "there are 5 of \"Take\" on shop, in the rows 1, 2, 3, 4, 5 of Goods: say which with row = 1" },
        .{ .does = "t.key('O') t.step(2) t.click{ 'Take', row = 41 }", .says = "Goods has no row 41: it shows 40 of the 40 rows of \"goods\"" },
        .{ .does = "t.key('O') t.step(2) t.click{ 'Take', row = 'Anvil' }", .says = "no row of Goods says \"Anvil\"" },
        .{ .does = "t.key('O') t.step(2) t.click{ 'Leave', row = 1 }", .says = "\"Leave\" on shop is in no list, so it has no row" },
        .{ .does = "t.key('O') t.step(2) t.click{ 'Take', screen = 'bag', row = 1 }", .says = "the screen \"bag\" is not up; up are shop" },
        .{ .does = "t.key('P') t.step(2) t.click('Locked')", .says = "\"Locked\" is disabled, so a press on it does nothing" },
        .{ .does = "t.key('P') t.step(2) t.click('Hidden')", .says = "\"Hidden\" is on options and not shown now" },
        .{ .does = "t.key('P') t.step(2) t.click('Hint')", .says = "a press on \"Hint\" does nothing: it is a Text" },
        .{ .does = "t.key('P') t.step(2) t.click('Detail') t.click('Invert')", .says = "a list or a menu is open over options" },
        .{ .does = "t.key('P') t.step(2) t.type('Ada')", .says = "no field is typed in" },
        .{ .does = "t.key('P') t.step(2) t.click{ 'Invert', along = 0.5 }", .says = "along is for a slider, and \"Invert\" is a Toggle" },
        .{ .does = "t.key('P') t.step(2) t.drag('Invert', 'Loud')", .says = "\"Invert\" does not go with the pointer" },
        .{ .does = "t.key('P') t.step(2) t.pad_to('Hint')", .says = "a pad does not stop at \"Hint\"" },
        .{ .does = "t.key('I') t.step(2) t.click{ 'HeroBox', part = 'lock' }", .says = "\"HeroBox\" has no lock" },
        .{ .does = "t.key('I') t.step(2) t.click{ 'HeroBox', part = 'roof' }", .says = "a part is title, lock, close or corner" },
        // What is worn is laid over the whole bag, and in front since it was taken hold of.
        .{ .does = "t.key('I') t.step(2) t.drag({ 'HeroBox', part = 'title' }, { x = 300, y = 90 }) t.click('Sword')", .says = "is behind the screen hero, which takes the press at" },
    });
}

test "ops.named_hands: a test that goes by name goes the same way every time" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.save("tests/screens.lua",
        \\test("buy", function(t)
        \\  t.load("scenes/main.json")
        \\  t.key("O")
        \\  t.step(2)
        \\  t.click{ "Take", row = "Lantern" }
        \\  t.expect(t.var("bought") == 340, "bought")
        \\end)
    );
    const first = try kit.session.ops().runTests(allocator, .{});
    defer Session.freeTestRunResult(allocator, first);
    try expectEqual(@as(u32, 1), first.passed);
    const digest = kit.session.stateDigest();
    const second = try kit.session.ops().runTests(allocator, .{});
    defer Session.freeTestRunResult(allocator, second);
    try expectEqual(@as(u32, 1), second.passed);
    try expectEqual(digest, kit.session.stateDigest());
}
