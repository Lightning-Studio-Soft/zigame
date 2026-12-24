//! The keyboard and a field, through a session that plays: `src/ops/typing_ops.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const harness = @import("../harness/harness.zig");
const kit_mod = @import("screen_test_kit.zig");
const log = @import("../util/log.zig");
const timeline_control = @import("../story/timeline_control.zig");
const typing_ops = @import("typing_ops.zig");

const Kit = kit_mod.Kit;
const gameScene = kit_mod.gameScene;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A game that counts the steps it is told to take, and opens its chat with T.
const scene = gameScene(
    "\"Screens\":{\"screens\":[{\"name\":\"pause\",\"path\":\"ui/pause.json\"}],\"pause_screen\":\"pause\"}," ++
        "\"Script\":{\"path\":\"scripts/game.lua\"}," ++
        "\"Variables\":{\"vars\":[{\"name\":\"walked\"},{\"name\":\"jumps\"},{\"name\":\"shots\"},{\"name\":\"heard\"},{\"name\":\"changes\"},{\"name\":\"said\",\"kind\":\"text\",\"text\":\"\"},{\"name\":\"row_said\",\"kind\":\"text\",\"text\":\"\"}]}",
);
const game_lua =
    \\local function add(name, amount) zigame.vars.set(name, zigame.vars.get(name) + amount) end
    \\function on_update(self, dt)
    \\  if zigame.input.axis("Vertical") ~= 0 or zigame.input.down("W") then add("walked", 1) end
    \\  if zigame.input.pressed("jump") then add("jumps", 1) end
    \\  if zigame.input.pressed("fire") then add("shots", 1) end
    \\  if zigame.input.pressed("T") then
    \\    zigame.ui.show("chat")
    \\    zigame.ui.set_focus("chat", "Line")
    \\  end
    \\end
    \\zigame.on("ui_change", function(e)
    \\  add("changes", 1)
    \\  if e.value == "fill" then zigame.ui.set_text(e.screen, e.widget, "Ada\nLovelace") end
    \\  if e.value == "hide" then zigame.ui.set_visible(e.screen, e.widget, false) end
    \\end)
    \\zigame.on("ui_submit", function(e)
    \\  add("heard", 1)
    \\  zigame.vars.set("said", e.widget .. ": " .. e.value .. " /" .. (zigame.ui.get_text(e.screen, e.widget) or "none"))
    \\end)
;
const chat_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Chat","components":{"Screen":{"pauses_world":false,"captures_input":false,"interactive":"pointer","layer":"window"}}},
    \\{"id":1,"name":"Box","parent":0,"components":{"Panel":{"anchor":"bottom_left","pivot":"bottom_left","size":[600,300],"width_mode":"pixels","height_mode":"pixels"}}},
    \\{"id":2,"name":"Line","parent":1,"components":{"TextField":{"anchor":"bottom_left","pivot":"bottom_left","size":[500,0],"clear_on_submit":true,"reactions":[{"on":"submit","do":"set_variable","target":"row_said","value":"I say {Line.value}"}]}}}]}
;
const pause_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Pause","components":{"Screen":{}}},
    \\{"id":1,"name":"Resume","parent":0,"components":{"Button":{"label":"Resume","size":[200,60]}}}]}
;
const login_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Login","components":{"Screen":{}}},
    \\{"id":1,"name":"Column","parent":0,"components":{"Panel":{"layout":"column","gap":10,"size":[600,500],"width_mode":"pixels","height_mode":"pixels"}}},
    \\{"id":2,"name":"Name","parent":1,"components":{"TextField":{"placeholder":"Your name","pattern":"\\w{3,16}"}}},
    \\{"id":3,"name":"Secret","parent":1,"components":{"TextField":{"password":true}}},
    \\{"id":4,"name":"Go","parent":1,"components":{"Button":{"label":"Go","size":[200,60]}}},
    \\{"id":5,"name":"Shown","parent":1,"components":{"Text":{"text":"{Name.length} letters, {Name.valid}: {Name.value}","size":[100,40],"height_mode":"pixels"}}}]}
;
const shop_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Shop","components":{"Screen":{}}},
    \\{"id":1,"name":"Column","parent":0,"components":{"Panel":{"layout":"column","gap":10,"size":[600,800],"width_mode":"pixels","height_mode":"pixels"}}},
    \\{"id":2,"name":"Search","parent":1,"components":{"TextField":{"placeholder":"Search"}}},
    \\{"id":3,"name":"Wares","parent":1,"components":{"List":{"items":"data/wares.json","filter":"name ~ {Search.value}","size":[500,500]}}},
    \\{"id":4,"name":"Row","parent":3,"components":{"Panel":{"size":[100,40],"height_mode":"pixels"}}},
    \\{"id":5,"name":"Ware","parent":4,"components":{"Text":{"text":"{item.name}"}}}]}
;

const files = [_]kit_mod.File{
    .{ .path = "scenes/main.json", .text = scene },
    .{ .path = "scripts/game.lua", .text = game_lua },
    .{ .path = "ui/chat.json", .text = chat_json },
    .{ .path = "ui/pause.json", .text = pause_json },
    .{ .path = "ui/login.json", .text = login_json },
    .{ .path = "ui/shop.json", .text = shop_json },
    .{ .path = "data/wares.json", .text = "[{\"name\":\"Iron sword\"},{\"name\":\"Steel sword\"},{\"name\":\"Apple\"},{\"name\":\"Rope\"}]" },
};

fn number(kit: *Kit, name: []const u8) f64 {
    const table = components.variables_mod.tableConst(&kit.session.world) orelse return -1;
    return if (table.get(name)) |found| found.number else -1;
}

fn words(kit: *Kit, name: []const u8) []const u8 {
    const table = components.variables_mod.tableConst(&kit.session.world) orelse return "?";
    return if (table.get(name)) |found| found.getText() else "?";
}

/// What stands in a field of a screen that is up.
fn text(kit: *Kit, screen: []const u8, name: []const u8) []const u8 {
    const instance = kit.session.screens.find(screen) orelse return "?";
    for (instance.view.fields.keys(), instance.view.fields.values()) |entity, field| {
        if (std.mem.eql(u8, instance.world.getName(entity) orelse "", name)) return field.edit.getText();
    }
    return "?";
}

/// Whether `name` is the field that is typed in.
fn isIn(kit: *Kit, name: []const u8) bool {
    const instance = kit.session.screens.typingIn() orelse return false;
    return std.mem.eql(u8, instance.world.getName(instance.view.typing) orelse "", name);
}

fn click(kit: *Kit, x: f32, y: f32) !void {
    try kit.tap(.{ .kind = .mouse_button, .name = "left", .x = x, .y = y }, 2);
}

fn key(kit: *Kit, name: []const u8) !void {
    try kit.tap(.{ .kind = .key, .name = name }, 2);
}

/// A key while Ctrl is down.
fn control(kit: *Kit, name: []const u8) !void {
    try kit.inject(.{ .kind = .key, .name = "Left Ctrl", .phase = .hold });
    try kit.step(1);
    try key(kit, name);
    try kit.inject(.{ .kind = .key, .name = "Left Ctrl", .phase = .release });
    try kit.step(2);
}

fn write(kit: *Kit, letters: []const u8) !void {
    try kit.inject(.{ .kind = .text, .name = letters });
    try kit.step(1);
}

test "ops.typing: while somebody types, the keyboard is the field's and not the game's" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("chat");
    try kit.step(2);
    try kit.inject(.{ .kind = .key, .name = "W", .phase = .hold });
    try kit.step(5);
    try expectEqual(@as(f64, 5), number(&kit, "walked"));
    try kit.inject(.{ .kind = .key, .name = "W", .phase = .release });
    try kit.step(2);
    const before = number(&kit, "walked");

    // The chat's line is at the bottom left.
    try click(&kit, 100, 1050);
    try expect(kit.session.isTyping());
    try expectEqual(@as(f64, 0), number(&kit, "shots"));
    try kit.inject(.{ .kind = .key, .name = "W", .phase = .hold });
    try write(&kit, "w");
    try kit.step(20);
    try kit.inject(.{ .kind = .key, .name = "W", .phase = .release });
    try key(&kit, "Space");
    try write(&kit, " x");
    try expectEqualStrings("w x", text(&kit, "chat", "Line"));
    try expectEqual(before, number(&kit, "walked"));
    try expectEqual(@as(f64, 0), number(&kit, "jumps"));
    try expectEqual(@as(f64, 2), number(&kit, "changes"));

    // Escape leaves the field, and only the field: the chat stays, nothing pauses.
    try key(&kit, "Escape");
    try expect(!kit.session.isTyping() and kit.shown("chat") and !kit.shown("pause"));
    try expectEqualStrings("w x", text(&kit, "chat", "Line"));
    try key(&kit, "Space");
    try expectEqual(@as(f64, 1), number(&kit, "jumps"));
}

test "ops.typing: a film that hides the chat ends the typing in it, and what was written waits there" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("chat");
    try kit.step(2);
    try click(&kit, 100, 1050);
    try write(&kit, "so");
    try expect(kit.session.isTyping());
    const film = try kit.film();
    try expect(!kit.session.isTyping() and kit.shown("chat"));
    try write(&kit, "x");
    try click(&kit, 100, 1050);
    try expect(!kit.session.isTyping());
    try expectEqualStrings("so", text(&kit, "chat", "Line"));
    timeline_control.stop(&kit.session.world, film);
    try kit.step(2);
    try expect(!kit.session.isTyping());
    try click(&kit, 100, 1050);
    try expect(kit.session.isTyping());
    try expectEqualStrings("so", text(&kit, "chat", "Line"));
}

test "ops.typing: a script opens a chat to be typed in, and the key that did types nothing" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.step(2);
    try kit.inject(.{ .kind = .key, .name = "T", .phase = .hold });
    try kit.step(1);
    try expect(kit.shown("chat") and isIn(&kit, "Line"));
    // A system repeats a letter that is held.
    for (0..3) |_| try write(&kit, "t");
    try expectEqualStrings("", text(&kit, "chat", "Line"));
    try kit.inject(.{ .kind = .key, .name = "T", .phase = .release });
    try kit.step(2);
    try write(&kit, "tea?");
    try expectEqualStrings("tea?", text(&kit, "chat", "Line"));

    // Enter: a row and the script hear it, the line is empty, the keys are the game's.
    try key(&kit, "Return");
    try expectEqual(@as(f64, 1), number(&kit, "heard"));
    // (The line is empty by the time a script hears of it: the event has what was said.)
    try expectEqualStrings("Line: tea? /", words(&kit, "said"));
    try expectEqualStrings("I say tea?", words(&kit, "row_said"));
    try expectEqualStrings("", text(&kit, "chat", "Line"));
    try expect(!kit.session.isTyping());
    try key(&kit, "Space");
    try expectEqual(@as(f64, 1), number(&kit, "jumps"));
    // T again: the same line, the same way.
    try key(&kit, "T");
    try expect(isIn(&kit, "Line"));
}

test "ops.typing: a script writes in a field, and one it hides is not typed in any more" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("login");
    try kit.step(2);
    try expect(isIn(&kit, "Name"));
    // Its own rules hold for a script too: one line. And what a script writes is no
    // `change`, or a script that answers one would never end.
    try write(&kit, "fill");
    try kit.step(2);
    try expectEqualStrings("Ada Lovelace", text(&kit, "login", "Name"));
    try expectEqual(@as(f64, 1), number(&kit, "changes"));
    try write(&kit, "!");
    try expectEqualStrings("Ada Lovelace!", text(&kit, "login", "Name"));

    try control(&kit, "A");
    try write(&kit, "hide");
    try kit.step(2);
    try expect(!isIn(&kit, "Name"));
    try write(&kit, "xyz");
    try expectEqualStrings("hide", text(&kit, "login", "Name"));
}

test "ops.typing: a key that is held goes on, after a moment" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("chat");
    try kit.step(2);
    try click(&kit, 100, 1050);
    try write(&kit, "abcdefghijklmnopqrstuvwxyz");
    try kit.inject(.{ .kind = .key, .name = "Backspace", .phase = .hold });
    try kit.step(20);
    try expectEqual(@as(usize, 25), text(&kit, "chat", "Line").len);
    try kit.step(20);
    const left = text(&kit, "chat", "Line").len;
    try expect(left < 22 and left > 12);
    try kit.inject(.{ .kind = .key, .name = "Backspace", .phase = .release });
    try kit.step(1);
    const now = text(&kit, "chat", "Line").len;
    try kit.step(30);
    try expectEqual(now, text(&kit, "chat", "Line").len);
}

test "ops.typing: a form begins in its first field, Tab walks it, and Escape goes back twice" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("login");
    try kit.step(2);
    try expect(isIn(&kit, "Name"));
    try write(&kit, "Al");
    try expectEqualStrings("Al", text(&kit, "login", "Name"));
    try expectEqualStrings("2 letters, false: Al", try said(&kit, "login", "Shown"));
    try key(&kit, "Return");
    try expectEqual(@as(f64, 0), number(&kit, "heard"));
    try write(&kit, "ma");
    try expectEqualStrings("4 letters, true: Alma", try said(&kit, "login", "Shown"));
    try key(&kit, "Return");
    try expectEqual(@as(f64, 1), number(&kit, "heard"));
    // In a menu the field keeps the keys.
    try expect(isIn(&kit, "Name"));
    try key(&kit, "Tab");
    try expect(isIn(&kit, "Secret"));
    try write(&kit, "pass");
    try key(&kit, "Tab");
    try expect(!kit.session.isTyping());
    try expectEqualStrings("Go", kit.focus("login"));
    try key(&kit, "Up");
    try expect(isIn(&kit, "Secret"));
    try key(&kit, "Escape");
    try expect(!kit.session.isTyping() and kit.shown("login"));
    // Up and W walk; only the arrow types where it comes to.
    try key(&kit, "W");
    try expectEqualStrings("Name", kit.focus("login"));
    try expect(!kit.session.isTyping());
}

test "ops.typing: on a pad a field is come to and not typed in, and its way back leaves the field" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    // The pad was in the hands before the form came.
    try kit.tap(.{ .kind = .gamepad_button, .name = "north" }, 2);
    try kit.show("login");
    try kit.step(2);
    try expectEqualStrings("Name", kit.focus("login"));
    try expect(!kit.session.isTyping());
    try kit.tap(.{ .kind = .gamepad_button, .name = "dpdown" }, 2);
    try expectEqualStrings("Secret", kit.focus("login"));
    try expect(!kit.session.isTyping());
    try kit.tap(.{ .kind = .gamepad_button, .name = "south" }, 2);
    try expect(isIn(&kit, "Secret"));
    try kit.tap(.{ .kind = .gamepad_button, .name = "east" }, 2);
    try expect(!kit.session.isTyping() and kit.shown("login"));
}

test "ops.typing: what is copied goes to the system, and a session with none keeps it" {
    const Board = struct {
        held: [64]u8 = @splat(0),
        len: usize = 0,

        fn write(ctx: *anyopaque, copied: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.len = @min(copied.len, self.held.len);
            @memcpy(self.held[0..self.len], copied[0..self.len]);
        }
    };
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("login");
    try kit.step(2);
    try write(&kit, "Alma");
    try control(&kit, "A");
    try control(&kit, "C");
    try key(&kit, "End");
    try control(&kit, "V");
    try expectEqualStrings("AlmaAlma", text(&kit, "login", "Name"));
    try control(&kit, "Z");
    try expectEqualStrings("Alma", text(&kit, "login", "Name"));

    var board = Board{};
    kit.session.useClipboard(.{ .ctx = &board, .write = Board.write });
    try control(&kit, "A");
    try control(&kit, "X");
    try expectEqualStrings("Alma", board.held[0..board.len]);
    try expectEqualStrings("", text(&kit, "login", "Name"));
    // That host pastes by typing: the key alone adds nothing of the engine's own.
    try control(&kit, "V");
    try expectEqualStrings("", text(&kit, "login", "Name"));
    kit.session.typeText(board.held[0..board.len]);
    try kit.step(1);
    try expectEqualStrings("Alma", text(&kit, "login", "Name"));
}

test "ops.typing: a list follows the search field above it, with no script" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("shop");
    try kit.step(2);
    const instance = kit.session.screens.find("shop").?;
    try expectEqual(@as(usize, 4), instance.view.lists.values()[0].order.items.len);
    try write(&kit, "sword");
    try kit.step(1);
    try expectEqual(@as(usize, 2), instance.view.lists.values()[0].order.items.len);
    try write(&kit, "s");
    try kit.step(1);
    try expectEqual(@as(usize, 0), instance.view.lists.values()[0].order.items.len);
    try control(&kit, "A");
    try key(&kit, "Backspace");
    try expectEqual(@as(usize, 4), instance.view.lists.values()[0].order.items.len);
}

test "ops.typing: a press on the game ends the typing, and is the game's" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("chat");
    try kit.step(2);
    try click(&kit, 100, 1050);
    try expect(kit.session.isTyping());
    try click(&kit, 1200, 300);
    try expect(!kit.session.isTyping());
    try expectEqual(@as(f64, 1), number(&kit, "shots"));
    // A pause over a chat takes the keys, and gives them back.
    try click(&kit, 100, 1050);
    try kit.show("pause");
    try kit.step(2);
    try expect(!kit.session.isTyping());
    try expectEqualStrings("Resume", kit.focus("pause"));
    try kit.session.ops().hideScreen(.{ .name = "pause" });
    try kit.step(2);
    try expect(isIn(&kit, "Line"));
}

test "ops.typing: the keyboard may be the second player's" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    kit.session.controllers.setPlayers(2);
    try kit.show("login");
    try kit.step(2);
    try write(&kit, "Alma");
    try kit.tap(.{ .kind = .key, .name = "Backspace", .player = 2 }, 2);
    try expectEqualStrings("Alm", text(&kit, "login", "Name"));
    try kit.inject(.{ .kind = .key, .name = "Left Shift", .phase = .hold, .player = 2 });
    try kit.tap(.{ .kind = .key, .name = "Home", .player = 2 }, 2);
    try write(&kit, "x");
    try expectEqualStrings("x", text(&kit, "login", "Name"));
}

test "ops.typing: a recording plays what was typed and pasted" {
    const pasted = "Zwölf Boxkämpfer jagen Viktor quer über den großen Sylter Deich \u{1F44B}\u{1F3FD} und zurück";
    var recording = try harness.Replay.init(std.testing.allocator, .{ .project = "Typing" });
    defer recording.deinit();
    {
        var kit = try Kit.init(&files);
        defer kit.deinit();
        try kit.show("login");
        try kit.step(2);
        kit.session.setRecorder(&recording);
        const start = kit.session.frame;
        kit.session.typeText("Alma ");
        try kit.step(1);
        kit.session.typeText(pasted);
        try kit.step(1);
        kit.session.setRecorder(null);
        try expectEqualStrings("Alma " ++ pasted, text(&kit, "login", "Name"));
        for (recording.entries.items) |*entry| entry.frame -= start;
    }
    const written = try recording.toOwnedText(std.testing.allocator);
    defer std.testing.allocator.free(written);
    try expect(std.mem.find(u8, written, "{\"frame\":0,\"kind\":\"text\",\"name\":\"Alma \"}\n") != null);
    var again = try harness.replay.parse(std.testing.allocator, written);
    defer again.deinit();
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("login");
    try kit.step(2);
    for (0..2) |frame| {
        for (again.entries.items) |*entry| if (entry.frame == frame) try kit.session.submitInjection(entry.request());
        try kit.step(1);
    }
    try expectEqualStrings("Alma " ++ pasted, text(&kit, "login", "Name"));

    // One long row written by hand is as many as it takes.
    var by_hand = try harness.replay.parse(std.testing.allocator, "{\"zigame_replay\":1}\n{\"frame\":3,\"kind\":\"text\",\"name\":\"" ++ pasted ++ "\"}\n");
    defer by_hand.deinit();
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(std.testing.allocator);
    for (by_hand.entries.items) |*entry| {
        try expectEqual(@as(u64, 3), entry.frame);
        try joined.appendSlice(std.testing.allocator, entry.name());
    }
    try expectEqualStrings(pasted, joined.items);
}

test "ops.typing: text for the field a press opens in the same frame waits for it, and no text is an error" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("chat");
    try kit.step(2);
    try kit.inject(.{ .kind = .mouse_button, .name = "left", .x = 100, .y = 1050, .phase = .press, .frames = 1 });
    try kit.inject(.{ .kind = .text, .name = "hello" });
    try kit.step(1);
    try expectEqualStrings("", text(&kit, "chat", "Line"));
    try kit.step(1);
    try expectEqualStrings("hello", text(&kit, "chat", "Line"));
    try std.testing.expectError(error.InvalidField, kit.inject(.{ .kind = .text, .name = "" }));
    // Half a character is none; the rest of it is.
    kit.session.typeText("\xE2\x82 ok\xFF");
    try kit.step(1);
    try expectEqualStrings("hello ok", text(&kit, "chat", "Line"));
}

test "ops.typing: what is typed after a Backspace in the same long frame is not what it takes" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    try kit.show("login");
    try kit.step(2);
    try expect(isIn(&kit, "Name"));
    // As a host hears of them: a, b, Backspace, c.
    kit.session.typeText("ab");
    kit.session.keyTyped("Backspace");
    try kit.inject(.{ .kind = .key, .name = "Backspace", .phase = .press, .frames = 1 });
    kit.session.typeText("c");
    try expectEqual(@as(u32, 1), kit.session.advance(1.0 / 60.0));
    try expectEqualStrings("a", text(&kit, "login", "Name"));
    try expectEqual(@as(u32, 1), kit.session.advance(1.0 / 60.0));
    try expectEqualStrings("ac", text(&kit, "login", "Name"));
    // What comes in the frame after goes behind it, and a letter is no key that edits.
    kit.session.keyTyped("D");
    kit.session.typeText("d");
    kit.session.keyTyped("Left");
    kit.session.typeText("e");
    try expectEqual(@as(u32, 1), kit.session.advance(1.0 / 60.0));
    kit.session.typeText("f");
    try expectEqual(@as(u32, 1), kit.session.advance(1.0 / 60.0));
    try expectEqualStrings("acdef", text(&kit, "login", "Name"));
}

test "ops.typing: letters and keys count in the order they were made, over more than one long frame" {
    // `<` is Backspace, `>` is Tab, `^` is Home, `|` ends a frame. Then what the first field says, and the second.
    for ([_][3][]const u8{
        .{ "ab|<|c|", "ac", "" },
        .{ "ab<c|", "ac", "" },
        .{ "ab<cd|e|", "acde", "" },
        // What waited for a Backspace is there before the key of the next frame.
        .{ "ab<c||<|", "a", "" },
        .{ "ab<c|^d|", "dac", "" },
        .{ "ab<c|>|", "ac", "" },
        .{ "ab<c|>d|", "ac", "d" },
        .{ "ab>cd|", "ab", "cd" },
    }) |case| {
        var kit = try Kit.init(&files);
        defer kit.deinit();
        try kit.show("login");
        try kit.step(2);
        for (case[0]) |one| {
            const name = switch (one) {
                '|' => {
                    _ = kit.session.advance(1.0 / 60.0);
                    continue;
                },
                '<' => "Backspace",
                '>' => "Tab",
                '^' => "Home",
                else => {
                    kit.session.typeText(&.{one});
                    continue;
                },
            };
            kit.session.keyTyped(name);
            try kit.inject(.{ .kind = .key, .name = name, .phase = .press, .frames = 1 });
        }
        // Whatever still waits is read, and every key is up.
        for (0..4) |_| _ = kit.session.advance(1.0 / 60.0);
        errdefer std.debug.print("typed {s}\n", .{case[0]});
        try expectEqualStrings(case[1], text(&kit, "login", "Name"));
        try expectEqualStrings(case[2], text(&kit, "login", "Secret"));
    }
}

test "ops.typing: no log says what somebody typed" {
    var kit = try Kit.init(&files);
    defer kit.deinit();
    var told: [512]u8 = undefined;
    _ = log.last.take(&told);
    // Into no field: that much is said, and how much it was.
    kit.session.typeText("hunter2");
    try kit.step(1);
    try expectEqualStrings(never_which, log.last.take(&told));
    // Into a password, and into one that goes while it is written.
    try kit.show("login");
    try kit.step(2);
    try key(&kit, "Tab");
    try expect(isIn(&kit, "Secret"));
    try write(&kit, "hunter2");
    try expectEqualStrings("hunter2", text(&kit, "login", "Secret"));
    try kit.session.ops().hideScreen(.{ .name = "login" });
    kit.session.typeText("hunter2");
    try kit.step(2);
    try expectEqualStrings(never_which, log.last.take(&told));
}

/// What the log says of letters that no field got: how many.
const never_which = "7 letters were typed and no field is typed in";

/// The words of a widget as they are laid out now.
fn said(kit: *Kit, screen: []const u8, name: []const u8) ![]const u8 {
    const screen_ops = @import("screen_ops.zig");
    const instance = kit.session.screens.find(screen) orelse return "?";
    for (try screen_ops.screenNodes(kit.session, instance, kit.session.ui_width, kit.session.ui_height)) |*node| {
        if (std.mem.eql(u8, node.name, name)) return node.text;
    }
    return "?";
}

test {
    _ = typing_ops;
}
