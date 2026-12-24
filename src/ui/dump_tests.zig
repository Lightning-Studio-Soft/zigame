const std = @import("std");
const dump = @import("dump.zig");
const layout = @import("layout.zig");
const ui_lint = @import("../editor/ui_lint.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A screen root with two side-by-side widgets under it.
fn twoAcross(gap: f32) [3]layout.Node {
    return .{
        .{ .entity = 1, .kind = .screen, .name = "Root", .rect = .{ .w = 800, .h = 600 }, .content = .{ .w = 800, .h = 600 } },
        .{ .entity = 2, .parent = 0, .depth = 1, .kind = .bar, .name = "HealthBar", .rect = .{ .x = 20, .y = 20, .w = 300, .h = 30 }, .content = .{ .x = 20, .y = 20, .w = 300, .h = 30 } },
        .{ .entity = 3, .parent = 0, .depth = 1, .kind = .text, .name = "Coins", .rect = .{ .x = 320 + gap, .y = 20, .w = 300, .h = 30 }, .content = .{ .x = 320 + gap, .y = 20, .w = 300, .h = 30 } },
    };
}

fn hasRule(findings: *const ui_lint.Findings, rule: ui_lint.Rule, widget: []const u8) bool {
    for (findings.items) |finding| {
        if (finding.rule == rule and std.mem.eql(u8, finding.widget, widget)) return true;
    }
    return false;
}

test "a clean screen reports nothing" {
    const nodes = twoAcross(20);
    var findings = try dump.lint(allocator, &nodes, "ui/hud.json");
    defer findings.deinit();
    for (findings.items) |finding| {
        std.debug.print("unexpected: {s} {s} {s}\n", .{ @tagName(finding.rule), finding.widget, finding.message });
    }
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "two widgets of a row sharing pixels is an overlap, named by entity" {
    const nodes = twoAcross(-80);
    var findings = try dump.lint(allocator, &nodes, "ui/hud.json");
    defer findings.deinit();
    try expect(hasRule(&findings, .overlap, "Coins"));
    // The finding points at the FILE a person would open.
    try expectEqualStrings("ui/hud.json", findings.items[0].src_file);
}

test "what is on its way out is over what took its place, and nothing is wrong with that" {
    var nodes = twoAcross(-80);
    nodes[1].leaves = true;
    var findings = try dump.lint(allocator, &nodes, "ui/hud.json");
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "a widget outside its parent's content box is not contained" {
    var nodes = twoAcross(20);
    nodes[0].content = .{ .x = 100, .y = 100, .w = 200, .h = 200 };
    var findings = try dump.lint(allocator, &nodes, "ui/hud.json");
    defer findings.deinit();
    try expect(hasRule(&findings, .contained, "HealthBar"));
}

test "a line that cannot fit its box is clipped, but only once it is measured" {
    var nodes = twoAcross(20);
    nodes[2].text = "a very long line indeed";
    var unmeasured = try dump.lint(allocator, &nodes, "ui/hud.json");
    defer unmeasured.deinit();
    // Nobody measured it, so the rule says nothing rather than guessing.
    try expect(!hasRule(&unmeasured, .clipped, "Coins"));

    nodes[2].text_width = 640;
    var measured = try dump.lint(allocator, &nodes, "ui/hud.json");
    defer measured.deinit();
    try expect(hasRule(&measured, .clipped, "Coins"));
}

test "a button under the hit target is a finding, and a big one is not" {
    var nodes = twoAcross(20);
    nodes[2].kind = .button;
    nodes[2].rect.h = 12;
    var findings = try dump.lint(allocator, &nodes, "ui/hud.json");
    defer findings.deinit();
    try expect(hasRule(&findings, .hit_target, "Coins"));
}

test "the editor's own rules are skipped, so a game's screen is not judged as a property grid" {
    // Two rows of very different heights, 6 px apart: `grid` and `column`
    // would both have something to say, and neither is about a game.
    var nodes = twoAcross(6);
    nodes[2].rect.y = 60;
    nodes[2].rect.x = 20;
    var findings = try dump.lint(allocator, &nodes, "ui/hud.json");
    defer findings.deinit();
    for (findings.items) |finding| {
        try expect(finding.rule != .grid);
        try expect(finding.rule != .column);
        try expect(finding.rule != .centred);
        try expect(finding.rule != .snapped);
    }
    try expectEqual(@as(usize, dump.rules.len), dump.rules.len);
    try expectEqual(@as(usize, ui_lint.rule_count - dump.rules.len), dump.skipped.len);
}

/// A list 400 x 100 with 40 px rows, half a row scrolled out at the top, a name
/// and a price in each.
fn listNodes(comptime rows: usize) [2 + rows * 3]layout.Node {
    const room = layout.Rect{ .x = 0, .y = 0, .w = 400, .h = 100 };
    var out: [2 + rows * 3]layout.Node = undefined;
    out[0] = .{ .entity = 1, .kind = .screen, .name = "Root", .rect = .{ .w = 800, .h = 600 }, .content = .{ .w = 800, .h = 600 } };
    out[1] = .{ .entity = 2, .parent = 0, .depth = 1, .kind = .list, .name = "Goods", .rect = room, .content = room, .scroll = .vertical };
    for (0..rows) |place| {
        const at = 2 + place * 3;
        const top = @as(f32, @floatFromInt(place)) * 40 - 20;
        const box = layout.Rect{ .x = 0, .y = top, .w = 400, .h = 40 };
        const of_row = layout.Node{ .list = 2, .row = @intCast(place + 1), .row_index = @intCast(place), .clip = room };
        out[at] = of_row;
        out[at].entity = 2;
        out[at].kind = .part;
        out[at].part = .row;
        out[at].name = "Goods";
        out[at].parent = 1;
        out[at].rect = box;
        out[at].content = box;
        for ([2]layout.Entity{ 3, 4 }, [2][]const u8{ "Name", "Price" }, [2]f32{ 0, 300 }, 1..) |entity, name, left, step| {
            const inner = layout.Rect{ .x = left, .y = top, .w = 100, .h = 40 };
            out[at + step] = of_row;
            out[at + step].entity = entity;
            out[at + step].kind = .text;
            out[at + step].name = name;
            out[at + step].parent = at;
            out[at + step].rect = inner;
            out[at + step].content = inner;
        }
    }
    return out;
}

test "a row half out of its list is scrolled, and nothing is wrong with it" {
    var nodes = listNodes(3);
    var fine = try dump.lint(allocator, &nodes, "ui/shop.json");
    defer fine.deinit();
    try expectEqual(@as(usize, 0), fine.items.len);
    // Across the list a row has to fit.
    nodes[2].rect.w = 440;
    var wide = try dump.lint(allocator, &nodes, "ui/shop.json");
    defer wide.deinit();
    try expect(hasRule(&wide, .contained, "Goods"));
}

test "what is wrong in every row of a list is one finding, for the row where it is worst" {
    var nodes = listNodes(3);
    for ([_]f32{ 120, 180, 150 }, 0..) |wide, place| {
        nodes[2 + place * 3 + 1].text = "A sword of some length";
        nodes[2 + place * 3 + 1].text_width = wide;
    }
    var findings = try dump.lint(allocator, &nodes, "ui/shop.json");
    defer findings.deinit();
    try expectEqual(@as(usize, 1), findings.items.len);
    try expectEqualStrings("Name", findings.items[0].widget);
    try expectEqualStrings(
        "shows \"A sword of some length\", which needs 180.00 px of width in a 100.00 px box (80.00 px cut off on the right), in row 2 and 2 more",
        findings.items[0].message,
    );
}

test "words the layout put in lines are judged by those lines" {
    var nodes = twoAcross(20);
    const runs = [_]layout.Run{ .{ .text = "two", .x = 0, .y = 0, .w = 60 }, .{ .text = "lines", .x = 0, .y = 24, .w = 80 } };
    nodes[2].text = "two lines";
    // One line of it would be far too wide.
    nodes[2].text_width = 900;
    nodes[2].text_size = 18;
    nodes[2].runs = &runs;
    // 24 + 18 in a box 30 px tall.
    var findings = try dump.lint(allocator, &nodes, "ui/hud.json");
    defer findings.deinit();
    try expectEqual(@as(usize, 1), findings.items.len);
    try expectEqualStrings("shows \"two lines\", whose line box needs 42.00 px of height in a 30.00 px box (12.00 px cut off at the bottom)", findings.items[0].message);
    // What a row that is not there would say is no text of its own.
    nodes[2].text = "{item.description}";
    nodes[2].runs = &.{};
    var unknown = try dump.lint(allocator, &nodes, "ui/hud.json");
    defer unknown.deinit();
    try expectEqual(@as(usize, 0), unknown.items.len);
}

test "the tree prints one line per widget, indented by depth" {
    var nodes = twoAcross(20);
    nodes[1].text = "hp";
    nodes[1].fill = 0.5;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try dump.write(&nodes, &out.writer);
    var lines = std.mem.tokenizeScalar(u8, out.written(), '\n');
    const first = lines.next().?;
    try expect(std.mem.startsWith(u8, first, "Screen Root"));
    const second = lines.next().?;
    try expect(std.mem.startsWith(u8, second, "  Bar HealthBar"));
    try expect(std.mem.indexOf(u8, second, "fill=0.500") != null);
}
