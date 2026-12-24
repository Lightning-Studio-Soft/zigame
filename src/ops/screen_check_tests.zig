//! Whole games checked screen by screen: `screen_check.zig`.
const std = @import("std");
const Dir = std.Io.Dir;
const api = @import("api.zig");
const kit_mod = @import("screen_test_kit.zig");
const ops_mod = @import("ops.zig");
const templates = @import("../project/templates.zig");
const Session = ops_mod.Session;

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Everything a check says, a line each.
fn said(session: *Session, arena: std.mem.Allocator, request: api.ScreenCheckRequest) ![]const u8 {
    const checked = try session.ops().screenCheck(allocator, request);
    defer Session.freeScreenCheck(allocator, checked);
    var out: std.ArrayList(u8) = .empty;
    for (checked.faults) |fault| {
        try out.print(arena, "{s} {s} {s} {s}", .{ fault.severity, fault.screen, fault.rule, fault.widget });
        if (fault.others != 0) try out.print(arena, " and {d} more", .{fault.others});
        try out.print(arena, ": {s} -> {s}", .{ fault.message, fault.fix });
        if (fault.where.len != 0) try out.print(arena, " ({s})", .{fault.where});
        try out.append(arena, '\n');
    }
    for (checked.notes) |note| try out.print(arena, "note {s}\n", .{note});
    return std.mem.trimEnd(u8, out.items, "\n");
}

fn expectSaid(kit: *Kit, request: api.ScreenCheckRequest, expected: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    try expectEqualStrings(expected, try said(kit.session, arena_state.allocator(), request));
}

const scene = kit_mod.gameScene(
    \\"Screens":{"screens":[{"name":"shop"}]},"Script":{"path":"scripts/game.lua"},"Variables":{"vars":[{"name":"gold","number":1200}]}
);
const game_lua =
    \\function on_start(self)
    \\  local goods = {}
    \\  for index = 1, 40 do goods[index] = { id = index, name = "Thing " .. index, price = index * 10 } end
    \\  zigame.ui.set_items("goods", goods)
    \\end
;
/// A shop: a list with its rows from a script, a button that is as wide as its English
/// words, and a way out.
const shop =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Shop","components":{"Screen":{}}},
    \\{"id":1,"name":"Box","parent":0,"components":{"Panel":{"layout":"column","justify":"start","gap":12,"size":[640,560],"width_mode":"pixels","height_mode":"pixels"}}},
    \\{"id":2,"name":"Goods","parent":1,"components":{"List":{"items":"goods","select":"one","row_height":48,"size":[100,380],"width_mode":"percent","height_mode":"pixels"}}},
    \\{"id":3,"name":"Name","parent":2,"components":{"Text":{"text":"{item.name} for {item.price}","size":[90,40],"height_mode":"pixels"}}},
    \\{"id":4,"name":"Buy","parent":1,"components":{"Button":{"label":"@buy","size":[190,60]}}},
    \\{"id":5,"name":"Leave","parent":1,"components":{"Button":{"label":"@leave","size":[260,60],"reactions":[{"on":"click","do":"hide_screen"}]}}}]}
;

test "ops.screen_check: a screen is looked at in every language the game speaks, and told where a line is too long" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = scene },
        .{ .path = "scripts/game.lua", .text = game_lua },
        .{ .path = "ui/shop.json", .text = shop },
        .{ .path = "strings.json", .text = "{\"buy\":\"Buy it for me\",\"leave\":\"Leave\"}" },
        .{ .path = "strings.de.json", .text = "{\"buy\":\"Das hier jetzt kaufen\",\"leave\":\"Gehen\"}" },
    });
    defer kit.deinit();
    try expectSaid(&kit, .{ .screen = "shop" },
        \\error shop clipped Buy: "Das hier jetzt kaufen" is 273 px wide and has 190 -> in its Button: "width_mode": "fit", or "size": [280, 60] (in de, long)
    );
    // In English alone there is nothing wrong with it.
    try expectSaid(&kit, .{ .screen = "shop", .language = "en" }, "");

    const checked = try kit.session.ops().screenCheck(allocator, .{ .screen = "shop" });
    defer Session.freeScreenCheck(allocator, checked);
    try expectEqual(@as(usize, 1), checked.screens.len);
    try expectEqual(@as(usize, 4), checked.sizes.len);
    try expectEqual(@as(usize, 3), checked.languages.len);
    try expectEqualStrings("en", checked.languages[0]);
    try expectEqualStrings("de", checked.languages[1]);
    try expectEqualStrings("long", checked.languages[2]);
}

test "ops.screen_check: every screen is looked at once, whether a scene lists it or not, and a list that had no rows is named" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[{\"name\":\"shop\"}]}") },
        .{ .path = "scenes/other.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[{\"name\":\"shop\"},{\"name\":\"map\",\"path\":\"ui/world_map.json\"}]}") },
        .{ .path = "ui/shop.json", .text = shop },
        .{ .path = "ui/world_map.json", .text = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Map\",\"components\":{\"Screen\":{\"captures_input\":false}}}]}" },
        .{ .path = "strings.json", .text = "{\"buy\":\"Buy\",\"leave\":\"Leave\"}" },
    });
    defer kit.deinit();
    const checked = try kit.session.ops().screenCheck(allocator, .{});
    defer Session.freeScreenCheck(allocator, checked);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(allocator);
    for (checked.screens) |screen| try names.print(allocator, "{s} ", .{screen});
    // `map` is the file `world_map`: once, by the name its scene gives it.
    try expectEqualStrings("shop map game_over hud pause title ", names.items);
    try expectEqual(@as(usize, 1), checked.notes.len);
    try expectEqualStrings("shop: Goods shows the table \"goods\", which had no rows here, so what a row looks like was not looked at", checked.notes[0]);
}

test "ops.screen_check: a screen whose file cannot be read is an error that says what is wrong with it" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[{\"name\":\"shop\"},{\"name\":\"map\",\"path\":\"ui/world_map.json\"}]}") },
        .{ .path = "ui/shop.json", .text = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Shop\",\"components\":{\"Screen\":{}}},{\"id\":1,\"name\":\"Price\",\"parent\":0,\"components\":{\"Text\":{\"align\":\"right\"}}}]}" },
    });
    defer kit.deinit();
    try expectSaid(&kit, .{ .screen = "shop" }, "error shop broken shop: it never comes up: Text has no field \"align\" -> mend that in ui/shop.json and check again: nothing else of it was looked at");
    try expectSaid(&kit, .{ .screen = "map" }, "error map broken map: it never comes up: there is no such file -> make ui/world_map.json, or take its row out of the scene's \"Screens\"");
}

test "ops.screen_check: a screen that takes the player's keys and offers no way out is a dead end, until something leads away" {
    const trap = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Trap\",\"components\":{\"Screen\":{}}},{\"id\":1,\"name\":\"Well\",\"parent\":0,\"components\":{\"Button\":{\"label\":\"Well?\"}}}]}";
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[{\"name\":\"trap\"}]}") },
        .{ .path = "ui/trap.json", .text = trap },
    });
    defer kit.deinit();
    try expectSaid(&kit, .{ .screen = "trap" }, "error trap dead_end Trap: it takes the player's keys, and nothing on it leads away: " ++
        "no hide_screen, load_scene, start_level, leave_level or quit_game, and no script names it -> " ++
        "a Button with \"reactions\": [{\"on\": \"click\", \"do\": \"hide_screen\", \"target\": \"trap\"}], or in its Screen \"captures_input\": false");
    // A script that names it may take it down.
    try kit.save("scripts/trap.lua", "zigame.on(\"ui_click\", function(event) zigame.ui.hide('trap') end)");
    try expectSaid(&kit, .{ .screen = "trap" }, "");
}

test "ops.screen_check: the button that pauses the game leaves its pause screen, whatever is on it" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[{\"name\":\"rest\"}],\"pause_screen\":\"rest\"}") },
        .{ .path = "ui/rest.json", .text = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Rest\",\"components\":{\"Screen\":{}}},{\"id\":1,\"name\":\"Said\",\"parent\":0,\"components\":{\"Text\":{\"text\":\"A short rest\"}}}]}" },
    });
    defer kit.deinit();
    try expectSaid(&kit, .{ .screen = "rest" }, "");
}

test "ops.screen_check: a list whose table is there and has no rows is named like one whose table is not there" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = scene },
        .{ .path = "scripts/game.lua", .text = "function on_start(self) zigame.ui.set_items(\"goods\", {}) end" },
        .{ .path = "ui/shop.json", .text = shop },
        .{ .path = "strings.json", .text = "{\"buy\":\"Buy\",\"leave\":\"Leave\"}" },
    });
    defer kit.deinit();
    try expectSaid(&kit, .{ .screen = "shop" }, "note shop: Goods shows the table \"goods\", which had no rows here, so what a row looks like was not looked at");
}

test "ops.screen_check: each page of its tabs is looked at, and each list a drop-down opens" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[{\"name\":\"options\"}]}") },
        .{ .path = "ui/options.json", .text =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Options","components":{"Screen":{}}},
        \\{"id":1,"name":"Box","parent":0,"components":{"Panel":{"layout":"column","justify":"start","gap":12,"size":[700,600],"width_mode":"pixels","height_mode":"pixels"}}},
        \\{"id":2,"name":"Pages","parent":1,"components":{"Tabs":{"bind":"screen.page","value":"sound","tabs":[{"label":"Sound","value":"sound"},{"label":"Picture","value":"picture"}]}}},
        \\{"id":3,"name":"Loud","parent":1,"components":{"Slider":{},"ShowWhen":{"when":"{screen.page} = sound"}}},
        \\{"id":4,"name":"Fine","parent":1,"components":{"Dropdown":{"options":[{"label":"Low","value":"low"},{"label":"As fine as this machine can make it with everything on","value":"high"}],"value":"low"},"ShowWhen":{"when":"{screen.page} = picture"}}},
        \\{"id":5,"name":"Small","parent":1,"components":{"Button":{"label":"?","size":[20,20]},"ShowWhen":{"when":"{screen.page} = picture"}}},
        \\{"id":6,"name":"Done","parent":1,"components":{"Button":{"label":"Done","reactions":[{"on":"click","do":"hide_screen"}]}}}]}
        },
    });
    defer kit.deinit();
    try expectSaid(&kit, .{ .screen = "options", .sizes = &.{.{ 1920, 1080 }}, .language = "en" },
        \\error options clipped Small: "?" is 28 px tall and has 20 -> in its Button: "height_mode": "fit", or "size": [20, 30]
        \\error options clipped Fine: its line "As fine as this machine can make it with…" is 748 px wide and has 308 -> in its Dropdown: a smaller "text_size", or shorter words
        \\warning options hit_target Small: is 20 x 20 pixels on the screen there, and a finger needs 24 x 24 -> in its Button: "size": [24, 24]
    );
}

test "ops.screen_check: the list a drop-down opens is looked at in every language, not in the first alone" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[{\"name\":\"options\"}]}") },
        .{ .path = "ui/options.json", .text =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Options","components":{"Screen":{}}},
        \\{"id":1,"name":"Box","parent":0,"components":{"Panel":{"layout":"column","justify":"start","gap":12,"size":[700,600],"width_mode":"pixels","height_mode":"pixels"}}},
        \\{"id":2,"name":"Fine","parent":1,"components":{"Dropdown":{"options":[{"label":"@low","value":"low"},{"label":"@high","value":"high"}],"value":"low"}}},
        \\{"id":3,"name":"Done","parent":1,"components":{"Button":{"label":"@done","reactions":[{"on":"click","do":"hide_screen"}]}}}]}
        },
        .{ .path = "strings.json", .text = "{\"low\":\"Low\",\"high\":\"High\",\"done\":\"Done\"}" },
        .{ .path = "strings.de.json", .text = "{\"low\":\"Niedrig\",\"high\":\"So fein, wie dieses Gerät es mit allem zusammen zeigen kann\",\"done\":\"Fertig\"}" },
    });
    defer kit.deinit();
    const checked = try kit.session.ops().screenCheck(allocator, .{ .screen = "options", .sizes = &.{.{ 1920, 1080 }} });
    defer Session.freeScreenCheck(allocator, checked);
    try expectEqual(@as(usize, 1), checked.faults.len);
    const fault = checked.faults[0];
    try expectEqualStrings("clipped", fault.rule);
    try expectEqualStrings("Fine", fault.widget);
    try expect(std.mem.startsWith(u8, fault.message, "its line \"So fein, wie dieses"));
    try expectEqualStrings("in de", fault.where);
}

test "ops.screen_check: a game that says how narrow its window may be is looked at on a phone too" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[]}") },
    });
    defer kit.deinit();
    const wide = try kit.session.ops().screenCheck(allocator, .{ .screen = "title" });
    defer Session.freeScreenCheck(allocator, wide);
    try expectEqual(@as(usize, 4), wide.sizes.len);
    try kit.session.ops().setTheme(.{ .json = "{\"min_width\":900}" });
    const narrow = try kit.session.ops().screenCheck(allocator, .{ .screen = "title" });
    defer Session.freeScreenCheck(allocator, narrow);
    try expectEqual(@as(usize, 5), narrow.sizes.len);
    try expectEqual([2]u32{ 390, 844 }, narrow.sizes[4]);
}

test "ops.screen_check: what cannot be looked at is refused by name" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = kit_mod.gameScene("\"Screens\":{\"screens\":[]}") },
    });
    defer kit.deinit();
    const ops = kit.session.ops();
    try std.testing.expectError(error.NotFound, ops.screenCheck(allocator, .{ .screen = "nowhere" }));
    try std.testing.expectError(error.NotFound, ops.screenCheck(allocator, .{ .language = "de" }));
    try std.testing.expectError(error.InvalidField, ops.screenCheck(allocator, .{ .sizes = &.{.{ 0, 600 }} }));
    try std.testing.expectError(error.InvalidField, ops.screenCheck(allocator, .{ .sizes = &.{.{ 1920, 40000 }} }));
    const many: [17][2]u32 = @splat(.{ 800, 600 });
    try std.testing.expectError(error.InvalidField, ops.screenCheck(allocator, .{ .sizes = &many }));
}

test "ops.screen_check: the game that is open, its screens and the player's files are as they were" {
    var kit = try Kit.init(&.{
        .{ .path = "scenes/main.json", .text = scene },
        // One that saves the moment it begins, as an autosave does, and throws the one before away.
        .{ .path = "scripts/game.lua", .text =
        \\function on_start(self)
        \\  zigame.ui.set_items("goods", { { id = 1, name = "Rope", price = 5 } })
        \\  zigame.save.write("auto")
        \\  zigame.save.delete("before")
        \\end
        },
        .{ .path = "ui/shop.json", .text = shop },
        .{ .path = "strings.json", .text = "{\"buy\":\"Buy\",\"leave\":\"Leave\"}" },
    });
    defer kit.deinit();
    try kit.show("shop");
    try kit.step(3);
    const io = std.testing.io;
    const names = [_][]const u8{ "auto.json", "before.json" };
    for (names) |name| {
        const saved = try std.fs.path.join(allocator, &.{ kit.root, "saves", name });
        defer allocator.free(saved);
        try Dir.cwd().writeFile(io, .{ .sub_path = saved, .data = "the player's own" });
    }
    const digest = kit.session.stateDigest();
    const width = kit.session.ui_width;

    const checked = try kit.session.ops().screenCheck(allocator, .{});
    defer Session.freeScreenCheck(allocator, checked);
    for (names) |name| {
        const saved = try std.fs.path.join(allocator, &.{ kit.root, "saves", name });
        defer allocator.free(saved);
        const text = try Dir.cwd().readFileAlloc(io, saved, allocator, .limited(1 << 16));
        defer allocator.free(text);
        try expectEqualStrings("the player's own", text);
    }
    try expectEqual(digest, kit.session.stateDigest());
    try expectEqual(width, kit.session.ui_width);
    try expectEqual(.playing, kit.session.play_state);
    try expect(kit.shown("shop"));
    try expectEqualStrings("Buy", kit.focus("shop"));
}

test "ops.screen_check: the screens every new project and every example begin with have nothing wrong with them" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var wrong: std.ArrayList(u8) = .empty;
    for (templates.all ++ templates.examples) |template| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        defer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, template.name, "Checked", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        defer session.deinit();
        try session.loadDefaultScene();
        const text = try said(session, arena, .{});
        if (text.len != 0) try wrong.print(arena, "{s}\n{s}\n", .{ template.name, text });
    }
    try expectEqualStrings("", wrong.items);
}
