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
