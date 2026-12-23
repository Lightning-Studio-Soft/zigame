//! Tests of `{action:jump}` in a running game (`prompt_ops.zig`): a HUD label,
//! a screen's text and a line of `strings.json` show the button of whoever
//! reads them, in the map that player made, on the device they touched last;
//! and what a script reads stays the same on every machine.
const std = @import("std");
const components = @import("../components/mod.zig");
const action_map = @import("../runtime/action_map.zig");
const control_rows = @import("../runtime/control_rows.zig");
const ops_mod = @import("ops.zig");
const player_ops = @import("player_ops.zig");
const prompt_ops = @import("prompt_ops.zig");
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
    \\  "Horizontal": { "kind": "axis", "keys": ["D"], "negative_keys": ["A"], "axes": ["leftx"] } }
;

/// A line as a person reads it, a button by its name.
const Reader = struct {
    buffer: [512]u8 = undefined,

    fn plain(self: *Reader, line: []const u8) []const u8 {
        return ui.button_run.plain(line, .{}, &self.buffer);
    }

    /// The HUD label called `name`.
    fn label(self: *Reader, session: *Session, name: []const u8) []const u8 {
        const entity = session.findEntityByName(name) orelse return "?";
        return self.plain(session.world.getComponent(entity, components.Label).?.getText());
    }

    /// The text called `name` on the front screen.
    fn text(self: *Reader, session: *Session, name: []const u8) []const u8 {
        const front = session.screens.front() orelse return "?";
        const entity = ui.bindings.findByName(&front.world, name) orelse return "?";
        return self.plain(front.world.getComponent(entity, components.Text).?.getText());
    }

    fn value(self: *Reader, session: *Session, name: []const u8) []const u8 {
        var line: [256]u8 = undefined;
        return self.plain(prompt_ops.value(session, name, &line) orelse return "<none>");
    }
};

fn pad(game: *Game, button: []const u8) !void {
    try game.session.ops().injectInput(.{ .kind = .gamepad_button, .name = button, .frames = 2 });
    try game.session.ops().step(3);
}

/// Player `player` presses `binding` for `action` from now on.
fn remap(session: *Session, player: u8, action: []const u8, key: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const rows = try control_rows.build(arena.allocator(), &session.input_map);
    for (rows, 0..) |*row, index| {
        if (!std.ascii.eqlIgnoreCase(session.input_map.slice()[row.ends[0].action].getName(), action)) continue;
        return player_ops.assign(session, player, rows, index, .keyboard, 0, action_map.Binding.init(.key, key, 1), .both);
    }
    return error.TestUnexpectedResult;
}

test "prompt_ops: a HUD line shows the key, the controller's button once it is picked up, and what the player chose" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    session.local_people = true;
    _ = try session.ops().spawn(.{ .name = "Hint", .components_json = "{\"Label\":{\"text\":\"Press {action:jump} to jump, {action:Horizontal} to walk\"}}" });
    var reader: Reader = .{};
    try session.ops().step(1);
    try expectEqualStrings("Press [Space] to jump, [A][D] to walk", reader.label(session, "Hint"));
    try pad(&game, "west");
    try expectEqualStrings("Press [A] to jump, [Left stick] to walk", reader.label(session, "Hint"));
    try game.press("H", 1);
    try expectEqualStrings("Press [Space] to jump, [A][D] to walk", reader.label(session, "Hint"));
    try remap(session, 1, "jump", "J");
    try session.ops().step(1);
    try expectEqualStrings("Press [J] to jump, [A][D] to walk", reader.label(session, "Hint"));
    // What the scene file holds is what was written.
    const entity = session.findEntityByName("Hint").?;
    try expectEqualStrings("Press {action:jump} to jump, {action:Horizontal} to walk", session.world.getComponent(entity, components.Label).?.getTemplate());
}

test "prompt_ops: a screen's text and a line of strings.json show it too, and a script reads what was written" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    try session.strings.set("hop", "{action:jump} hops");
    try session.project.writeFile("ui/help.json",
        \\{"zigame_scene":1,"entities":[
        \\ {"id":0,"name":"Screen","parent":null,"components":{"Screen":{"name":"help"}}},
        \\ {"id":1,"name":"Line","parent":0,"components":{"Text":{"text":"Honk: {action:horn}"}}},
        \\ {"id":2,"name":"Hop","parent":0,"components":{"Text":{"text":"@hop"}}}]}
    );
    try session.ops().setPlayState(.stopped);
    const body = session.findEntityByName("Counts").?;
    try session.ops().setComponent(.{ .entity = body, .component = "Screens", .fields_json = "{\"screens\":[{\"name\":\"help\",\"path\":\"ui/help.json\"}]}" });
    session.local_people = true;
    try session.ops().setPlayState(.playing);
    try session.ops().step(1);
    try session.ops().showScreen(.{ .name = "help" });
    try session.ops().step(1);
    var reader: Reader = .{};
    try expectEqualStrings("Honk: [H]", reader.text(session, "Line"));
    try expectEqualStrings("[Space] hops", reader.text(session, "Hop"));
    try pad(&game, "leftshoulder");
    try expectEqualStrings("Honk: [X]", reader.text(session, "Line"));
    try expectEqualStrings("[A] hops", reader.text(session, "Hop"));

    // The same line on every machine of a match, and when a replay plays.
    var buffer: [256]u8 = undefined;
    try expectEqualStrings("Honk: {action:horn}", @import("screen_ops.zig").scriptUiGetText(session, "help", "Line", &buffer).?);
    try expectEqualStrings("@hop", @import("screen_ops.zig").scriptUiGetText(session, "help", "Hop", &buffer).?);

    // The layout in words says which button is drawn.
    const layout = try session.ops().screenLayout(allocator, .{ .screen = "help", .width = 1280, .height = 720 });
    defer Session.freeScreenLayout(allocator, layout);
    for (layout.widgets) |widget| {
        if (std.mem.eql(u8, widget.name, "Line")) try expectEqualStrings("Honk: [X]", widget.text);
    }
}

test "prompt_ops: a script is told what the player picked up, by its maker" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    session.local_people = true;
    try session.ops().setPlayState(.stopped);
    try session.project.writeFile("scripts/count.lua",
        \\function on_update(self, dt)
        \\  local known = { keyboard = 1, xbox = 2, playstation = 3, touch = 4 }
        \\  zigame.vars.set("pressed_ess", known[zigame.input.device()] or 99)
        \\end
    );
    try session.ops().setPlayState(.playing);
    try session.ops().step(2);
    try expectEqual(@as(f64, 1), game.count("pressed_ess"));
    try pad(&game, "south");
    try expectEqual(@as(f64, 2), game.count("pressed_ess"));
    try game.press("Space", 1);
    try session.ops().step(1);
    try expectEqual(@as(f64, 1), game.count("pressed_ess"));
    try game.press("Touch", 1);
    try session.ops().step(1);
    try expectEqual(@as(f64, 4), game.count("pressed_ess"));
}

test "prompt_ops: each player's own button, and a name there is no action for is no prompt" {
    var game = try Game.init(input);
    defer game.deinit();
    const session = game.session;
    session.local_people = true;
    var reader: Reader = .{};
    try remap(session, 2, "horn", "Q");
    try expectEqualStrings("[H]", reader.value(session, "action:horn"));
    try expectEqualStrings("[Q]", reader.value(session, "action:horn 2"));
    for ([_][]const u8{ "action:jmp", "action:", "coins", "level.time", "action:horn 40" }) |name| {
        try expectEqualStrings("<none>", reader.value(session, name));
    }
    // Too little room is a dash, never half a picture.
    var small: [4]u8 = undefined;
    try expectEqualStrings("—", prompt_ops.value(session, "action:horn", &small).?);
}
