//! A slider, a tick box, tabs and a drop-down in a game that plays: `value_ops.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const kit_mod = @import("screen_test_kit.zig");
const layout = @import("../ui/layout.zig");

const Kit = kit_mod.Kit;
const gameScene = kit_mod.gameScene;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scene = gameScene(
    "\"Screens\":{\"screens\":[{\"name\":\"pause\",\"path\":\"ui/pause.json\"}],\"pause_screen\":\"pause\"}," ++
        "\"Script\":{\"path\":\"scripts/game.lua\"}," ++
        "\"Health\":{\"current\":40,\"max\":100,\"reactions\":[{\"on\":\"variable\",\"event\":\"count\",\"do\":\"add_to_variable\",\"target\":\"rowed\",\"value\":\"1\"}]}," ++
        "\"Variables\":{\"vars\":[{\"name\":\"difficulty\",\"kind\":\"text\",\"text\":\"normal\"},{\"name\":\"invert\",\"kind\":\"flag\"},{\"name\":\"count\",\"number\":2},{\"name\":\"told\"},{\"name\":\"heard\",\"kind\":\"text\",\"text\":\"\"},{\"name\":\"quests\"},{\"name\":\"rowed\"}]}",
);
const game_lua =
    \\function on_start()
    \\  zigame.ui.set_items("bag", { { id = "sword", name = "Sword", locked = false }, { id = "rope", name = "Rope", locked = true } })
    \\end
    \\zigame.on("ui_change", function(e)
    \\  zigame.vars.set("told", zigame.vars.get("told") + 1)
    \\  zigame.vars.set("heard", e.widget .. "=" .. tostring(e.value) .. " (" .. type(e.value) .. ")" .. (e.item and " " .. e.item.id or ""))
    \\end)
;
const settings_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Settings","components":{"Screen":{"layer":"window","pauses_world":false,"captures_input":false,"interactive":"focus"}}},
    \\{"id":1,"name":"Column","parent":0,"components":{"Panel":{"layout":"column","gap":10,"padding":0,"size":[600,900],"width_mode":"pixels","height_mode":"pixels"}}},
    \\{"id":2,"name":"Music","parent":1,"components":{"Slider":{"bind":"setting.volume.music","step":0.1}}},
    \\{"id":3,"name":"Fullscreen","parent":1,"components":{"Toggle":{"label":"Full screen","kind":"switch","bind":"setting.fullscreen"}}},
    \\{"id":4,"name":"Invert","parent":1,"components":{"Toggle":{"label":"Invert","bind":"invert"}}},
    \\{"id":5,"name":"Easy","parent":1,"components":{"Toggle":{"label":"Easy","kind":"radio","bind":"difficulty","value":"easy"}}},
    \\{"id":6,"name":"Normal","parent":1,"components":{"Toggle":{"label":"Normal","kind":"radio","bind":"difficulty","value":"normal"}}},
    \\{"id":7,"name":"Count","parent":1,"components":{"Dropdown":{"bind":"count","options":[{"label":"One","value":"1"},{"label":"Two","value":"2"},{"label":"Three","value":"3"}]}}},
    \\{"id":8,"name":"Life","parent":1,"components":{"Slider":{"bind":"Game/Health.current","min":0,"max":100,"step":5}}},
    \\{"id":9,"name":"Shown","parent":1,"components":{"Text":{"text":"{difficulty} {count} {Music.value} {Fullscreen.on} {Count.label}","size":[100,40],"height_mode":"pixels"}}}]}
;
const book_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Book","components":{"Screen":{"layer":"window"}}},
    \\{"id":1,"name":"Column","parent":0,"components":{"Panel":{"layout":"column","gap":10,"padding":0,"size":[600,900],"width_mode":"pixels","height_mode":"pixels"}}},
    \\{"id":2,"name":"Pages","parent":1,"components":{"Tabs":{"bind":"screen.page","value":"bag","tabs":[{"label":"Bag","value":"bag"},{"label":"Quests","value":"quests","when":"{quests} > 0"},{"label":"Map","value":"map"}]}}},
    \\{"id":3,"name":"BagPage","parent":1,"components":{"Panel":{"size":[600,300],"width_mode":"pixels","height_mode":"pixels"},"ShowWhen":{"when":"{screen.page} = bag"}}},
    \\{"id":4,"name":"Sort","parent":3,"components":{"Button":{"label":"Sort","size":[200,60]}}},
    \\{"id":5,"name":"MapPage","parent":1,"components":{"Panel":{"size":[600,300],"width_mode":"pixels","height_mode":"pixels"},"ShowWhen":{"when":"{screen.page} = map"}}},
    \\{"id":6,"name":"Zoom","parent":5,"components":{"Button":{"label":"Zoom","size":[200,60]}}},
    \\{"id":7,"name":"QuestsPage","parent":1,"components":{"Panel":{"size":[600,300],"width_mode":"pixels","height_mode":"pixels"},"ShowWhen":{"when":"{screen.page} = quests"}}}]}
;
const bag_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Bag","components":{"Screen":{}}},
    \\{"id":1,"name":"Things","parent":0,"components":{"List":{"items":"bag","size":[500,400]}}},
    \\{"id":2,"name":"Row","parent":1,"components":{"Panel":{"size":[100,60],"height_mode":"pixels"}}},
    \\{"id":3,"name":"Lock","parent":2,"components":{"Toggle":{"label":"{item.name}","bind":"item.locked","size":[300,0]}}},
    \\{"id":4,"name":"State","parent":2,"components":{"Text":{"text":"{item.locked}","anchor":"right","pivot":"right","size":[100,40],"width_mode":"pixels","height_mode":"pixels"}}}]}
;
const pause_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Pause","components":{"Screen":{}}},
    \\{"id":1,"name":"Resume","parent":0,"components":{"Button":{"label":"Resume","size":[200,60]}}}]}
;
const files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = scene },
    .{ .path = "scripts/game.lua", .text = game_lua },
    .{ .path = "ui/settings.json", .text = settings_json },
    .{ .path = "ui/book.json", .text = book_json },
    .{ .path = "ui/bag.json", .text = bag_json },
    .{ .path = "ui/pause.json", .text = pause_json },
};

fn variable(kit: *Kit, name: []const u8) *const components.variables_mod.Variable {
    return components.variables_mod.tableConst(&kit.session.world).?.get(name).?;
}

/// The nodes a frame draws, for as long as the kit lives.
fn drawn(kit: *Kit, nodes: *std.ArrayList(layout.Node)) !void {
    nodes.clearRetainingCapacity();
    try kit.session.presentationNodes(1920, 1080, nodes);
}

fn find(kit: *Kit, nodes: *std.ArrayList(layout.Node), name: []const u8) !layout.Node {
    try drawn(kit, nodes);
    for (nodes.items) |node| if (std.mem.eql(u8, node.name, name)) return node;
    return error.NoSuchNode;
}

fn isDrawn(kit: *Kit, nodes: *std.ArrayList(layout.Node), name: []const u8) !bool {
    _ = find(kit, nodes, name) catch |err| return if (err == error.NoSuchNode) false else err;
    return true;
}

fn key(kit: *Kit, name: []const u8) !void {
    try kit.tap(.{ .kind = .key, .name = name }, 2);
}

fn pad(kit: *Kit, name: []const u8) !void {
    try kit.tap(.{ .kind = .gamepad_button, .name = name }, 2);
}

fn click(kit: *Kit, node: layout.Node) !void {
    try kit.tap(.{ .kind = .mouse_button, .name = "left", .x = node.rect.x + node.rect.w / 2, .y = node.rect.y + node.rect.h / 2 }, 2);
}

test "ops.value: a page of settings is worked with a pad alone, and each choice is where the game reads it" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    try kit.show("settings");
    try kit.step(2);
    try expectEqualStrings("Music", kit.focus("settings"));
    // 1 until the player moves it, and three steps to the left.
    for (0..3) |_| try pad(&kit, "dpleft");
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), gameflow_ops.volumeShare(kit.session, "music"), 1e-5);
    try pad(&kit, "dpdown");
    try pad(&kit, "south");
    try expect(gameflow_ops.fullscreen(kit.session));
    try pad(&kit, "dpdown");
    try pad(&kit, "south");
    try expect(variable(&kit, "invert").flag);
    try pad(&kit, "dpdown");
    try expect((try find(&kit, &nodes, "Normal")).selected);
    try pad(&kit, "south");
    try expectEqualStrings("easy", variable(&kit, "difficulty").getText());
    try expect(!(try find(&kit, &nodes, "Normal")).selected);
    try pad(&kit, "dpdown");
    try pad(&kit, "dpdown");
    try expectEqualStrings("Count", kit.focus("settings"));
    try expectEqualStrings("Two", (try find(&kit, &nodes, "Count")).text);
    try pad(&kit, "south");
    try pad(&kit, "dpdown");
    try pad(&kit, "south");
    try expectEqual(@as(f64, 3), variable(&kit, "count").number);
    try pad(&kit, "dpdown");
    try pad(&kit, "dpright");
    const life = kit.session.world.entitiesWith(components.Health)[0];
    try expectEqual(@as(f32, 45), kit.session.world.getComponent(life, components.Health).?.current);
    try expectEqualStrings("easy 3 0.7 true Three", (try find(&kit, &nodes, "Shown")).text);
    // A variable that a slider or a list changed is one that changed: its rows ran.
    try expectEqual(@as(f64, 1), variable(&kit, "rowed").number);
}

test "ops.value: back closes the open list, then the window, and the game never pauses for it" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    try kit.show("settings");
    try kit.step(2);
    try click(&kit, try find(&kit, &nodes, "Count"));
    const instance = kit.session.screens.find("settings").?;
    try expect(instance.view.popup != null);
    try key(&kit, "Escape");
    try expectEqual(null, instance.view.popup);
    try expect(kit.shown("settings") and !kit.shown("pause"));
    try expectEqual(@as(f64, 2), variable(&kit, "count").number);
    try key(&kit, "Escape");
    try expect(!kit.shown("settings") and !kit.shown("pause"));
}

test "ops.value: a script hears what was chosen as what it is, and gives a widget another value" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    try kit.show("settings");
    try kit.step(2);
    try click(&kit, try find(&kit, &nodes, "Invert"));
    try expectEqualStrings("Invert=true (boolean)", variable(&kit, "heard").getText());
    try click(&kit, try find(&kit, &nodes, "Easy"));
    try expectEqualStrings("Easy=easy (string)", variable(&kit, "heard").getText());
    const told = variable(&kit, "told").number;

    var answer = try kit.session.ops().runLua(std.testing.allocator, .{ .source =
        \\local ok = zigame.ui.set_value("settings", "Music", 0.3) and zigame.ui.set_value("Count", 1)
        \\  and zigame.ui.set_value("settings", "Invert", false) and zigame.ui.set_value("settings", "Easy", "normal")
        \\return tostring(ok) .. " " .. zigame.ui.value("settings", "Music") .. " " .. zigame.ui.value("Count") .. " "
        \\  .. tostring(zigame.ui.value("Invert")) .. " " .. zigame.ui.value("Easy") .. " " .. tostring(zigame.ui.value("Column")) .. " "
        \\  .. tostring(zigame.ui.set_value("settings", "Nobody", 1))
    });
    defer answer.deinit();
    try expectEqualStrings("", answer.err);
    try expectEqualStrings("\"true 0.3 1 false normal nil false\"", answer.value_json);
    try kit.step(2);
    try expectEqualStrings("normal", variable(&kit, "difficulty").getText());
    // `change` is what a person does: a script that answers one never ends itself.
    try expectEqual(told, variable(&kit, "told").number);
}

test "ops.value: pages turn with the shoulder buttons, a page that goes gives way, and the focus is on what is there" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    try kit.show("book");
    try kit.step(2);
    try expectEqualStrings("Sort", kit.focus("book"));
    try expect(try isDrawn(&kit, &nodes, "BagPage") and !try isDrawn(&kit, &nodes, "MapPage"));
    // There is no quest yet, so there is no such page.
    try pad(&kit, "rightshoulder");
    try expect(try isDrawn(&kit, &nodes, "MapPage") and !try isDrawn(&kit, &nodes, "BagPage"));
    try expectEqualStrings("Zoom", kit.focus("book"));
    try pad(&kit, "rightshoulder");
    try expectEqualStrings("Sort", kit.focus("book"));

    _ = components.variables_mod.setNumber(&kit.session.world, "quests", 2);
    try kit.step(1);
    try pad(&kit, "rightshoulder");
    try expect(try isDrawn(&kit, &nodes, "QuestsPage"));
    _ = components.variables_mod.setNumber(&kit.session.world, "quests", 0);
    try kit.step(3);
    try expect(!try isDrawn(&kit, &nodes, "QuestsPage") and try isDrawn(&kit, &nodes, "BagPage"));
    // Ctrl+Tab is the keyboard's way.
    try kit.inject(.{ .kind = .key, .name = "Left Ctrl", .phase = .hold });
    try kit.step(1);
    try key(&kit, "Tab");
    try kit.inject(.{ .kind = .key, .name = "Left Ctrl", .phase = .release });
    try expect(try isDrawn(&kit, &nodes, "MapPage"));
}

test "ops.value: a tick box in a list's row is that row's, and the row says so everywhere" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    try kit.step(1);
    try kit.show("bag");
    try kit.step(3);
    try drawn(&kit, &nodes);
    var locks: [2]layout.Node = undefined;
    var many: usize = 0;
    for (nodes.items) |node| if (std.mem.eql(u8, node.name, "Lock") and node.kind == .toggle) {
        locks[many] = node;
        many += 1;
    };
    try expectEqual(@as(usize, 2), many);
    try expect(!locks[0].selected and locks[1].selected);
    try click(&kit, locks[0]);
    try expectEqualStrings("Lock=true (boolean) sword", variable(&kit, "heard").getText());
    try drawn(&kit, &nodes);
    for (nodes.items) |node| if (std.mem.eql(u8, node.name, "State")) try expectEqualStrings("true", node.text);
    try click(&kit, locks[1]);
    try expectEqualStrings("Lock=false (boolean) rope", variable(&kit, "heard").getText());
}

test "ops.value: a volume is heard while the knob is held, and written to the player's file when it is let go" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    try kit.show("settings");
    try kit.step(2);
    const way = (try find(&kit, &nodes, "Music")).fill_rect;
    try kit.inject(.{ .kind = .mouse_button, .name = "left", .phase = .hold, .x = way.x + way.w * 0.5, .y = way.y + way.h / 2 });
    try kit.step(3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), gameflow_ops.volumeShare(kit.session, "music"), 1e-5);
    try expect(kit.session.gameflow.has_moved);
    try kit.inject(.{ .kind = .mouse_button, .name = "left", .phase = .release });
    try kit.step(3);
    try expect(!kit.session.gameflow.has_moved);
}

test "ops.value: a slider says how large the scene is drawn, and a drop-down the frame rate it is drawn for" {
    var kit = try Kit.init(&(files ++ [_]kit_mod.File{.{ .path = "ui/picture.json", .text =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Picture","components":{"Screen":{"layer":"window"}}},
        \\{"id":1,"name":"Column","parent":0,"components":{"Panel":{"layout":"column","gap":10,"padding":0,"size":[600,900],"width_mode":"pixels","height_mode":"pixels"}}},
        \\{"id":2,"name":"Fine","parent":1,"components":{"Slider":{"bind":"setting.render_scale","step":0.5}}},
        \\{"id":3,"name":"Rate","parent":1,"components":{"Dropdown":{"bind":"setting.frame_rate","options":[{"label":"Off","value":"0"},{"label":"30","value":"30"},{"label":"60","value":"60"}]}}}]}
    }}));
    defer kit.deinit();
    try kit.session.ops().setRenderingSettings("{\"resolution\":{\"scale\":1,\"min_scale\":0.5}}");
    try kit.show("picture");
    try kit.step(2);
    // At its right end it is the most the game allows, and half way to the least one step to the left.
    try pad(&kit, "dpleft");
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), gameflow_ops.renderScale(kit.session), 1e-5);
    try expect(!kit.session.gameflow.has_moved);
    try pad(&kit, "dpdown");
    try pad(&kit, "south");
    try pad(&kit, "dpdown");
    try pad(&kit, "south");
    try expectEqual(@as(f32, 30), gameflow_ops.frameRate(kit.session));
    try expect(!gameflow_ops.chooseFrameRate(kit.session, 5) and !gameflow_ops.chooseFrameRate(kit.session, std.math.nan(f32)));
    try expectEqual(@as(f32, 30), gameflow_ops.frameRate(kit.session));
}

test "picture quality: a pad crosses between fixed maximum and Auto on a bound slider" {
    var kit = try Kit.init(&(files ++ [_]kit_mod.File{.{ .path = "ui/picture.json", .text =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Picture","components":{"Screen":{"layer":"window"}}},
        \\{"id":1,"name":"Scale","parent":0,"components":{"Slider":{"bind":"setting.render_scale","step":0.02}}}]}
    }}));
    defer kit.deinit();
    try kit.session.ops().setRenderingSettings(
        \\{"resolution":{"quality":"auto","min_scale":0.33,"frame_rate":60}}
    );
    try kit.show("picture");
    try kit.step(2);
    const progress = gameflow_ops.progressOf(kit.session);
    try pad(&kit, "dpleft");
    try expectEqual(@as(?f32, 1), progress.render_scale);
    try pad(&kit, "dpright");
    try expectEqual(null, progress.render_scale);
}

test "picture quality: with Auto on, keys keep to a slider's own ends and follow its knob when it is reversed" {
    var kit = try Kit.init(&(files ++ [_]kit_mod.File{
        .{ .path = "ui/upper.json", .text =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Upper","components":{"Screen":{"layer":"window"}}},
        \\{"id":1,"name":"Scale","parent":0,"components":{"Slider":{"bind":"setting.render_scale","min":0.5,"max":1,"step":0.1}}}]}
        },
        .{ .path = "ui/turned.json", .text =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Turned","components":{"Screen":{"layer":"window"}}},
        \\{"id":1,"name":"Scale","parent":0,"components":{"Slider":{"bind":"setting.render_scale","min":1,"max":0}}}]}
        },
    }));
    defer kit.deinit();
    try kit.session.ops().setRenderingSettings(
        \\{"resolution":{"quality":"auto","min_scale":0.33,"frame_rate":60}}
    );
    const progress = gameflow_ops.progressOf(kit.session);
    try kit.show("upper");
    try kit.step(2);
    for (0..9) |_| try pad(&kit, "dpleft");
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), gameflow_ops.bindingNumber(kit.session, "setting.render_scale").?, 1e-4);
    for (0..9) |_| try pad(&kit, "dpright");
    try expectEqual(null, progress.render_scale);
    try kit.session.ops().hideScreen(.{ .name = "upper" });

    // Its knob stands at the left for Auto, so right is less.
    try kit.show("turned");
    try kit.step(2);
    try pad(&kit, "dpright");
    try expectEqual(@as(?f32, 1), progress.render_scale);
    try pad(&kit, "dpright");
    try expect(progress.render_scale.? < 1);
    for (0..3) |_| try pad(&kit, "dpleft");
    try expectEqual(null, progress.render_scale);
}

test "ops.value: a widget bound to a name that is not there stays as it was and the log says why, once" {
    var kit = try Kit.init(&files ++ [_]kit_mod.File{.{ .path = "ui/wrong.json", .text =
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Wrong","components":{"Screen":{}}},
        \\{"id":1,"name":"Typo","parent":0,"components":{"Toggle":{"label":"Typo","bind":"inverrt"}}}]}
    }});
    defer kit.deinit();
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    try kit.show("wrong");
    try kit.step(2);
    for (0..3) |_| try pad(&kit, "south");
    try expect(!(try find(&kit, &nodes, "Typo")).selected);
    // (The log says it once: the name it was said of is remembered.)
    try expect(kit.session.screen_state.unknown_bind != 0);
}

/// A bar of actions that wants no script to look right: when a thing is ready is a value of
/// its row, and the clock does the rest.
const action_files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = gameScene(
        "\"Screens\":{\"screens\":[]},\"Script\":{\"path\":\"scripts/game.lua\"}," ++
            "\"Variables\":{\"vars\":[{\"name\":\"gold\",\"number\":100},{\"name\":\"said\",\"kind\":\"text\"}]}",
    ) },
    .{ .path = "scripts/game.lua", .text =
    \\local actions = { { id = "slash", cooldown = 2 }, { id = "guard", cooldown = 0.5 } }
    \\function on_start() zigame.ui.set_items("actions", actions) end
    \\zigame.on("ui_click", function(e)
    \\  local action = actions[e.row]
    \\  if (action.ready_at or 0) > zigame.time.elapsed() then return end
    \\  action.ready_at = zigame.time.elapsed() + action.cooldown
    \\  zigame.ui.update_item("actions", e.row, { ready_at = action.ready_at })
    \\end)
    },
    .{ .path = "ui/hud.json", .text =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Hud","components":{"Screen":{"captures_input":false,"pauses_world":false,"interactive":"pointer"}}},
    \\{"id":1,"name":"Actions","parent":0,"components":{"List":{"items":"actions","layout":"grid","gap":0,"size":[400,80]}}},
    \\{"id":2,"name":"Action","parent":1,"components":{"Panel":{"size":[80,80],"width_mode":"pixels","height_mode":"pixels"}}},
    \\{"id":3,"name":"Use","parent":2,"components":{"Button":{"size":[80,80],"reactions":[{"on":"click","do":"set_variable","target":"gold","value":"{gold - index * 10}"}]}}},
    \\{"id":4,"name":"Shade","parent":2,"components":{"Bar":{"shape":"sweep","source":"{item.ready_at - time}","max_source":"{item.cooldown}","size":[80,80]}}},
    \\{"id":5,"name":"Left","parent":2,"components":{"Text":{"text":"{item.ready_at - time:.1}"},"ShowWhen":{"when":"{item.ready_at - time} > 0"}}}]}
    },
    .{ .path = "ui/pause.json", .text = pause_json },
};

test "ops.value: a cooldown sweeps off its action by the game's clock, and stands still while the game does" {
    var kit = try Kit.init(&action_files);
    defer kit.deinit();
    try kit.show("hud");
    try kit.step(3);
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    // Nothing used yet: no shade, no number.
    try expectEqual(@as(f32, 0), (try find(&kit, &nodes, "Shade")).fill);
    try expect(!try isDrawn(&kit, &nodes, "Left"));

    try click(&kit, try find(&kit, &nodes, "Use"));
    try expectEqual(@as(f32, 90), @as(f32, @floatCast(variable(&kit, "gold").number)));
    const begun = try find(&kit, &nodes, "Shade");
    try expect(begun.fill > 0.9 and begun.fill < 1);
    try expectEqualStrings("1.9", (try find(&kit, &nodes, "Left")).text[0..3]);
    try kit.step(60);
    const half = try find(&kit, &nodes, "Shade");
    try std.testing.expectApproxEqAbs(begun.fill - 0.5, half.fill, 0.02);
    // Its piece begins where the hand is and ends at the top.
    for (nodes.items) |node| {
        if (node.part != .filled or node.row != half.row) continue;
        try std.testing.expectApproxEqAbs(1 - half.fill, node.turns[0], 0.001);
        try expectEqual(@as(f32, 1), node.turns[1]);
    }

    // A game that waits leaves the shade where it is.
    try kit.show("pause");
    try kit.step(45);
    try std.testing.expectApproxEqAbs(half.fill, (try find(&kit, &nodes, "Shade")).fill, 0.02);
    try kit.session.ops().hideScreen(.{ .name = "pause" });
    try kit.step(70);
    try expectEqual(@as(f32, 0), (try find(&kit, &nodes, "Shade")).fill);
    try expect(!try isDrawn(&kit, &nodes, "Left"));
}

/// A hero to look at from all sides: on a window over the running game, and on a screen that
/// takes all input.
const hero_scene = gameScene(
    "\"Script\":{\"path\":\"scripts/game.lua\"},\"Variables\":{\"vars\":[{\"name\":\"facing\",\"number\":25}," ++
        "{\"name\":\"heard\",\"kind\":\"text\",\"text\":\"\"},{\"name\":\"left_at\",\"kind\":\"text\",\"text\":\"\"}]}",
);
const hero_lua =
    \\zigame.on("ui_change", function(e) zigame.vars.set("heard", string.format("%s %g", e.widget, e.value)) end)
    \\zigame.on("ui_submit", function(e) zigame.vars.set("left_at", string.format("%s %g", e.widget, e.value)) end)
;
const hero_widgets =
    \\{"id":1,"name":"Doll","parent":0,"components":{"ModelView":{"entity":"Game","turnable":true,"bind":"facing","size":[400,600]}}},
    \\{"id":2,"name":"Statue","parent":0,"components":{"ModelView":{"model":"cube","anchor":"top_left","pivot":"top_left"}}}]}
;
const hero_files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = hero_scene },
    .{ .path = "scripts/game.lua", .text = hero_lua },
    .{ .path = "ui/window.json", .text = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Window\",\"components\":" ++
        "{\"Screen\":{\"layer\":\"window\",\"pauses_world\":false,\"captures_input\":false,\"interactive\":\"focus\"}}}," ++ hero_widgets },
    .{ .path = "ui/page.json", .text = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Page\",\"components\":{\"Screen\":{}}}," ++ hero_widgets },
};

fn facing(kit: *Kit) f64 {
    return variable(kit, "facing").number;
}

test "ops.value: a 3D model is turned with the mouse, the arrows and a pad's stick, and the game reads and hears how far" {
    for ([_][]const u8{ "window", "page" }) |screen| {
        errdefer std.debug.print("on the {s}\n", .{screen});
        var kit = try Kit.init(&hero_files);
        defer kit.deinit();
        var nodes: std.ArrayList(layout.Node) = .empty;
        defer nodes.deinit(std.testing.allocator);
        try kit.show(screen);
        try kit.step(2);
        const doll = try find(&kit, &nodes, "Doll");
        try expectEqual(@as(f64, 25), doll.value);
        const at = [2]f32{ doll.rect.x + doll.rect.w / 2, doll.rect.y + doll.rect.h / 2 };

        // Half a degree a pixel, heard on the way and said once it is let go.
        try kit.inject(.{ .kind = .mouse_move, .x = at[0], .y = at[1] });
        try kit.step(1);
        try kit.inject(.{ .kind = .mouse_button, .name = "left", .phase = .hold, .x = at[0], .y = at[1] });
        try kit.step(1);
        try kit.inject(.{ .kind = .mouse_move, .x = at[0] + 100, .y = at[1] });
        try kit.step(2);
        try expectEqual(@as(f64, 75), facing(&kit));
        try expectEqualStrings("Doll 75", variable(&kit, "heard").getText());
        try expectEqualStrings("", variable(&kit, "left_at").getText());
        try kit.inject(.{ .kind = .mouse_button, .name = "left", .phase = .release, .x = at[0] + 100, .y = at[1] });
        try kit.step(2);
        try expectEqualStrings("Doll 75", variable(&kit, "left_at").getText());

        // It has the focus now: an arrow is 15 degrees.
        try key(&kit, "Right");
        try expectEqual(@as(f64, 90), facing(&kit));
        try pad(&kit, "dpleft");
        try pad(&kit, "dpleft");
        try expectEqual(@as(f64, 60), facing(&kit));
        try expectEqualStrings("Doll 60", variable(&kit, "left_at").getText());

        // A stick turns it as long as it is pushed, and says so once it is let go. Over the
        // running game both sticks are the game's.
        const is_over_game = std.mem.eql(u8, screen, "window");
        try kit.inject(.{ .kind = .gamepad_axis, .name = "rightx", .value = 1 });
        try kit.step(10);
        try expectEqualStrings("Doll 60", variable(&kit, "left_at").getText());
        try kit.inject(.{ .kind = .gamepad_axis, .name = "rightx", .value = 0 });
        try kit.step(3);
        if (is_over_game) try expectEqual(@as(f64, 60), facing(&kit)) else try std.testing.expectApproxEqAbs(@as(f64, 90), facing(&kit), 3.01);
        var said: [32]u8 = undefined;
        try expectEqualStrings(try std.fmt.bufPrint(&said, "Doll {d}", .{facing(&kit)}), variable(&kit, "left_at").getText());
        try expectEqual(facing(&kit), (try find(&kit, &nodes, "Doll")).value);
    }
}

test "ops.value: a script turns a 3D model, also one that nobody can take hold of" {
    var kit = try Kit.init(&hero_files);
    defer kit.deinit();
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(std.testing.allocator);
    try kit.show("page");
    try kit.step(2);
    var answer = try kit.session.ops().runLua(std.testing.allocator, .{ .source =
        \\zigame.vars.set("facing", -90)
        \\local begun = zigame.ui.value("Statue")
        \\local taken = zigame.ui.set_value("page", "Statue", 180)
        \\return string.format("%g %s %g", begun, taken, zigame.ui.value("page", "Statue"))
    });
    defer answer.deinit();
    try expectEqualStrings("\"25 true 180\"", answer.value_json);
    try kit.step(1);
    try expectEqual(@as(f64, -90), (try find(&kit, &nodes, "Doll")).value);
    // Its back is its back, whichever way round it was said.
    try expectEqual(@as(f64, -180), (try find(&kit, &nodes, "Statue")).value);
    try expectEqual(@as(f32, -180), (try find(&kit, &nodes, "Statue")).model.?.yaw);
    // Nobody did that by hand, so nobody is told.
    try expectEqualStrings("", variable(&kit, "heard").getText());
}

test "ops.value: the measured screen says what each of them holds, and leaves out what is only drawn" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("settings");
    try kit.step(2);
    var said: std.ArrayList(u8) = .empty;
    defer said.deinit(std.testing.allocator);
    for ([_]bool{ false, true }) |detail| {
        const laid = try kit.session.ops().screenLayout(std.testing.allocator, .{ .screen = "settings", .width = 1920, .height = 1080, .detail = detail });
        defer @import("screen_ops.zig").freeScreenLayout(std.testing.allocator, laid);
        for (laid.findings) |finding| std.debug.print("{s}: {s}\n", .{ finding.widget, finding.detail });
        try expectEqual(@as(usize, 0), laid.findings.len);
        said.clearRetainingCapacity();
        var knobs: usize = 0;
        for (laid.widgets) |widget| {
            if (widget.value.len != 0) try said.print(std.testing.allocator, "{s}={s} ", .{ widget.name, widget.value });
            if (std.mem.eql(u8, widget.part, "knob")) knobs += 1;
        }
        try expectEqualStrings("Music=1 Fullscreen=false Invert=false Easy=normal Normal=normal Count=2 Life=40 ", said.items);
        try expect((knobs != 0) == detail);
    }
}
