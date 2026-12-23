//! Tests of `{action:jump}` in a line (`button_prompt.zig`): which action and
//! whose, and what each device shows for it.
const std = @import("std");
const action_map = @import("../runtime/action_map.zig");
const button_names = @import("../runtime/button_names.zig");
const touch_layout = @import("../project/touch_layout.zig");
const button_prompt = @import("button_prompt.zig");
const button_run = @import("button_run.zig");

const Hands = button_prompt.Hands;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const game =
    \\{"input": {
    \\  "jump": {"keys": ["Space", "K"], "buttons": ["south"]},
    \\  "map": {"keys": ["M"]},
    \\  "ping": {"buttons": ["dpup"]},
    \\  "dodge": {"keys": ["Left Ctrl+D"], "axes": ["lefttrigger"]},
    \\  "weapon 2": {"keys": ["2"]},
    \\  "nothing": {},
    \\  "Horizontal": {"kind": "axis", "keys": ["D", "Right"], "negative_keys": ["A", "Left"], "axes": ["leftx"]},
    \\  "Vertical": {"kind": "axis", "keys": ["W", "Up"], "negative_keys": ["S", "Down"], "axes": ["-lefty"]},
    \\  "LookX": {"kind": "axis", "axes": ["MouseDX", "rightx"]}, "LookY": {"kind": "axis", "axes": ["-mousedy", "-righty"]},
    \\  "Zoom": {"kind": "axis", "keys": ["Up"], "negative_keys": ["Down"], "buttons": ["rightshoulder"], "negative_buttons": ["leftshoulder"]},
    \\  "down": {"keys": ["S"], "buttons": ["dpdown"]}, "right": {"keys": ["F"], "buttons": ["dpright"]},
    \\  "fireball": {"combo": ["down", "down+right", "jump"]}
    \\}}
;

/// The line `name` makes for `hands`, in words.
fn shown(map: *const action_map.ActionMap, name: []const u8, hands: Hands, buffer: []u8) ![]const u8 {
    const prompt = button_prompt.parse(map, name) orelse return "?";
    var line: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&line);
    try button_prompt.write(&writer, map, prompt, hands, .{});
    return button_run.plain(writer.buffered(), .{}, buffer);
}

test "button_prompt: an action shows what is on the device in hand, and the other's when it has none there" {
    var map = try action_map.fromManifestJson(allocator, game);
    defer map.deinit();
    const keyboard: Hands = .{};
    const xbox: Hands = .{ .family = .xbox };
    const playstation: Hands = .{ .family = .playstation };
    const rows = [_]struct { name: []const u8, hands: Hands, line: []const u8 }{
        .{ .name = "jump", .hands = keyboard, .line = "[Space]" },
        .{ .name = "Jump", .hands = xbox, .line = "[A]" },
        .{ .name = "jump", .hands = playstation, .line = "[Cross]" },
        .{ .name = "jump", .hands = .{ .family = .nintendo }, .line = "[B]" },
        // Only on the other device.
        .{ .name = "map", .hands = xbox, .line = "[M]" },
        .{ .name = "ping", .hands = .{ .pad = .playstation }, .line = "[D-pad up]" },
        .{ .name = "nothing", .hands = keyboard, .line = "—" },
        // Two at once, and a trigger.
        .{ .name = "dodge", .hands = keyboard, .line = "[Ctrl] + [D]" },
        .{ .name = "dodge", .hands = playstation, .line = "[L2]" },
        // Both ends of an axis, its stick, one way of it.
        .{ .name = "Horizontal", .hands = keyboard, .line = "[A][D]" },
        .{ .name = "Horizontal+", .hands = keyboard, .line = "[D]" },
        .{ .name = "Horizontal-", .hands = keyboard, .line = "[A]" },
        .{ .name = "Horizontal", .hands = xbox, .line = "[Left stick]" },
        .{ .name = "Horizontal-", .hands = xbox, .line = "[Left stick left]" },
        // `-lefty`: its positive end is up.
        .{ .name = "Vertical+", .hands = xbox, .line = "[Left stick up]" },
        .{ .name = "Vertical-", .hands = xbox, .line = "[Left stick down]" },
        .{ .name = "LookX-", .hands = keyboard, .line = "[Mouse]" },
        .{ .name = "LookX", .hands = keyboard, .line = "[Mouse]" },
        .{ .name = "LookX", .hands = xbox, .line = "[Right stick]" },
        .{ .name = "Zoom", .hands = xbox, .line = "[LB][RB]" },
        .{ .name = "Zoom", .hands = keyboard, .line = "[Down arrow][Up arrow]" },
        // Both ways a player walks, as one.
        .{ .name = "Horizontal,Vertical", .hands = keyboard, .line = "[W][A][S][D]" },
        .{ .name = "Horizontal, Vertical", .hands = xbox, .line = "[Left stick]" },
        .{ .name = "LookX,LookY", .hands = keyboard, .line = "[Mouse]" },
        .{ .name = "Horizontal,LookX", .hands = xbox, .line = "[Left stick][Right stick]" },
        .{ .name = "Zoom,Vertical", .hands = xbox, .line = "[LB][RB][Left stick]" },
        .{ .name = "Horizontal,Zoom", .hands = playstation, .line = "[Left stick][L1][R1]" },
        // Several in order.
        .{ .name = "fireball", .hands = keyboard, .line = "[S] [S]+[F] [Space]" },
        // A touch screen nobody has drawn on yet.
        .{ .name = "jump", .hands = .{ .family = .touch }, .line = "[Jump]" },
        .{ .name = "Horizontal,Vertical", .hands = .{ .family = .touch }, .line = "[Stick]" },
    };
    for (rows) |row| {
        var buffer: [256]u8 = undefined;
        try expectEqualStrings(row.line, try shown(&map, row.name, row.hands, &buffer));
    }
}

test "button_prompt: on the glass it is what the button says, the stick, and each step of a combo by its own" {
    const Case = struct { touch: []const u8, rows: []const [2][]const u8 };
    const cases = [_]Case{
        // The stick is the pad's left one; the d-pad's actions are on none.
        .{
            .touch = "{\"stick\":\"left\",\"buttons\":[{\"action\":\"jump\",\"label\":\"Hop!\"},\"fireball\"],\"top\":[\"map\"]}",
            .rows = &.{
                .{ "jump", "[Hop!]" },
                .{ "map", "[Map]" },
                .{ "Horizontal", "[Stick]" },
                .{ "Horizontal-", "[Stick left]" },
                .{ "Vertical+", "[Stick up]" },
                .{ "Horizontal,Vertical", "[Stick]" },
                // Not on the glass: what it is on elsewhere.
                .{ "Zoom", "[Down arrow][Up arrow]" },
                .{ "weapon 2", "[2]" },
                .{ "LookX", "[Mouse]" },
            },
        },
        .{ .touch = "{\"stick\":\"dpad\",\"buttons\":[\"jump\"],\"top\":[]}", .rows = &.{
            .{ "right", "[Stick right]" },
            .{ "ping", "[Stick up]" },
            .{ "fireball", "[Stick down] [Stick down]+[Stick right] [Jump]" },
            .{ "Horizontal", "[A][D]" },
        } },
        .{ .touch = "{\"stick\":{\"left\":\"A\",\"right\":\"D\",\"up\":\"W\"},\"buttons\":[],\"top\":[]}", .rows = &.{
            .{ "Horizontal", "[Stick]" },
            .{ "Horizontal-", "[Stick left]" },
            .{ "Horizontal+", "[Stick right]" },
            .{ "Vertical+", "[Stick up]" },
            .{ "jump", "[Space]" },
        } },
        .{ .touch = "{\"stick\":\"none\",\"buttons\":[\"right\"],\"top\":[]}", .rows = &.{
            .{ "right", "[Right]" },
            .{ "Horizontal,Vertical", "[W][A][S][D]" },
        } },
    };
    var map = try action_map.fromManifestJson(allocator, game);
    defer map.deinit();
    for (cases) |case| {
        const manifest = try std.fmt.allocPrint(allocator, "{{\"web\":{{\"touch\":{s}}}}}", .{case.touch});
        defer allocator.free(manifest);
        const layout = try touch_layout.fromManifestJson(allocator, manifest, &map, null);
        for (case.rows) |row| {
            var buffer: [256]u8 = undefined;
            errdefer std.debug.print("{s} on {s}\n", .{ row[0], case.touch });
            try expectEqualStrings(row[1], try shown(&map, row[0], .{ .family = .touch, .glass = &layout }, &buffer));
        }
    }
}

test "button_prompt: a number behind the name is a player, unless an action is called that" {
    var map = try action_map.fromManifestJson(allocator, game);
    defer map.deinit();
    try expectEqual(@as(u8, 1), button_prompt.parse(&map, "jump").?.player);
    try expectEqual(@as(u8, 2), button_prompt.parse(&map, " jump 2 ").?.player);
    try expectEqual(@as(u8, 3), button_prompt.parse(&map, "Horizontal- 3").?.player);
    try expectEqual(button_prompt.End.negative, button_prompt.parse(&map, "Horizontal- 3").?.end);
    try expectEqualStrings("weapon 2", button_prompt.parse(&map, "weapon 2").?.action.getName());
    try expectEqual(@as(u8, 1), button_prompt.parse(&map, "weapon 2").?.player);
    try expectEqual(@as(u8, 2), button_prompt.parse(&map, "Horizontal,Vertical 2").?.player);
    for ([_][]const u8{ "", " ", "jmp", "jump 0", "jump 99", "jump two", "jump+", "2", "-", "jump 2 3", ",", "Horizontal,", ",Vertical", "Horizontal,jump", "Horizontal,Vertical,LookX" }) |name| {
        try expect(button_prompt.parse(&map, name) == null);
    }
    try expect(button_prompt.isPrompt("action:jump"));
    try expect(!button_prompt.isPrompt("actions"));
}

test "button_prompt: no name and no room crashes it" {
    var map = try action_map.fromManifestJson(allocator, game);
    defer map.deinit();
    for (map.slice()) |*action| {
        for (0..40) |room| {
            var line: [40]u8 = undefined;
            var writer: std.Io.Writer = .fixed(line[0..room]);
            for (std.enums.values(button_names.Family)) |family| {
                button_prompt.write(&writer, &map, .{ .action = action }, .{ .family = family }, .{}) catch {};
            }
        }
    }
}

test "button_prompt: a text that asks for an action there is not is found, with the closest one" {
    var map = try action_map.fromManifestJson(allocator, game);
    defer map.deinit();
    const wrong = button_prompt.unanswered(&map, "{coins}: {action:jump}, {action:dogde}, {action:nope}").?;
    try expectEqualStrings("dogde", wrong.name);
    var buffer: [80]u8 = undefined;
    try expectEqualStrings(" (did you mean \"dodge\"?)", wrong.hint(&buffer));
    const far = button_prompt.unanswered(&map, "{action:open the hatch}").?;
    try expectEqualStrings("", far.hint(&buffer));
    for ([_][]const u8{ "{action:jump}{action:Horizontal-}{action:ping 3}", "{{action:jmp}", "{action:jmp", "{jmp}", "" }) |line| {
        try expect(button_prompt.unanswered(&map, line) == null);
    }
}
