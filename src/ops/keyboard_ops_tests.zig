//! The keyboard a pad types with, through a session that plays:
//! `src/ops/keyboard_ops.zig`.
const std = @import("std");
const Session = @import("ops.zig").Session;
const components = @import("../components/mod.zig");
const ui = @import("../ui/mod.zig");
const kit_mod = @import("screen_test_kit.zig");
const keyboard_ops = @import("keyboard_ops.zig");
const screen_ops = @import("screen_ops.zig");

const Kit = kit_mod.Kit;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const board = keyboard_ops.screen_name;

/// A game that counts its jumps and steps, with a pause menu on Start.
const scene = kit_mod.gameScene(
    "\"Screens\":{\"screens\":[{\"name\":\"pause\",\"path\":\"ui/pause.json\"}],\"pause_screen\":\"pause\"}," ++
        "\"Script\":{\"path\":\"scripts/game.lua\"}," ++
        "\"Variables\":{\"vars\":[{\"name\":\"walked\"},{\"name\":\"jumps\"},{\"name\":\"told\"},{\"name\":\"said\",\"kind\":\"text\",\"text\":\"\"}]}",
);
const game_lua =
    \\local function add(name, amount) zigame.vars.set(name, zigame.vars.get(name) + amount) end
    \\function on_update(self, dt)
    \\  if zigame.input.axis("Vertical") ~= 0 then add("walked", 1) end
    \\  if zigame.input.pressed("jump") then add("jumps", 1) end
    \\end
    \\zigame.on("ui_submit", function(e)
    \\  add("told", 1)
    \\  zigame.vars.set("said", e.widget .. ": " .. e.value)
    \\end)
;
const pause_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Pause","components":{"Screen":{}}},
    \\{"id":1,"name":"Resume","parent":0,"components":{"Button":{"label":"Resume","size":[200,60]}}}]}
;
const form_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Form","components":{"Screen":{}}},
    \\{"id":1,"name":"Column","parent":0,"components":{"Panel":{"layout":"column","gap":10,"size":[600,500],"width_mode":"pixels","height_mode":"pixels","anchor":"top","pivot":"top"}}},
    \\{"id":2,"name":"Name","parent":1,"components":{"TextField":{"placeholder":"Your name","max_length":40}}},
    \\{"id":3,"name":"Code","parent":1,"components":{"TextField":{"allow":"0-9","pattern":"\\d{4}"}}},
    \\{"id":4,"name":"Room","parent":1,"components":{"TextField":{"allow":"A-Z","password":true}}},
    \\{"id":5,"name":"Notes","parent":1,"components":{"TextField":{"multiline":true,"size":[420,120],"height_mode":"pixels"}}},
    \\{"id":6,"name":"Go","parent":1,"components":{"Button":{"label":"Go","size":[200,60]}}}]}
;
const chat_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Chat","components":{"Screen":{"pauses_world":false,"captures_input":false,"interactive":"focus","layer":"window"}}},
    \\{"id":1,"name":"Line","parent":0,"components":{"TextField":{"anchor":"top","pivot":"top","size":[500,0],"clear_on_submit":true}}}]}
;
const door_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Door","components":{"Screen":{}}},
    \\{"id":1,"name":"Column","parent":0,"components":{"Panel":{"layout":"column","gap":10,"size":[600,500],"width_mode":"pixels","height_mode":"pixels"}}},
    \\{"id":2,"name":"One","parent":1,"components":{"Button":{"label":"1","size":[80,60],"reactions":[{"on":"click","do":"type_text","target":"Code","value":"1"}]}}},
    \\{"id":3,"name":"Two","parent":1,"components":{"Button":{"label":"2","size":[80,60],"reactions":[{"on":"click","do":"type_text","target":"Code","value":"2"}]}}},
    \\{"id":4,"name":"Wipe","parent":1,"components":{"Button":{"label":"C","size":[80,60],"reactions":[{"on":"click","do":"type_key","target":"Code","value":"Clear"}]}}},
    \\{"id":5,"name":"Open","parent":1,"components":{"Button":{"label":"OK","size":[80,60],"reactions":[{"on":"click","do":"type_key","target":"Code","value":"Done"}]}}},
    \\{"id":6,"name":"Code","parent":1,"components":{"TextField":{"allow":"0-9","pattern":"\\d{4}","max_length":4,"clear_on_submit":true,"style":"code"}}}]}
;
const own_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Mine","components":{"Screen":{"layer":"hud"}}},
    \\{"id":1,"name":"Keys","parent":0,"components":{"Panel":{"layout":"column","gap":2,"size":[900,300],"width_mode":"pixels","height_mode":"pixels","anchor":"bottom","pivot":"bottom"}}},
    \\{"id":2,"name":"Row","parent":1,"components":{"Panel":{"layout":"row","gap":2,"size":[900,60],"width_mode":"pixels","height_mode":"pixels"}}},
    \\{"id":3,"name":"Key","parent":2,"components":{"Button":{"size":[50,50],"color":"#334455","reactions":[{"on":"click","do":"play_sound","value":"sounds/tick.wav"}]}}},
    \\{"id":4,"name":"Shift","parent":0,"components":{"Button":{"label":"^","color":"#112233","size":[80,50],"reactions":[{"on":"click","do":"type_key","value":"Shift"}]}}}]}
;

const files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = scene },
    .{ .path = "scripts/game.lua", .text = game_lua },
    .{ .path = "ui/pause.json", .text = pause_json },
    .{ .path = "ui/form.json", .text = form_json },
    .{ .path = "ui/chat.json", .text = chat_json },
    .{ .path = "ui/door.json", .text = door_json },
};

fn number(kit: *Kit, name: []const u8) f64 {
    const table = components.variables_mod.tableConst(&kit.session.world) orelse return -1;
    return if (table.get(name)) |found| found.number else -1;
}

fn words(kit: *Kit, name: []const u8) []const u8 {
    const table = components.variables_mod.tableConst(&kit.session.world) orelse return "?";
    return if (table.get(name)) |found| found.getText() else "?";
}

fn text(kit: *Kit, screen: []const u8, name: []const u8) []const u8 {
    const instance = kit.session.screens.find(screen) orelse return "?";
    const entity = ui.bindings.findByName(&instance.world, name) orelse return "?";
    const field = instance.view.fields.get(entity) orelse return "?";
    return field.edit.getText();
}

fn isIn(kit: *Kit, name: []const u8) bool {
    const instance = kit.session.screens.typingIn() orelse return false;
    return std.mem.eql(u8, instance.world.getName(instance.view.typing) orelse "", name);
}

fn pad(kit: *Kit, name: []const u8) !void {
    try kit.tap(.{ .kind = .gamepad_button, .name = name }, 2);
}

/// The key of the keyboard that says `label`, or a widget of it by its name.
fn keyOf(kit: *Kit, label: []const u8) !ui.layout.Entity {
    const instance = kit.session.screens.keyboard() orelse return error.NoKeyboard;
    if (ui.bindings.findByName(&instance.world, label)) |entity| return entity;
    const keys = ui.bindings.findByName(&instance.world, "Keys").?;
    for (instance.world.getChildren(keys).?) |row| for (instance.world.getChildren(row).?) |key| {
        const button = instance.world.getComponent(key, components.Button).?;
        if (std.mem.eql(u8, button.getLabel(), label)) return key;
    };
    std.debug.print("no key says \"{s}\"\n", .{label});
    return error.NoSuchKey;
}

/// The focus on a key, and A pressed.
fn press(kit: *Kit, label: []const u8) !void {
    const key = try keyOf(kit, label);
    kit.session.screens.keyboard().?.setFocus(key);
    try pad(kit, "south");
}

/// The form with a pad in the hands, and `field` opened with it.
fn openField(kit: *Kit, screen: []const u8, field: []const u8) !void {
    try pad(kit, "back");
    try kit.show(screen);
    try kit.step(2);
    const instance = kit.session.screens.find(screen).?;
    instance.setFocus(ui.bindings.findByName(&instance.world, field).?);
    try kit.step(1);
    try expect(kit.session.screens.keyboard() == null);
    try pad(kit, "south");
}

test "ops.keyboard: a field opened with a pad brings a keyboard, and the d-pad and A type with it" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try openField(&kit, "form", "Name");
    try expect(kit.shown(board) and isIn(&kit, "Name"));
    // It begins on the first letter, and what opened the field is no press on it.
    try expectEqualStrings("Key q", kit.focus(board));
    try expectEqualStrings("", text(&kit, "form", "Name"));
    try pad(&kit, "south");
    try pad(&kit, "dpright");
    try pad(&kit, "south");
    try pad(&kit, "dpdown");
    try pad(&kit, "south");
    try expectEqualStrings("qws", text(&kit, "form", "Name"));
    try expectEqualStrings("qws", text(&kit, board, "Echo"));
    // Off the left edge is the row's other end, off the top the lowest row.
    try expectEqualStrings("Key s", kit.focus(board));
    try pad(&kit, "dpleft");
    try pad(&kit, "dpleft");
    try expectEqualStrings("Key '", kit.focus(board));
    try pad(&kit, "dpright");
    try expectEqualStrings("Key a", kit.focus(board));
    try pad(&kit, "dpup");
    try pad(&kit, "dpup");
    try expectEqualStrings("Key 1", kit.focus(board));
    try pad(&kit, "dpup");
    try expectEqualStrings("Shift", kit.focus(board));
    // The stick walks it as well.
    try kit.inject(.{ .kind = .gamepad_axis, .name = "leftx", .value = 1 });
    try kit.step(2);
    try kit.inject(.{ .kind = .gamepad_axis, .name = "leftx", .value = 0 });
    try kit.step(2);
    try expectEqualStrings("Symbols", kit.focus(board));

    // B leaves the field, and nothing else: the form stays, with what was typed.
    try pad(&kit, "east");
    try expect(!kit.shown(board) and !isIn(&kit, "Name") and kit.shown("form"));
    try expectEqualStrings("qws", text(&kit, "form", "Name"));
    try expectEqualStrings("Name", kit.focus("form"));
}

test "ops.keyboard: the pad's own buttons erase, space, move, shift, turn the page and say done" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try openField(&kit, "form", "Name");
    try press(&kit, "a");
    try press(&kit, "b");
    try pad(&kit, "north");
    try press(&kit, "c");
    try expectEqualStrings("ab c", text(&kit, "form", "Name"));
    try pad(&kit, "leftshoulder");
    try pad(&kit, "leftshoulder");
    try pad(&kit, "west");
    try expectEqualStrings("a c", text(&kit, "form", "Name"));
    try pad(&kit, "rightshoulder");
    try pad(&kit, "leftstick");
    try press(&kit, "X");
    try press(&kit, "y");
    try expectEqualStrings("a Xyc", text(&kit, "form", "Name"));
    // A trigger pulled is one press, however long.
    try kit.inject(.{ .kind = .gamepad_axis, .name = "lefttrigger", .value = 1 });
    try kit.step(40);
    try kit.inject(.{ .kind = .gamepad_axis, .name = "lefttrigger", .value = 0 });
    try kit.step(2);
    try press(&kit, "?");
    try expectEqualStrings("a Xy?c", text(&kit, "form", "Name"));
    // Erasing goes on while it is held.
    try kit.tap(.{ .kind = .gamepad_button, .name = "west" }, 34);
    try expectEqualStrings("ac", text(&kit, "form", "Name"));

    // Start is done with it, and pauses nothing.
    try pad(&kit, "start");
    try expect(!kit.shown(board) and !isIn(&kit, "Name") and !kit.shown("pause"));
    try expectEqualStrings("Name: ac", words(&kit, "said"));
    try expectEqual(@as(f64, 1), number(&kit, "told"));
}

test "ops.keyboard: Shift is for one letter, twice for all of them" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try openField(&kit, "form", "Name");
    try press(&kit, "Shift");
    // The focus stays where it was as the letters change under it.
    try expectEqualStrings("Shift", kit.focus(board));
    const instance = kit.session.screens.keyboard().?;
    const shift = instance.world.getComponent(try keyOf(&kit, "Shift"), components.Button).?;
    try expectEqualStrings("accent", shift.getColor());
    // Its words are the ones that can be read on that.
    try expectEqualStrings(ui.contrast.readable(&kit.session.theme, "accent", "text", "background"), shift.getTextColor());
    try press(&kit, "R");
    try press(&kit, "o");
    try expectEqualStrings("Ro", text(&kit, "form", "Name"));
    try expectEqualStrings("", shift.getColor());
    try press(&kit, "Shift");
    try press(&kit, "Shift");
    try expectEqualStrings("Caps", shift.getLabel());
    try press(&kit, "X");
    try press(&kit, "Y");
    try pad(&kit, "north");
    try press(&kit, "Shift");
    try press(&kit, "z");
    try expectEqualStrings("RoXY z", text(&kit, "form", "Name"));
}

test "ops.keyboard: every key of every page types what it says" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try openField(&kit, "form", "Notes");
    const field = &kit.session.screens.find("form").?.view;
    for ([_]ui.keyboard.Page{ .letters, .symbols, .accents }) |page| {
        try expectEqual(page, kit.session.screen_state.keyboard.page);
        const instance = kit.session.screens.keyboard().?;
        const keys = ui.bindings.findByName(&instance.world, "Keys").?;
        field.typed().?.edit.chooseAll();
        try pad(&kit, "west");
        var expected: std.ArrayList(u8) = .empty;
        defer expected.deinit(allocator);
        // What is drawn on each is the very letter it types.
        const nodes = try screen_ops.screenNodes(kit.session, instance, 1920, 1080);
        for (instance.world.getChildren(keys).?) |row| for (instance.world.getChildren(row).?) |key| {
            const typed = instance.world.getComponent(key, components.Button).?.reactions[0].getValue();
            const index = ui.interact.indexOf(nodes, .{ .entity = key }) orelse return error.KeyNotDrawn;
            try expectEqualStrings(typed, nodes[index].text);
            try expected.appendSlice(allocator, typed);
        };
        try expect(std.unicode.utf8CountCodepoints(expected.items) catch 0 >= 40);
        for (instance.world.getChildren(keys).?) |row| for (instance.world.getChildren(row).?) |key| {
            instance.setFocus(key);
            try kit.tap(.{ .kind = .gamepad_button, .name = "south" }, 1);
        };
        try expectEqualStrings(expected.items, text(&kit, "form", "Notes"));
        try press(&kit, "Symbols");
    }
}

test "ops.keyboard: a field has only the keys it lets in" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try openField(&kit, "form", "Code");
    const instance = kit.session.screens.keyboard().?;
    const keys = ui.bindings.findByName(&instance.world, "Keys").?;
    try expectEqual(@as(usize, 1), instance.world.getChildren(keys).?.len);
    try expectEqual(@as(usize, 10), instance.world.getChildren(instance.world.getChildren(keys).?[0]).?.len);
    for ([_][]const u8{ "Shift", "Symbols", "Space" }) |name| {
        try expect(!instance.world.getComponent(try keyOf(&kit, name), components.Button).?.visible);
    }
    try expectEqualStrings("Key 1", kit.focus(board));
    try press(&kit, "4");
    // What is not right yet is not done, so the keyboard stays.
    try pad(&kit, "start");
    try expect(kit.shown(board) and isIn(&kit, "Code"));
    try press(&kit, "5");
    try press(&kit, "6");
    try press(&kit, "7");
    try press(&kit, "Done");
    try expect(!kit.shown(board));
    try expectEqualStrings("Code: 4567", words(&kit, "said"));

    // Capitals alone are there without Shift, and a password shows no letter.
    const form = kit.session.screens.find("form").?;
    form.setFocus(ui.bindings.findByName(&form.world, "Room").?);
    try pad(&kit, "south");
    try press(&kit, "Q");
    const own = kit.session.screens.keyboard().?;
    try expect(!own.world.getComponent(try keyOf(&kit, "Shift"), components.Button).?.visible);
    const nodes = try screen_ops.screenNodes(kit.session, own, 1920, 1080);
    for (nodes) |*node| {
        if (node.entity == try keyOf(&kit, "Echo")) try expect(std.mem.find(u8, node.text, "Q") == null);
    }
}

test "ops.keyboard: a key of the real keyboard puts it away, and the typing goes on" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try openField(&kit, "form", "Name");
    try press(&kit, "a");
    try kit.tap(.{ .kind = .key, .name = "B" }, 2);
    try expect(!kit.shown(board) and isIn(&kit, "Name"));
    try kit.inject(.{ .kind = .text, .name = "b" });
    try kit.step(1);
    try expectEqualStrings("ab", text(&kit, "form", "Name"));
    // The pad again, and it is back: that press only says so.
    try pad(&kit, "dpdown");
    try expect(kit.shown(board));
    try expectEqualStrings("Key q", kit.focus(board));
    try pad(&kit, "west");
    try expectEqualStrings("a", text(&kit, "form", "Name"));
}

test "ops.keyboard: the pointer presses its keys, and a press beside it is the pointer's" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try openField(&kit, "form", "Name");
    const instance = kit.session.screens.keyboard().?;
    const nodes = try screen_ops.screenNodes(kit.session, instance, 1920, 1080);
    const rect = nodes[ui.interact.indexOf(nodes, .{ .entity = try keyOf(&kit, "g") }).?].rect;
    try kit.tap(.{ .kind = .mouse_button, .name = "left", .x = rect.x + 20, .y = rect.y + 20 }, 2);
    try expectEqualStrings("g", text(&kit, "form", "Name"));
    try expect(kit.shown(board) and isIn(&kit, "Name"));
    // On the field itself: the mouse is what the hands are on, and typing goes on.
    const form = kit.session.screens.find("form").?;
    const under = try screen_ops.screenNodes(kit.session, form, 1920, 1080);
    const field = under[ui.interact.indexOf(under, .{ .entity = form.view.typing }).?].rect;
    try kit.tap(.{ .kind = .mouse_button, .name = "left", .x = field.x + 20, .y = field.y + 20 }, 2);
    try expect(!kit.shown(board) and isIn(&kit, "Name"));
}

test "ops.keyboard: over a running game the pad is the keyboard's, and the game plays on" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try openField(&kit, "chat", "Line");
    const jumps = number(&kit, "jumps");
    const frame = kit.session.frame;
    try expect(kit.shown(board));
    try press(&kit, "h");
    try press(&kit, "i");
    try kit.inject(.{ .kind = .gamepad_axis, .name = "lefty", .value = -1 });
    try kit.step(30);
    try kit.inject(.{ .kind = .gamepad_axis, .name = "lefty", .value = 0 });
    try kit.step(1);
    try expectEqual(@as(f64, 0), number(&kit, "walked"));
    try expectEqual(jumps, number(&kit, "jumps"));
    try expect(kit.session.frame > frame + 30);
    // Sent, the line is empty again and the keys are the game's.
    try pad(&kit, "start");
    try expectEqualStrings("Line: hi", words(&kit, "said"));
    try expectEqualStrings("", text(&kit, "chat", "Line"));
    try expect(!kit.shown(board) and kit.shown("chat") and !kit.shown("pause"));
    try kit.inject(.{ .kind = .gamepad_axis, .name = "lefty", .value = -1 });
    try kit.step(3);
    try expect(number(&kit, "walked") > 0);
}

test "ops.keyboard: it comes up where the field is not" {
    const low = files ++ [_]kit_mod.File{.{ .path = "ui/low.json", .text =
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"name":"Low","components":{"Screen":{}}},
        \\{"id":1,"name":"Upper","parent":0,"components":{"TextField":{"anchor":"top","pivot":"top","offset":[0,480]}}},
        \\{"id":2,"name":"Lower","parent":0,"components":{"TextField":{"anchor":"top","pivot":"top","offset":[0,540]}}}]}
    }};
    for ([_][2]u32{ .{ 1920, 1080 }, .{ 800, 600 } }) |size| {
        var kit = try Kit.initSized(&low, size[0], size[1]);
        defer kit.deinit();
        try openField(&kit, "low", "Upper");
        for ([_][]const u8{ "Upper", "Lower" }) |name| {
            try expect(isIn(&kit, name));
            const instance = kit.session.screens.keyboard().?;
            const keys = try screen_ops.screenNodes(kit.session, instance, size[0], size[1]);
            const sheet = keys[ui.interact.indexOf(keys, .{ .entity = ui.bindings.findByName(&instance.world, "Sheet").? }).?].rect;
            const under = kit.session.screens.find("low").?;
            const nodes = try screen_ops.screenNodes(kit.session, under, size[0], size[1]);
            const field = nodes[ui.interact.indexOf(nodes, .{ .entity = under.view.typing }).?].rect;
            try expect(field.bottom() <= sheet.y or field.y >= sheet.bottom());
            try expect(sheet.y >= 0 and sheet.bottom() <= @as(f32, @floatFromInt(size[1])));
            if (std.mem.eql(u8, name, "Lower")) break;
            try pad(&kit, "east");
            try pad(&kit, "dpdown");
            try pad(&kit, "south");
        }
    }
}

test "ops.keyboard: a window that goes takes the keyboard with it" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try openField(&kit, "chat", "Line");
    // In a network match its keys are this player's alone, and nobody else's action.
    const source = kit.session.input_source;
    kit.session.input_source = .network;
    try expect(screen_ops.ownMenu(kit.session) and !screen_ops.hasActions(kit.session));
    kit.session.input_source = source;
    try kit.session.ops().hideScreen(.{ .name = "chat" });
    try kit.step(1);
    try expect(!kit.shown(board));
    // By hand it cannot be had: it has nothing to type into.
    try std.testing.expectError(error.InvalidField, kit.show(board));
}

test "ops.keyboard: a door's keypad types into a field nobody opened" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try pad(&kit, "back");
    try kit.show("door");
    try kit.step(2);
    const door = kit.session.screens.find("door").?;
    const presses = [_][]const u8{ "One", "Two", "Wipe", "Two", "Two", "One", "One", "One" };
    for (presses) |name| {
        door.setFocus(ui.bindings.findByName(&door.world, name).?);
        try pad(&kit, "south");
    }
    // Four and no more.
    try expectEqualStrings("2211", text(&kit, "door", "Code"));
    try expect(!kit.shown(board));
    door.setFocus(ui.bindings.findByName(&door.world, "Open").?);
    try pad(&kit, "south");
    try expectEqualStrings("Code: 2211", words(&kit, "said"));
    try expectEqualStrings("", text(&kit, "door", "Code"));
    // Too short is not sent.
    door.setFocus(ui.bindings.findByName(&door.world, "One").?);
    try pad(&kit, "south");
    door.setFocus(ui.bindings.findByName(&door.world, "Open").?);
    try pad(&kit, "south");
    try expectEqual(@as(f64, 1), number(&kit, "told"));
    try expectEqualStrings("1", text(&kit, "door", "Code"));
}

/// Where the caret of a screen's field is, in the window as it is.
fn caretOf(kit: *Kit, instance: *ui.Instance) !ui.layout.Rect {
    for (try screen_ops.screenNodes(kit.session, instance, kit.session.ui_width, kit.session.ui_height)) |node| if (node.part == .caret) return node.rect;
    return error.NoCaret;
}

test "ops.keyboard: in a narrow window that shows everything smaller the key for up goes one line up" {
    var kit = try Kit.initSized(&files, 390, 844);
    defer kit.deinit();
    // What is cut into lines is as small as it is painted: 1200 pixels in 390.
    try kit.session.ops().setTheme(.{ .json = "{\"min_width\":1200}" });
    try openField(&kit, "form", "Notes");
    const form = kit.session.screens.find("form").?;
    keyboard_ops.typeRow(kit.session, &form.world, "Notes", "Milk and eggs and bread and salt and flour and butter", false);
    try kit.step(1);
    const low = try caretOf(&kit, form);
    keyboard_ops.typeRow(kit.session, &form.world, "Notes", "Up", true);
    try kit.step(1);
    const high = try caretOf(&kit, form);
    try std.testing.expectApproxEqAbs(low.h, low.y - high.y, 1);
    try expect(@abs(high.x - low.x) < low.h);
}

test "ops.keyboard: a game's own keyboard screen is filled with the keys" {
    const own_files = files ++ [_]kit_mod.File{
        .{ .path = "ui/on_screen_keyboard.json", .text = own_json },
        .{ .path = "strings.json", .text = "{\"keyboard.letters\":\"de\",\"keyboard.done\":\"Fertig\",\"keyboard.shift\":\"Gross\"}" },
    };
    var kit = try Kit.init(&own_files);
    defer kit.deinit();
    try openField(&kit, "form", "Name");
    const instance = kit.session.screens.keyboard().?;
    try expectEqualStrings("Mine", instance.world.getName(ui.layout.rootOf(&instance.world).?).?);
    // Over everything, whatever its file says, and it stops nothing by itself.
    try expect(instance.layer == .overlay and instance.captures_input and !instance.pauses_world);
    const key = instance.world.getComponent(try keyOf(&kit, "ü"), components.Button).?;
    try expectEqual(@as(f32, 50), key.size[0]);
    try expectEqualStrings("#334455", key.getColor());
    // Its sound stays on every key, beside what it types.
    try expectEqual(@as(u8, 2), key.reaction_count);
    try expectEqualStrings("sounds/tick.wav", key.reactions[0].getValue());
    try press(&kit, "Shift");
    try press(&kit, "Ü");
    const shift = instance.world.getComponent(try keyOf(&kit, "Shift"), components.Button).?;
    try expectEqualStrings("Gross", shift.getLabel());
    try expectEqualStrings("#112233", shift.getColor());
    try press(&kit, "ß");
    try expectEqualStrings("Üß", text(&kit, "form", "Name"));
}

test "ops.keyboard: it fits every window, and nothing in it is cut or overlaps" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    for ([_][2]u32{ .{ 800, 600 }, .{ 1920, 1080 }, .{ 3440, 1440 }, .{ 3840, 2160 } }) |size| {
        const laid = try kit.session.ops().screenLayout(allocator, .{ .screen = board, .width = size[0], .height = size[1] });
        defer Session.freeScreenLayout(allocator, laid);
        for (laid.findings) |finding| std.debug.print("{d}x{d}: {s}\n", .{ size[0], size[1], finding.detail });
        try expectEqual(@as(usize, 0), laid.findings.len);
        var keys: usize = 0;
        for (laid.widgets) |widget| {
            if (!std.mem.eql(u8, widget.kind, "Button")) continue;
            keys += 1;
            try expect(widget.x >= 0 and widget.y >= 0 and widget.x + widget.w <= @as(f32, @floatFromInt(size[0])) and widget.y + widget.h <= @as(f32, @floatFromInt(size[1])));
        }
        try expect(keys > 40);
    }
}
