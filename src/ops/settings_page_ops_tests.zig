//! Tests of the settings page in a running game (`settings_page_ops.zig`):
//! a person walks it with the keyboard and with a controller, gives a control
//! another key, is asked about one that is taken, and plays with what they
//! chose.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const harness = @import("../harness/harness.zig");
const player_ops = @import("player_ops.zig");
const ui = @import("../ui/mod.zig");
const rig = @import("action_play_tests.zig");

const Session = ops_mod.Session;
const Game = rig.Game;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const input =
    \\{ "jump": { "keys": ["Space"], "buttons": ["south"] }, "horn": { "keys": ["H"], "buttons": ["west"] },
    \\  "sprint": { "keys": ["Left Shift"], "buttons": ["leftstick"] },
    \\  "Horizontal": { "kind": "axis", "keys": ["D"], "negative_keys": ["A"], "axes": ["leftx"], "label": "Left / Right" } }
;

/// A page that is up, as the person in front of it sees it.
const Seen = struct {
    game: *Game,

    fn open(game: *Game, screen: []const u8) !Seen {
        game.session.local_people = true;
        try game.session.ops().setPlayState(.stopped);
        try game.session.ops().setPlayState(.playing);
        try game.session.ops().step(1);
        try game.session.ops().showScreen(.{ .name = screen });
        try game.session.ops().step(2);
        return .{ .game = game };
    }

    fn world(self: Seen) *ui.stack.World {
        return &self.game.session.screens.front().?.world;
    }

    /// What the widget called `name` says, a button drawn in it by its name;
    /// "" when it is not to be seen. Good for the next few questions.
    fn says(self: Seen, name: []const u8) []const u8 {
        const at = ui.bindings.findByName(self.world(), name) orelse return "";
        const line = if (self.world().getComponent(at, components.Button)) |button|
            if (button.visible) button.getText() else ""
        else if (self.world().getComponent(at, components.Text)) |text|
            if (text.visible) text.getText() else ""
        else
            "";
        if (!ui.button_run.has(line)) return line;
        const Answers = struct {
            var kept: [8][512]u8 = undefined;
            var next: usize = 0;
        };
        Answers.next = (Answers.next + 1) % Answers.kept.len;
        return ui.button_run.plain(line, .{}, &Answers.kept[Answers.next]);
    }

    fn focused(self: Seen) []const u8 {
        return self.world().getName(self.game.session.screens.front().?.focus) orelse "";
    }

    /// The number of the row that is called `label`, counted from 1, whether
    /// it has the dot of a changed one or not.
    fn rowOf(self: Seen, label: []const u8) ?usize {
        for (1..13) |number| {
            var buffer: [48]u8 = undefined;
            const name = std.fmt.bufPrint(&buffer, "Settings.row{d}.name", .{number}) catch unreachable;
            if (std.mem.eql(u8, std.mem.trimEnd(u8, self.says(name), " •"), label)) return number;
        }
        return null;
    }

    fn cell(self: Seen, label: []const u8, comptime part: []const u8) []const u8 {
        var buffer: [48]u8 = undefined;
        const number = self.rowOf(label) orelse return "";
        return self.says(std.fmt.bufPrint(&buffer, "Settings.row{d}." ++ part, .{number}) catch unreachable);
    }

    /// The colour of that place's words, `danger` for an input that somebody
    /// else has too.
    fn colorOf(self: Seen, label: []const u8, comptime part: []const u8) []const u8 {
        var buffer: [48]u8 = undefined;
        const number = self.rowOf(label) orelse return "no such row";
        const entity = ui.bindings.findByName(self.world(), std.fmt.bufPrint(&buffer, "Settings.row{d}." ++ part, .{number}) catch unreachable) orelse return "no such place";
        const button = self.world().getComponent(entity, components.Button) orelse return "no button";
        return button.text_color[0..button.text_color_len];
    }

    /// Down until the focus is on the row called `label`.
    fn walkTo(self: Seen, label: []const u8, down: []const u8) !void {
        for (0..80) |_| {
            if (self.rowOf(label)) |number| {
                var buffer: [48]u8 = undefined;
                const name = std.fmt.bufPrint(&buffer, "Settings.row{d}.", .{number}) catch unreachable;
                if (std.mem.startsWith(u8, self.focused(), name)) return;
            }
            try self.game.press(down, 2);
        }
        std.debug.print("never came to \"{s}\"; the focus is on {s}\n", .{ label, self.focused() });
        return error.TestUnexpectedResult;
    }

    fn mapKeys(self: Seen, action: []const u8) []const u8 {
        for (player_ops.mapOf(self.game.session, 1).find(action).?.slice()) |*binding| {
            if (binding.source == .key) return binding.getName();
        }
        return "";
    }
};

test "settings_page: a key is changed on the page, a taken one is asked about and traded, and both play" {
    var game = try Game.init(input);
    defer game.deinit();
    const seen = try Seen.open(&game, "controls");
    try expectEqualStrings("Keyboard", seen.says("Settings.tab.keyboard"));
    try expectEqualStrings("[Space]", seen.cell("Jump", "first"));
    try expectEqualStrings("—", seen.cell("Jump", "second"));

    // A free key: pressed, had, and nobody is asked anything.
    try seen.walkTo("Jump", "Down");
    try game.press("Return", 2);
    try expectEqualStrings("Press a key", seen.cell("Jump", "first"));
    try expect(std.mem.startsWith(u8, seen.says("Settings.hint"), "Esc leaves it as it was."));
    try game.press("K", 2);
    try expectEqualStrings("[K]", seen.cell("Jump", "first"));
    try expectEqualStrings("K", seen.mapKeys("jump"));

    // The horn wants it too: whose it is, and the way out of it.
    try seen.walkTo("Horn", "Down");
    try game.press("Return", 2);
    try game.press("K", 2);
    try expectEqualStrings("[K] already does Jump", seen.says("Settings.hint"));
    try expectEqualStrings("Swap", seen.says("Settings.answer1"));
    try expectEqualStrings("Cancel", seen.says("Settings.answer4"));
    try expectEqualStrings("Settings.answer1", seen.focused());
    try expectEqualStrings("K", seen.mapKeys("jump"));
    try game.press("Return", 2);
    try expectEqualStrings("[K]", seen.cell("Horn", "first"));
    try expectEqualStrings("[H]", seen.cell("Jump", "first"));
    try expect(std.mem.startsWith(u8, seen.focused(), "Settings.row"));

    // Back to the game, and it plays with them.
    try game.press("Escape", 2);
    try expect(game.session.screens.front() == null);
    try game.press("K", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_horn"));
    try game.press("H", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
    try game.press("Space", 3);
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
}

test "settings_page: while it waits for a key nothing else hears one, and Esc only ends the wait" {
    var game = try Game.init(input);
    defer game.deinit();
    const seen = try Seen.open(&game, "controls");
    try seen.walkTo("Jump", "Down");
    const on = seen.focused();
    try game.press("Return", 2);
    // An arrow is a key like any other here, not a step of the focus.
    try game.press("Down", 2);
    try expectEqualStrings(on, seen.focused());
    try expectEqualStrings("[Down arrow]", seen.cell("Jump", "first"));
    try game.press("Return", 2);
    try game.press("Escape", 2);
    try expectEqualStrings("[Down arrow]", seen.cell("Jump", "first"));
    try expectEqualStrings("controls", game.session.screens.front().?.name());
    // Taken away again.
    try game.press("Delete", 2);
    try expectEqualStrings("—", seen.cell("Jump", "first"));
    try expectEqualStrings("", seen.mapKeys("jump"));
    // The key that opens the menu is nobody's to give away.
    try seen.walkTo("Horn", "Down");
    try game.press("Return", 2);
    try game.press("Left GUI", 2);
    try expectEqualStrings("[Left GUI] the system keeps that key for itself", seen.says("Settings.hint"));
    try expectEqualStrings("[H]", seen.cell("Horn", "first"));
}

test "settings_page: a controller does all of it, and the page speaks of its buttons" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    const seen = try Seen.open(&game, "controls");
    errdefer std.debug.print("the focus is on {s}; the line under it: {s}\n", .{ seen.focused(), seen.says("Settings.hint") });
    try pad(&game, "rightshoulder");
    try expectEqualStrings("[A]", seen.cell("Jump", "first"));
    try seen.walkTo("Jump", "Down");
    try pad(&game, "dpdown");
    try expect(std.mem.indexOf(u8, seen.says("Settings.hint"), "[A] change   [X] clear   [LB][RB] other pages") != null);
    try walkPad(&game, seen, "Jump");
    try pad(&game, "south");
    try expectEqualStrings("Press a button", seen.cell("Jump", "first"));
    try pad(&game, "north");
    try expectEqualStrings("[Y]", seen.cell("Jump", "first"));
    // The other slot, and a trigger pulled.
    try pad(&game, "dpright");
    try pad(&game, "south");
    try session.ops().injectInput(.{ .kind = .gamepad_axis, .name = "lefttrigger", .value = 1, .phase = .press, .frames = 3 });
    try session.ops().step(5);
    try expectEqualStrings("[LT]", seen.cell("Jump", "second"));
    // The button on the left takes one away.
    try pad(&game, "west");
    try expectEqualStrings("—", seen.cell("Jump", "second"));
    try pad(&game, "east");
    try expect(session.screens.front() == null);
    try pad(&game, "north");
    try expectEqual(@as(f64, 1), game.count("pressed_jump"));
}

test "settings_page: a left hand alone walks the page, sees its own side, and gives a control the button it presses" {
    // Seven controls for the seven buttons there are on a side, and one more.
    var game = try Game.init(
        \\{ "jump": { "keys": ["Space"], "buttons": ["south"] }, "horn": { "keys": ["O"], "buttons": ["west"] },
        \\  "use": { "keys": ["E"], "buttons": ["dpup"] }, "special": { "keys": ["R"], "buttons": ["north"] },
        \\  "out": { "buttons": ["east"] }, "save": { "buttons": ["rightshoulder"] }, "aim": { "axes": ["righttrigger"] },
        \\  "Horizontal": { "kind": "axis", "keys": ["D"], "negative_keys": ["A"], "axes": ["leftx"] }, "pause": { "buttons": ["start"] } }
    );
    defer game.deinit();
    const session = game.session;
    const seen = try Seen.open(&game, "controls");
    errdefer std.debug.print("the focus is on {s}; the line under it: {s}\n", .{ seen.focused(), seen.says("Settings.hint") });
    try pad(&game, "rightshoulder");
    try expectEqualStrings("[A]", seen.cell("Jump", "first"));
    // The stick that walks is in its own row, and takes nobody's place there.
    try expectEqualStrings("[Left stick left]", seen.cell("Left", "first"));
    try expectEqualStrings("", seen.colorOf("Left", "first"));
    player_ops.setOption(session, 1, .one_hand, 1);
    try session.ops().step(1);
    try expectEqualStrings("[LB]", seen.cell("Jump", "first"));
    try expectEqualStrings("[D-pad left]", seen.cell("Horn", "first"));
    // Both want the top of the cross: this one is in the stick's other half.
    try expectEqualStrings("[D-pad up]", seen.cell("Special", "first"));
    try expectEqualStrings("[LS][D-pad up]", seen.cell("Use", "first"));
    // The stick is behind it whatever they give it.
    try expectEqualStrings("[Left stick left]", seen.cell("Left", "first"));
    try expectEqualStrings("—", seen.cell("Left", "second"));
    try walkPad(&game, seen, "Jump");
    try expect(std.mem.indexOf(u8, seen.says("Settings.hint"), "[LB] change") != null);
    try expect(std.mem.indexOf(u8, seen.says("Settings.hint"), "other pages") == null);
    // The shoulder presses, and turns no page.
    try pad(&game, "leftshoulder");
    try expectEqualStrings("Press a button", seen.cell("Jump", "first"));
    // Taken, as nearly everything is here: the two change places.
    try pad(&game, "dpright");
    try expectEqualStrings("[D-pad right] already does Out", seen.says("Settings.hint"));
    try expectEqualStrings("Swap", seen.says(seen.focused()));
    try pad(&game, "leftshoulder");
    try expectEqualStrings("[D-pad right]", seen.cell("Jump", "first"));
    try expectEqualStrings("[LB]", seen.cell("Out", "first"));
    const own = player_ops.of(session, 1).changeOf("jump").?.list(.pad).?;
    try expectEqualStrings("east", own.items[0].getName());

    // On the keyboard, the key the hand was given is beside the control's own.
    player_ops.setOption(session, 1, .one_hand, 2);
    try game.press("PageUp", 2);
    try expectEqualStrings("[E]", seen.cell("Use", "first"));
    try expectEqualStrings("[Right Shift]", seen.cell("Use", "second"));
    try expectEqualStrings("[O]", seen.cell("Horn", "first"));
    try expectEqualStrings("—", seen.cell("Horn", "second"));
}

test "settings_page: with one hand a cross that walks is on the stick, and the row shows it once" {
    var game = try Game.init(
        \\{ "jump": { "keys": ["Space"], "buttons": ["south"] },
        \\  "Horizontal": { "kind": "axis", "keys": ["D"], "negative_keys": ["A"], "axes": ["leftx"], "buttons": ["dpright"], "negative_buttons": ["dpleft"] } }
    );
    defer game.deinit();
    const seen = try Seen.open(&game, "controls");
    try pad(&game, "rightshoulder");
    try expectEqualStrings("[D-pad left]", seen.cell("Left", "first"));
    try expectEqualStrings("[Left stick left]", seen.cell("Left", "second"));
    player_ops.setOption(game.session, 1, .one_hand, 1);
    try game.session.ops().step(1);
    try expectEqualStrings("[Left stick left]", seen.cell("Left", "first"));
    try expectEqualStrings("—", seen.cell("Left", "second"));
    try expectEqualStrings("[Left stick right]", seen.cell("Right", "first"));
    try expectEqualStrings("—", seen.cell("Right", "second"));
}

test "settings_page: left and right stay on the line of buttons they are on" {
    var game = try Game.init(input);
    defer game.deinit();
    const seen = try Seen.open(&game, "controls");
    try seen.walkTo("Jump", "Down");
    // Two wide tabs above a short row: the tab's middle is nearer than the
    // second box, and the other way round.
    const line = [_]struct { []const u8, []const u8 }{
        .{ "Left", "first" },           .{ "Right", "second" },      .{ "Right", "second" },
        .{ "Left", "first" },           .{ "Up", "tab.keyboard" },   .{ "Right", "tab.controller" },
        .{ "Right", "tab.controller" }, .{ "Left", "tab.keyboard" }, .{ "Left", "tab.keyboard" },
    };
    for (line) |step| {
        try game.press(step[0], 2);
        if (std.mem.endsWith(u8, seen.focused(), step[1])) continue;
        std.debug.print("{s} went to {s}, not {s}\n", .{ step[0], seen.focused(), step[1] });
        return error.TestUnexpectedResult;
    }
    for (0..30) |_| {
        if (std.mem.startsWith(u8, seen.focused(), "Settings.answer")) break;
        try game.press("Down", 2);
    }
    try expectEqualStrings("Settings.answer2", seen.focused());
    try game.press("Left", 2);
    try expectEqualStrings("Settings.answer1", seen.focused());
    try game.press("Right", 2);
    try expectEqualStrings("Settings.answer2", seen.focused());
}

fn pad(game: *Game, button: []const u8) !void {
    const ops = game.session.ops();
    try ops.injectInput(.{ .kind = .gamepad_button, .name = button, .frames = 2 });
    try ops.step(3);
}

fn walkPad(game: *Game, seen: Seen, label: []const u8) !void {
    for (0..40) |_| {
        const number = seen.rowOf(label) orelse return error.TestUnexpectedResult;
        var buffer: [48]u8 = undefined;
        const name = std.fmt.bufPrint(&buffer, "Settings.row{d}.", .{number}) catch unreachable;
        if (std.mem.startsWith(u8, seen.focused(), name)) return;
        try pad(game, "dpup");
    }
    return error.TestUnexpectedResult;
}

test "settings_page: options are stepped, reset asks twice, and only this page goes back" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    const seen = try Seen.open(&game, "accessibility");
    try expectEqualStrings("Accessibility", seen.says("Title"));
    try expectEqualStrings("", seen.says("Settings.tab.keyboard"));
    try expectEqualStrings("Playing", seen.says("Settings.tab.timing"));
    // The controls that are held are listed one by one.
    try seen.walkTo("Sprint", "Down");
    try expectEqualStrings("Held", seen.cell("Sprint", "value"));
    try game.press("Return", 2);
    try expectEqualStrings("Pressed once", seen.cell("Sprint", "value"));
    try expect(player_ops.mapOf(session, 1).find("sprint").?.toggled);

    try game.press("PageDown", 2);
    try expectEqualStrings("100%", seen.cell("Text and icons", "value"));
    try seen.walkTo("Text and icons", "Down");
    try game.press("Right", 2);
    try expectEqualStrings("110%", seen.cell("Text and icons", "value"));
    try expectEqual(@as(f32, 1.1), player_ops.optionOf(session, 1, .text_size));

    // Reset: the first press only asks, and any other press takes it back.
    for (0..20) |_| {
        if (std.mem.startsWith(u8, seen.focused(), "Settings.answer")) break;
        try game.press("Down", 2);
    }
    // Back is the one under the values; Reset is beside it.
    try expectEqualStrings("Settings.answer2", seen.focused());
    try game.press("Left", 2);
    try expectEqualStrings("Settings.answer1", seen.focused());
    try game.press("Return", 2);
    try expectEqualStrings("Press again", seen.says("Settings.answer1"));
    try expectEqual(@as(f32, 1.1), player_ops.optionOf(session, 1, .text_size));
    try game.press("Return", 2);
    try expectEqual(@as(f32, 1), player_ops.optionOf(session, 1, .text_size));
    try expect(player_ops.mapOf(session, 1).find("sprint").?.toggled);

    // Its own Back.
    try game.press("Right", 2);
    try expectEqualStrings("Settings.answer2", seen.focused());
    try game.press("Return", 2);
    try expect(session.screens.front() == null);
}

/// How large the letters of the widget called `name` are on the screen, in a
/// window of 1280 x 720, and whether all of it is inside.
fn letters(session: *Session, name: []const u8) !f32 {
    var nodes: std.ArrayList(ui.layout.Node) = .empty;
    defer nodes.deinit(session.allocator);
    try session.layoutScreen(session.screens.front().?, 1280, 720, &nodes);
    for (nodes.items) |*node| {
        if (!std.mem.eql(u8, node.name, name)) continue;
        errdefer std.debug.print("{s} is at {d:.1}, {d:.1}, {d:.1} x {d:.1}\n", .{ name, node.rect.x, node.rect.y, node.rect.w, node.rect.h });
        try expect(node.rect.x >= 0 and node.rect.y >= 0 and node.rect.right() <= 1281 and node.rect.bottom() <= 721);
        return node.text_size;
    }
    std.debug.print("{s} is not on the screen\n", .{name});
    return error.NotShown;
}

test "settings_page: a change that cannot be kept is said under the list, and holds until the game ends" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    try session.project.writeFile("saves", "in the way");
    const seen = try Seen.open(&game, "accessibility");
    try seen.walkTo("Sprint", "Down");
    try expectEqualStrings("", session.settings_page.notice[0..session.settings_page.notice_len]);
    try game.press("Return", 2);
    try expectEqualStrings("Pressed once", seen.cell("Sprint", "value"));
    try expectEqualStrings("Not saved: the file cannot be written", session.settings_page.notice[0..session.settings_page.notice_len]);
    // A second change does not lose the first.
    try game.press("PageDown", 2);
    try seen.walkTo("Text and icons", "Down");
    try expectEqual(@as(u8, 0), session.settings_page.notice_len);
    try game.press("Right", 2);
    try expect(session.settings_page.notice_len != 0);
    try expectEqual(@as(f32, 1.1), player_ops.optionOf(session, 1, .text_size));
    try expect(player_ops.mapOf(session, 1).find("sprint").?.toggled);
}

test "settings_page: with larger words the page has fewer rows, all of it in the window, and every line is still reached" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    session.ui_width = 1280;
    session.ui_height = 720;
    const seen = try Seen.open(&game, "accessibility");
    errdefer std.debug.print("the page: {d} rows, {d:.2} times as large; the focus is on {s}\n", .{ ui.settings_page.rowsInView(seen.world()), session.screens.front().?.enlarged, seen.focused() });
    try game.press("PageDown", 2);
    const before = try letters(session, "Settings.answer1");
    try seen.walkTo("Text and icons", "Down");
    for (0..5) |_| try game.press("Right", 2);
    try expectEqualStrings("150%", seen.cell("Text and icons", "value"));
    // The page it is changed on shows it, at once and as a whole.
    const after = try letters(session, "Settings.answer1");
    try expect(after >= before * 1.4);
    for ([_][]const u8{ "Title", "Settings.hint", "Settings.answer1", "Settings.answer2" }) |name| _ = try letters(session, name);
    const laid = try session.ops().screenLayout(allocator, .{ .screen = "accessibility", .width = 1280, .height = 720 });
    defer Session.freeScreenLayout(allocator, laid);
    for (laid.findings) |finding| {
        if (std.mem.eql(u8, finding.widget, "Settings.hint")) continue;
        std.debug.print("{s} {s} {s}\n", .{ finding.widget, finding.rule, finding.detail });
        return error.TestUnexpectedResult;
    }
    // The last line of the page, past what is in view now.
    try seen.walkTo("Flashes", "Down");
    try game.press("Left", 2);
    try expect(player_ops.optionOf(session, 1, .flash) < 1);
    // Twice as large is more than it has room for: as large as it can be.
    try seen.walkTo("Text and icons", "Up");
    for (0..5) |_| try game.press("Right", 2);
    try expectEqualStrings("200%", seen.cell("Text and icons", "value"));
    const most = try letters(session, "Settings.answer1");
    errdefer std.debug.print("letters of {d:.2}, then {d:.2}, then {d:.2}\n", .{ before, after, most });
    try expect(most >= after and most <= before * 2 + 0.01);
    for (0..10) |_| try game.press("Left", 2);
    try expectEqual(before, try letters(session, "Settings.answer1"));
}

test "settings_page: a click sets a slider where the pointer is and presses what is under it" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    session.ui_width = 1920;
    session.ui_height = 1080;
    const seen = try Seen.open(&game, "accessibility");
    try click(&game, "Settings.tab.seeing", 0.5);
    var buffer: [48]u8 = undefined;
    const number = seen.rowOf("Camera shake").?;
    const value = try std.fmt.bufPrint(&buffer, "Settings.row{d}.value", .{number});
    try click(&game, value, 0.301);
    try expectEqual(@as(f32, 0.3), player_ops.optionOf(session, 1, .shake));
    try expectEqualStrings("30%", seen.cell("Camera shake", "value"));
}

/// The pointer on a widget, a share of its width from its left edge, and a
/// press.
fn click(game: *Game, name: []const u8, share: f32) !void {
    const session = game.session;
    const layout = try session.ops().screenLayout(allocator, .{ .width = 1920, .height = 1080 });
    defer Session.freeScreenLayout(allocator, layout);
    for (layout.widgets) |widget| {
        if (!std.mem.eql(u8, widget.name, name)) continue;
        try session.ops().injectInput(.{ .kind = .mouse_move, .x = widget.x + widget.w * share, .y = widget.y + widget.h / 2 });
        try session.ops().step(1);
        try session.ops().injectInput(.{ .kind = .mouse_button, .name = "left", .frames = 2 });
        return session.ops().step(3);
    }
    std.debug.print("no widget called {s}\n", .{name});
    return error.TestUnexpectedResult;
}

test "settings_page: more controls than rows are walked through, and what has a context is under its name" {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try text.writer.writeAll("{ \"contexts\": [{ \"name\": \"on_foot\", \"on\": true }, { \"name\": \"driving\" }]");
    for (0..12) |index| try text.writer.print(", \"walk_{d}\": {{ \"keys\": [\"F{d}\"], \"contexts\": [\"on_foot\"] }}", .{ index, index + 1 });
    for (0..12) |index| try text.writer.print(", \"drive_{d}\": {{ \"keys\": [\"F{d}\"], \"contexts\": [\"driving\"] }}", .{ index, index + 1 });
    try text.writer.writeAll("}");
    var game = try Game.init(text.written());
    defer game.deinit();
    const seen = try Seen.open(&game, "controls");
    try seen.walkTo("Drive 11", "Down");
    try expectEqualStrings("[F12]", seen.cell("Drive 11", "first"));
    // The same key in two contexts is no clash.
    try expectEqualStrings("[Enter] change   [Delete] clear   [Page Up][Page Down] other pages", seen.says("Settings.hint"));
    // Back up, past the heading, to the tabs.
    try seen.walkTo("Drive 0", "Up");
    try expectEqualStrings("Driving", seen.says("Settings.row1.heading"));
    try seen.walkTo("Walk 11", "Up");
    for (0..60) |_| try game.press("Up", 2);
    try expectEqualStrings("Settings.tab.keyboard", seen.focused());
}

test "settings_page: two people at one machine say whose settings they are changing" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    const seen = try Seen.open(&game, "controls");
    session.controllers.setPlayers(2);
    try session.ops().step(1);
    try game.press("PageDown", 2);
    try expectEqualStrings("Player 1", seen.cell("Whose settings", "value"));
    try seen.walkTo("Whose settings", "Up");
    try game.press("Right", 2);
    try expectEqualStrings("Player 2", seen.cell("Whose settings", "value"));
    try seen.walkTo("Jump", "Down");
    try game.press("Return", 2);
    // Player 2's own controller, not player 1's.
    try pad(&game, "north");
    try expectEqualStrings("Press a button", seen.cell("Jump", "first"));
    try session.ops().injectInput(.{ .kind = .gamepad_button, .name = "north", .frames = 2, .player = 2 });
    try session.ops().step(3);
    try expectEqualStrings("[Y]", seen.cell("Jump", "first"));
    try expect(player_ops.mapOf(session, 1) == &session.input_map);
    try expect(player_ops.mapOf(session, 2) != &session.input_map);
}

/// The game has a screen of its own called `controls`, with `page` on it.
fn ownScreen(session: *Session, comptime page: []const u8) !void {
    try session.project.writeFile("ui/controls.json",
        \\{"zigame_scene":1,"entities":[
        \\ {"id":0,"name":"Screen","parent":null,"components":{"Screen":{"name":"controls"}}},
        \\ {"id":1,"name":"Mine","parent":0,"components":{"SettingsPage":
    ++ page ++ "}}]}");
    // Stopped, or Stop takes the change back with the run.
    try session.ops().setPlayState(.stopped);
    const body = session.findEntityByName("Counts").?;
    try session.ops().setComponent(.{ .entity = body, .component = "Screens", .fields_json = "{\"screens\":[{\"name\":\"controls\",\"path\":\"ui/controls.json\"}]}" });
    try session.ops().saveScene("scenes/main.json");
}

test "settings_page: its own rows hear the focus move and a press, for a menu's sounds" {
    var game = try Game.init(input);
    defer game.deinit();
    try ownScreen(game.session,
        \\{"pages":"timing","reactions":[
        \\ {"on":"focus","do":"add_to_variable","target":"pressed_ess","value":"1"},
        \\ {"on":"click","do":"add_to_variable","target":"pressed_close","value":"1"}]}
    );
    _ = try Seen.open(&game, "controls");
    // Coming up is nobody's move.
    try expectEqual(@as(f64, 0), game.count("pressed_ess"));
    try game.press("Down", 1);
    try game.press("Down", 1);
    try expectEqual(@as(f64, 2), game.count("pressed_ess"));
    try expectEqual(@as(f64, 0), game.count("pressed_close"));
    try game.press("Return", 1);
    try expectEqual(@as(f64, 1), game.count("pressed_close"));
    try expectEqual(@as(f64, 2), game.count("pressed_ess"));
}

test "settings_page: a game's own screen by that name is shown instead, and its own page works the same" {
    var game = try Game.init("{ \"jump\": { \"keys\": [\"Space\"] }, \"LookX\": { \"kind\": \"axis\", \"axes\": [\"MouseDX\", \"rightx\"] } }");
    defer game.deinit();
    const session = game.session;
    try ownScreen(session, "{\"pages\":\"looking,seeing\",\"rows\":4,\"back_button\":false}");
    const seen = try Seen.open(&game, "controls");
    try expectEqualStrings("ui/controls.json", session.screens.front().?.path());
    try expectEqualStrings("Looking", seen.says("Mine.tab.looking"));
    try expectEqualStrings("", seen.says("Mine.tab.keyboard"));
    try expectEqualStrings("Mouse speed", seen.says("Mine.row1.name"));
    try expectEqualStrings("", seen.says("Mine.answer2"));
    try expectEqualStrings("Reset this page", seen.says("Mine.answer1"));
}

test "settings_page: a change made on the page in a recording is made again when it plays" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    const ops = session.ops();
    session.local_people = true;
    try ops.setPlayState(.stopped);
    try session.project.writeFile("scripts/count.lua",
        \\function on_update(self, dt)
        \\  if zigame.input.pressed("M") then zigame.ui.show("controls") end
        \\  if zigame.input.pressed("jump") then zigame.vars.add("pressed_jump", 1) end
        \\end
    );
    try ops.setPlayState(.playing);
    var recording = try harness.Replay.init(allocator, .{ .project = "Buttons", .scene = "scenes/main.json", .seed = session.seed, .actions = true });
    defer recording.deinit();
    session.recorder = &recording;
    var keys: rig.HostKeys = .{ .session = session };
    // Opens the page, gives the first control another key, goes back, plays.
    const presses = [_]struct { at: usize, key: []const u8 }{
        .{ .at = 4, .key = "M" },       .{ .at = 12, .key = "Return" }, .{ .at = 20, .key = "K" },
        .{ .at = 28, .key = "Escape" }, .{ .at = 40, .key = "K" },      .{ .at = 50, .key = "Space" },
    };
    for (0..70) |frame| {
        keys.held.clear();
        for (presses) |press| if (frame >= press.at and frame < press.at + 3) keys.held.add(press.key);
        try keys.feed(&recording);
        try recording.addDigest(session.frame, session.stateDigest());
        try ops.step(1);
    }
    try recording.addDigest(session.frame, session.stateDigest());
    session.recorder = null;
    const jumps = game.count("pressed_jump");
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try session.project.writeFile("replays/page.replay", text);
    const again = try ops.replay(allocator, .{ .path = "replays/page.replay" });
    defer Session.freeReplayResult(allocator, again);
    try expectEqual(@as(?u64, null), again.diverged_frame);
    try expectEqual(@as(f64, 1), jumps);
}

/// How wide a letter of the widest of our fonts is, and how far one line is
/// from the next, in its own size.
const widest_letter: f32 = 0.6;
const line_pitch: f32 = 1.3;

test "settings_page: the line under the rows is whole in every theme, in a wide window and an upright one" {
    var nodes: std.ArrayList(ui.layout.Node) = .empty;
    defer nodes.deinit(allocator);
    for (ui.theme.presets) |preset| {
        // A game each: a screen that is up stays up through Stop and Play.
        var game = try Game.init(input);
        defer game.deinit();
        const session = game.session;
        session.theme = try ui.theme.fromJson(preset.json);
        const seen = try Seen.open(&game, "controls");
        const instance = session.screens.front().?;
        try game.press("PageDown", 2);
        try seen.walkTo("Stick dead zone", "Down");
        // What the game says, and what another language makes of it.
        for ([_][]const u8{ "", "How far one of the sticks has to be moved before the game notices, for an old one that never rests." }) |longer| {
            for ([_][2]u32{ .{ 1920, 1080 }, .{ 800, 600 }, .{ 720, 1280 }, .{ 1080, 2400 } }) |window| {
                if (longer.len != 0) instance.world.getComponentMut(ui.bindings.findByName(&instance.world, "Settings.hint").?, components.Text).?.setText(longer);
                nodes.clearRetainingCapacity();
                try session.layoutScreen(instance, window[0], window[1], &nodes);
                const hint = for (nodes.items) |*node| {
                    if (std.mem.eql(u8, node.name, "Settings.hint")) break node;
                } else return error.NoHint;
                const columns = @floor(hint.content.w / (widest_letter * hint.text_size));
                var lines: f32 = 1;
                var used: f32 = 0;
                var words = std.mem.tokenizeScalar(u8, hint.text, ' ');
                while (words.next()) |word| {
                    const letter_count: f32 = @floatFromInt(word.len);
                    if (used > 0 and used + 1 + letter_count > columns) {
                        lines += 1;
                        used = 0;
                    }
                    used += letter_count + @as(f32, if (used > 0) 1 else 0);
                }
                errdefer std.debug.print("\"{s}\" at {d}x{d} in {s}: {d} lines of {d:.0} in {d:.0} x {d:.0}\n", .{ hint.text, window[0], window[1], preset.name, lines, hint.text_size, hint.content.w, hint.content.h });
                try expect(hint.text.len > 60);
                try expect(lines * line_pitch * hint.text_size <= hint.content.h + 1);
                try expect(hint.text_size >= 12 * ui.layout.scaleFor(window[1]) - 1);
            }
        }
    }
}

test "settings_page: a translation longer than a line ends with a whole letter, in a hint and in what it says" {
    // Three bytes a letter, and the cut at each place inside one.
    const phrase = "ระบบเก็บปุ่มนี้ไว้ใช้เอง ";
    for ([_][]const u8{ "", "a", "ab" }) |start| {
        var game = try Game.init(input);
        defer game.deinit();
        const session = game.session;
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);
        try line.appendSlice(allocator, start);
        while (line.items.len < 300) try line.appendSlice(allocator, phrase);
        try session.ops().setString(.{ .key = "settings.refused_system", .value = line.items });
        try session.ops().setString(.{ .key = "options.sticks.dead_zone.hint", .value = line.items });

        const seen = try Seen.open(&game, "controls");
        try seen.walkTo("Jump", "Down");
        try game.press("Return", 2);
        try game.press("PrintScreen", 2);
        const said = seen.says("Settings.hint");
        try expect(std.mem.indexOf(u8, said, phrase) != null);
        try expect(std.unicode.utf8ValidateSlice(said));

        try game.press("PageDown", 2);
        try seen.walkTo("Stick dead zone", "Down");
        const hint = seen.says("Settings.hint");
        try expect(std.mem.startsWith(u8, hint, start) and std.mem.indexOf(u8, hint, phrase) != null);
        try expect(std.unicode.utf8ValidateSlice(hint));
    }
}

test "settings_page: the engine's two screens measure clean on a television and in a small window" {
    var game = try Game.init(input);
    defer game.deinit();
    for ([_][]const u8{ "controls", "accessibility" }) |name| {
        for ([_][2]u32{ .{ 1920, 1080 }, .{ 800, 600 }, .{ 1280, 720 }, .{ 720, 1280 } }) |size| {
            const layout = try game.session.ops().screenLayout(allocator, .{ .screen = name, .width = size[0], .height = size[1] });
            defer Session.freeScreenLayout(allocator, layout);
            try expect(layout.widgets.len > 30);
            for (layout.findings) |finding| {
                // The line at the bottom wraps into two, which the rule does
                // not see: it is told of a line's whole width.
                if (std.mem.eql(u8, finding.widget, "Settings.hint") and size[0] < size[1]) continue;
                std.debug.print("{s} at {d}x{d}: {s} {s} {s}\n", .{ name, size[0], size[1], finding.widget, finding.rule, finding.detail });
                return error.TestUnexpectedResult;
            }
        }
    }
}
