const std = @import("std");
const touch_layout = @import("touch_layout.zig");
const action_map = @import("../runtime/action_map.zig");

const Layout = touch_layout.Layout;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The layout `text` (a whole `project.json`) gives, over the input map the
/// same file declares — what the web host hands the page.
fn layoutOf(text: []const u8) !Layout {
    const map = try action_map.fromManifestJson(allocator, text);
    return touch_layout.fromManifestJson(allocator, text, &map, null);
}

/// The sentences `zigame check` would say about `text`'s `web.touch`.
const Said = struct {
    lines: std.ArrayList([]u8) = .empty,

    fn of(text: []const u8) !Said {
        var said: Said = .{};
        errdefer said.deinit();
        // A file that is not JSON has the default map (and is `checkManifest`'s to report).
        const map = action_map.fromManifestJson(allocator, text) catch action_map.builtin();
        _ = try touch_layout.fromManifestJson(allocator, text, &map, &said.lines);
        return said;
    }

    fn mentions(self: *const Said, needle: []const u8) bool {
        for (self.lines.items) |line| {
            if (std.mem.indexOf(u8, line, needle) != null) return true;
        }
        return false;
    }

    fn deinit(self: *Said) void {
        for (self.lines.items) |line| allocator.free(line);
        self.lines.deinit(allocator);
    }
};

fn expectButton(button: touch_layout.Button, action: []const u8, label: []const u8, kind: std.meta.Tag(touch_layout.Send), name: []const u8) !void {
    try expectEqualStrings(action, button.action.slice());
    try expectEqualStrings(label, button.label.slice());
    try expectEqual(kind, std.meta.activeTag(button.send));
    try expectEqualStrings(name, button.send.name());
}

test "a project with no web.touch gets the left stick and the game's own buttons from its input map" {
    // Every template ships the built-in map: a stick for Horizontal/Vertical,
    // jump, fire and interact on the face buttons, pause on start.
    const layout = try layoutOf(
        \\{"name":"p"}
    );
    try expect(layout.enabled);
    try expectEqual(touch_layout.Stick.left, layout.stick);
    const buttons = layout.mainButtons();
    try expectEqual(@as(usize, 3), buttons.len);
    try expectButton(buttons[0], "jump", "Jump", .button, "south");
    try expectButton(buttons[1], "fire", "Fire", .button, "west");
    try expectButton(buttons[2], "interact", "Interact", .button, "north");
    const top = layout.topButtons();
    try expectEqual(@as(usize, 1), top.len);
    try expectButton(top[0], "pause", "Pause", .button, "start");
}

test "a game that names its controls has a touch button for those alone, and pause" {
    const layout = try layoutOf(
        \\{"input": {"controls": ["Horizontal", "jump"]}}
    );
    try expectEqual(touch_layout.Stick.left, layout.stick);
    try expectEqual(@as(usize, 1), layout.mainButtons().len);
    try expectButton(layout.mainButtons()[0], "jump", "Jump", .button, "south");
    try expectEqual(@as(usize, 1), layout.topButtons().len);
    try expectEqualStrings("pause", layout.topButtons()[0].action.slice());
}

test "web.touch false turns the controls off, and true is the default layout" {
    const off = try layoutOf(
        \\{"name":"p","web":{"touch":false}}
    );
    try expect(!off.enabled);
    const on = try layoutOf(
        \\{"name":"p","web":{"touch":true}}
    );
    try expect(on.enabled);
    try expectEqual(touch_layout.Stick.left, on.stick);
    try expectEqual(@as(usize, 3), on.mainButtons().len);
}

test "a block names the stick, the buttons in order with their labels, and an empty top row" {
    const layout = try layoutOf(
        \\{"name":"p","web":{"touch":{"stick":"dpad","buttons":[{"action":"interact","label":"Use"},"jump"],"top":[]}}}
    );
    try expectEqual(touch_layout.Stick.dpad, layout.stick);
    const buttons = layout.mainButtons();
    try expectEqual(@as(usize, 2), buttons.len);
    try expectButton(buttons[0], "interact", "Use", .button, "north");
    try expectButton(buttons[1], "jump", "Jump", .button, "south");
    try expectEqual(@as(usize, 0), layout.topButtons().len);
}

test "a block that leaves a part out gets that part's default" {
    const layout = try layoutOf(
        \\{"name":"p","web":{"touch":{"buttons":["fire"]}}}
    );
    try expectEqual(touch_layout.Stick.left, layout.stick);
    try expectEqual(@as(usize, 1), layout.mainButtons().len);
    try expectEqual(@as(usize, 1), layout.topButtons().len);
}

test "a button presses the action's gamepad button, else its trigger, else its key" {
    const layout = try layoutOf(
        \\{"name":"p","input":{
        \\  "Horizontal":{"kind":"axis","axes":["leftx"]},
        \\  "dash":{"keys":["Left Shift"]},
        \\  "gas":{"axes":["righttrigger"],"keys":["W"]},
        \\  "shoot":{"keys":["Space"],"buttons":["rightshoulder"],"axes":["lefttrigger"]}
        \\},"web":{"touch":{"buttons":["dash","gas","shoot"]}}}
    );
    const buttons = layout.mainButtons();
    try expectEqual(@as(usize, 3), buttons.len);
    try expectButton(buttons[0], "dash", "Dash", .key, "Left Shift");
    try expectButton(buttons[1], "gas", "Gas", .trigger, "righttrigger");
    try expectButton(buttons[2], "shoot", "Shoot", .button, "rightshoulder");
}

test "a keyboard-only game gets a stick that presses its direction keys, and key buttons" {
    const layout = try layoutOf(
        \\{"name":"p","input":{
        \\  "left":{"keys":["Left","A"]},"right":{"keys":["Right"]},"up":{"keys":["Up"]},"down":{"keys":["Down"]},
        \\  "jump":{"keys":["Space"]},"menu":{"keys":["Escape"]}
        \\}}
    );
    try expectEqual(touch_layout.Stick.keys, layout.stick);
    try expectEqualStrings("Left", layout.stick_keys[0].slice());
    try expectEqualStrings("Right", layout.stick_keys[1].slice());
    try expectEqualStrings("Up", layout.stick_keys[2].slice());
    try expectEqualStrings("Down", layout.stick_keys[3].slice());
    // The four directions are the stick's, never buttons of their own; Escape
    // is a menu key and goes to the top row.
    const buttons = layout.mainButtons();
    try expectEqual(@as(usize, 1), buttons.len);
    try expectButton(buttons[0], "jump", "Jump", .key, "Space");
    try expectEqual(@as(usize, 1), layout.topButtons().len);
    try expectButton(layout.topButtons()[0], "menu", "Menu", .key, "Escape");
}

test "a stick of keys is written as the key names for each direction" {
    const layout = try layoutOf(
        \\{"name":"p","web":{"touch":{"stick":{"left":"A","right":"D","up":"W"}}}}
    );
    try expectEqual(touch_layout.Stick.keys, layout.stick);
    try expectEqualStrings("A", layout.stick_keys[0].slice());
    try expectEqualStrings("D", layout.stick_keys[1].slice());
    try expectEqualStrings("W", layout.stick_keys[2].slice());
    try expectEqualStrings("", layout.stick_keys[3].slice());
}

test "a label defaults to the action's name in words, and a long one is cut on a character" {
    const layout = try layoutOf(
        \\{"name":"p","input":{"throw_bomb":{"buttons":["east"]}},
        \\ "web":{"touch":{"buttons":["throw_bomb",{"action":"throw_bomb","label":"Charge the big bomb now…"}]}}}
    );
    const buttons = layout.mainButtons();
    try expectEqualStrings("Throw bomb", buttons[0].label.slice());
    // 24 bytes at most, never part of "…" (bytes 24 to 26).
    try expectEqualStrings("Charge the big bomb now", buttons[1].label.slice());
}

test "what the block cannot use is skipped, the rest still works, and each is said" {
    const text =
        \\{"name":"p","input":{
        \\  "Horizontal":{"kind":"axis","axes":["leftx"]},
        \\  "jump":{"buttons":["south"]},"look":{"mouse":["left"]},
        \\  "a1":{"buttons":["east"]},"a2":{"buttons":["west"]},"a3":{"buttons":["north"]},
        \\  "a4":{"buttons":["leftshoulder"]},"a5":{"buttons":["rightshoulder"]},"a6":{"keys":["Q"]}
        \\},"web":{"touch":{"stick":"diagonal","buttons":["jump","nope","look",{"label":"x"},4,"a1","a2","a3","a4","a5","a6"],"top":"pause"}}}
    ;
    const layout = try layoutOf(text);
    // The stick falls back to its default; the six usable buttons are kept.
    try expectEqual(touch_layout.Stick.left, layout.stick);
    try expectEqual(@as(usize, touch_layout.max_buttons), layout.mainButtons().len);
    try expectEqualStrings("jump", layout.mainButtons()[0].action.slice());

    var said = try Said.of(text);
    defer said.deinit();
    try expect(said.mentions("\"diagonal\""));
    try expect(said.mentions("\"nope\""));
    try expect(said.mentions("\"look\""));
    try expect(said.mentions("no \"action\""));
    try expect(said.mentions("buttons[4]"));
    try expect(said.mentions("a6"));
    try expect(said.mentions("web.touch.top"));
    try expectEqual(@as(usize, 7), said.lines.items.len);
}

test "web.touch that is not false, true or an object is said, and the default plays" {
    const text =
        \\{"name":"p","web":{"touch":3}}
    ;
    const layout = try layoutOf(text);
    try expect(layout.enabled);
    try expectEqual(@as(usize, 3), layout.mainButtons().len);
    var said = try Said.of(text);
    defer said.deinit();
    try expectEqual(@as(usize, 1), said.lines.items.len);
    try expect(said.mentions("web.touch"));

    // `web` itself must be an object; a file that is not JSON is someone else's to report.
    var odd = try Said.of(
        \\{"name":"p","web":[]}
    );
    defer odd.deinit();
    try expectEqual(@as(usize, 1), odd.lines.items.len);
    var broken = try Said.of("{not json");
    defer broken.deinit();
    try expectEqual(@as(usize, 0), broken.lines.items.len);
}

test "a touch button sends one input: a chord is left out for the action's plain button, and alone gives it none" {
    const layout = try layoutOf(
        \\{"name":"p","input":{
        \\"Horizontal":{"kind":"axis","axes":["leftx"]},
        \\"throw":{"buttons":["leftshoulder+west","north"]},
        \\"taunt":{"buttons":["leftshoulder+south"],"keys":["Left Ctrl+T"]}}}
    );
    const buttons = layout.mainButtons();
    try expectEqual(@as(usize, 1), buttons.len);
    try expectButton(buttons[0], "throw", "Throw", .button, "north");
}
