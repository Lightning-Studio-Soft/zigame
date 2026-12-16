//! **The `/input` sheet's Local play card** (`input_sheet_local_play.zig`):
//! the model with no GPU, and the card driven with a real mouse and real keys.
//!
//! Written before the card existed (round fixes12, 2026-12-10): the keyboard's
//! hands (`input.keyboard_hands`, `hand_names`) and the join actions
//! (`input.join_actions`) had a door in project.json, the CLI, MCP and Lua but
//! no click — the first run was `error.TagNotFound` on `input-local-play`.
const std = @import("std");
const local_play = @import("input_sheet_local_play.zig");
const sheet_tests = @import("input_sheet_tests.zig");
const harness_mod = @import("pane_test_harness.zig");
const action_map = @import("../runtime/action_map.zig");
const ui_lint = @import("ui_lint.zig");

const Fixture = sheet_tests.Fixture;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

// ─── The model ──────────────────────────────────────────────────────────────

test "local play: a hand's prefix is letters, digits and an underscore at the front of an action's name" {
    try expectEqualStrings("p1_", local_play.handPrefix("p1_light").?);
    try expectEqualStrings("player2_", local_play.handPrefix("player2_jump").?);
    try expect(local_play.handPrefix("light") == null);
    try expect(local_play.handPrefix("ui_accept") == null);
    try expect(local_play.handPrefix("p1light") == null);
    try expect(local_play.handPrefix("p1_") == null);
    try expect(local_play.handPrefix("1p_light") == null);
}

test "local play: the prefixes a map spells come sorted, once each, at most four" {
    var map: action_map.ActionMap = .{};
    defer map.deinit();
    for ([_][]const u8{ "p2_light", "p1_light", "p2_left", "jump", "p5_x", "p3_x", "p4_x", "P1_heavy" }) |name| {
        _ = try map.ensure(allocator, name);
    }
    const found = local_play.Prefixes.of(&map);
    try expectEqual(@as(usize, 4), found.count);
    try expectEqualStrings("p1_", found.get(0));
    try expectEqualStrings("p2_", found.get(1));
    try expectEqualStrings("p3_", found.get(2));
    try expectEqualStrings("p4_", found.get(3));
}

test "local play: the join actions a field spells, between spaces and commas; none is the defaults; too many are refused" {
    var names: [action_map.max_join_actions][]const u8 = undefined;
    const three = local_play.parseJoinActions("ui_accept, ui_join_start  light", &names).?;
    try expectEqual(@as(usize, 3), three.len);
    try expectEqualStrings("light", three[2]);
    try expectEqual(@as(usize, 0), local_play.parseJoinActions("  , ", &names).?.len);
    try expect(local_play.parseJoinActions("a b c d e f g h i", &names) == null);
}

test "local play: a hand field's placeholder is what the join screen calls a hand with no label" {
    var map: action_map.ActionMap = .{};
    defer map.deinit();
    for (1..action_map.max_hands + 1) |count| {
        map.hand_count = count;
        for (0..count) |index| {
            try expectEqualStrings(map.handName(index), local_play.defaultHandName(count, index));
        }
    }
}

// ─── The card, in a real frame ──────────────────────────────────────────────

/// No finding in the sheet's own files, and every sentence on the card whole.
fn expectClean(harness: *Harness, fixture: *Fixture) !void {
    try fixture.settle(12);
    var result = try harness.lintUi(fixture, allocator);
    defer result.dump.deinit();
    defer result.findings.deinit();
    var found: usize = 0;
    for (result.findings.items) |finding| {
        if (!std.mem.endsWith(u8, finding.src_file, "input_sheet.zig") and !std.mem.endsWith(u8, finding.src_file, "input_sheet_local_play.zig")) continue;
        std.debug.print("@{d}: {s}:{d}: {s}: {s}\n", .{ harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        found += 1;
    }
    try expectEqual(@as(usize, 0), found);
    const card = fixture.tagged(local_play.card_tag) orelse return error.TagNotFound;
    for (result.dump.frame.widgets) |*widget| {
        if (!widget.visible or !inside(widget.physical, card.rect)) continue;
        const cut = ui_lint.wordsCut(result.dump.frame.widgets, widget);
        if (cut == 0) continue;
        std.debug.print("@{d}: \"{s}\" at {s}:{d} is cut by {d:.2} px\n", .{ harness.scale, widget.text, widget.src_file, widget.src_line, cut });
        return error.WordsCut;
    }
}

fn inside(rect: ui_lint.Rect, surface: anytype) bool {
    const slack: f32 = 0.5;
    return rect.x >= surface.x - slack and rect.y >= surface.y - slack and
        rect.x + rect.w <= surface.x + surface.w + slack and rect.y + rect.h <= surface.y + surface.h + slack;
}

/// Whether the keyboard is on the widget tagged `tag`.
fn keyboardOn(fixture: *Fixture, tag: []const u8) bool {
    const win = fixture.harness.window();
    const found = win.tags.get(tag) orelse return false;
    const panel = win.subwindows.focused() orelse return false;
    const id = panel.focused_widget_id orelse return false;
    return id == found.id;
}

/// Press Tab until the keyboard has been on every one of `tags`.
fn tabReaches(fixture: *Fixture, tags: []const []const u8) !void {
    var seen: [8]bool = @splat(false);
    var presses: usize = 0;
    while (presses < 400) : (presses += 1) {
        var all = true;
        for (tags, 0..) |tag, index| {
            if (keyboardOn(fixture, tag)) seen[index] = true;
            if (!seen[index]) all = false;
        }
        if (all) return;
        try fixture.harness.open();
        try fixture.harness.pressKey(.tab);
        fixture.draw();
        try fixture.harness.close();
    }
    for (tags, 0..) |tag, index| if (!seen[index]) std.debug.print("Tab never reached {s}\n", .{tag});
    return error.KeyboardNeverReached;
}

/// Click a field, take out what it holds, type `text` and press Enter.
fn typeInto(fixture: *Fixture, tag: []const u8, text: []const u8, held: usize) !void {
    try fixture.clickTag(tag);
    try fixture.harness.open();
    try fixture.harness.pressKey(.end);
    for (0..held) |_| try fixture.harness.pressKey(.backspace);
    if (text.len > 0) try fixture.harness.typeText(text);
    fixture.draw();
    try fixture.harness.close();
    try fixture.harness.open();
    try fixture.harness.pressKey(.enter);
    fixture.draw();
    try fixture.harness.close();
    try fixture.settle(2);
}

fn manifestHas(fixture: *Fixture, needle: []const u8) !bool {
    const manifest = try fixture.session.project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest);
    return std.mem.indexOf(u8, manifest, needle) != null;
}

test "the /input sheet's Local play card splits the keyboard, labels a hand and names what joins, through set_input_map, at 1.0 and 1.75, lint clean, every control on the keyboard" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(1100 * scale), @intFromFloat(900 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        const map = &fixture.session.input_map;
        try fixture.settle(6);
        fixture.preview.openInput("");
        try fixture.settle(6);
        // A game for one has nothing to split and no seat to take.
        try expect(fixture.tagged(local_play.card_tag) == null);

        // Two fighters' actions, and two players at this machine.
        try fixture.session.ops().setInputMap(.{ .action = "p1_light", .keys = &.{"F"} });
        try fixture.session.ops().setInputMap(.{ .action = "p2_light", .keys = &.{"J"} });
        try fixture.session.ops().setInputMap(.{ .action = "", .local_players = 2 });
        try fixture.settle(6);
        try expect(fixture.tagged(local_play.card_tag) != null);
        try expect(fixture.tagged(local_play.split_tag) != null);
        try expectClean(&harness, &fixture);

        // Split: the hands the actions name, into project.json.
        try fixture.clickTag(local_play.split_tag);
        try expectEqual(@as(usize, 2), map.hand_count);
        try expectEqualStrings("p1_", map.handPrefix(0));
        try expectEqualStrings("p2_", map.handPrefix(1));
        try expect(try manifestHas(&fixture, "\"keyboard_hands\""));
        try expect(fixture.tagged(local_play.hand_name_tags[1]) != null);
        try expect(fixture.tagged(local_play.whole_tag) != null);
        try expectClean(&harness, &fixture);

        // Every control is on the keyboard.
        try tabReaches(&fixture, &.{ local_play.whole_tag, local_play.hand_name_tags[0], local_play.hand_name_tags[1], local_play.join_actions_tag });

        // The right hand's label, typed: the join screen's card says it.
        try typeInto(&fixture, local_play.hand_name_tags[1], "Arrows", 0);
        try expectEqualStrings("Arrows", map.handName(1));
        try expectEqualStrings("Left hand", map.handName(0));
        try expect(try manifestHas(&fixture, "\"name\": \"Arrows\""));

        // What joins: the defaults and a fighter's light attack.
        try typeInto(&fixture, local_play.join_actions_tag, "ui_accept, ui_join_start light", 0);
        try expectEqual(@as(usize, 3), map.join_action_count);
        try expectEqualStrings("light", map.join_actions[2].slice());
        try expect(try manifestHas(&fixture, "\"join_actions\""));
        try expectClean(&harness, &fixture);
        // Emptied, it is the defaults again, and the file says nothing.
        try typeInto(&fixture, local_play.join_actions_tag, "", "ui_accept ui_join_start light".len);
        try expectEqual(@as(usize, 0), map.join_action_count);
        try expect(!try manifestHas(&fixture, "\"join_actions\""));

        // The keyboard whole again; the join screen off and on.
        try fixture.clickTag(local_play.whole_tag);
        try expectEqual(@as(usize, 0), map.hand_count);
        try expect(!try manifestHas(&fixture, "\"keyboard_hands\""));
        try fixture.clickTag(local_play.join_screen_tag);
        try expect(!map.join_screen);
        try expect(try manifestHas(&fixture, "\"join_screen\": false"));
        try fixture.clickTag(local_play.join_screen_tag);
        try expect(map.join_screen);
        try expectClean(&harness, &fixture);
    }
}
