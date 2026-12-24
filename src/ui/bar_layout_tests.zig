//! Rings, pies, cooldowns and dressed bars as rectangles: `bar_layout.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const BarShape = @import("../components/bar.zig").Shape;
const Page = @import("page_test_kit.zig").Page;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const setString = components.ui_common.setString;

fn bar(shape: BarShape, share: f32) components.Bar {
    return .{ .shape = shape, .max = 1, .value = share, .resolved = true, .size = .{ 140, 70, 0, 0 } };
}

fn filledOf(page: *Page, name: []const u8) !layout.Node {
    for (page.nodes) |node| if (node.part == .filled and std.mem.eql(u8, node.name, name)) return node;
    return error.NothingFilled;
}

fn expectTurns(from: f32, to: f32, node: layout.Node) !void {
    try std.testing.expectApproxEqAbs(from, node.turns[0], 1e-5);
    try std.testing.expectApproxEqAbs(to, node.turns[1], 1e-5);
}

test "ui.bar_layout: a ring is the biggest circle its box has room for, and closes the way a clock goes" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Ring", page.root, bar(.ring, 0.25));
    var thin = bar(.ring, 0.5);
    thin.thickness = 6;
    thin.radius = 0;
    _ = try page.add("Thin", page.root, thin);
    _ = try page.add("Pie", page.root, bar(.pie, 0.5));
    _ = try page.layOut();
    const ring = try page.node("Ring");
    try expectEqual(layout.Rect{ .x = ring.rect.x + 35, .y = ring.rect.y, .w = 70, .h = 70 }, ring.content);
    try expectEqual(@as(f32, 10), ring.thickness);
    try expectEqual(@as(f32, 35), ring.radius);
    try expectTurns(0, 1, ring);
    const part = try filledOf(&page, "Ring");
    try expectTurns(0, 0.25, part);
    try expectEqual(ring.content, part.content);
    try expect(part.rounded and !(try filledOf(&page, "Thin")).rounded);
    try expectEqual(@as(f32, 6), (try filledOf(&page, "Thin")).thickness);
    try expectEqual(@as(f32, 0), (try filledOf(&page, "Pie")).thickness);
}

test "ui.bar_layout: a gauge begins where it says and is open where it says, either way round" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var gauge = bar(.ring, 0.5);
    gauge.start = -120;
    gauge.arc = 240;
    _ = try page.add("Gauge", page.root, gauge);
    gauge.start = 120;
    gauge.direction = .right_to_left;
    _ = try page.add("Back", page.root, gauge);
    _ = try page.layOut();
    try expectTurns(-1.0 / 3.0, 1.0 / 3.0, try page.node("Gauge"));
    try expectTurns(-1.0 / 3.0, 0, try filledOf(&page, "Gauge"));
    try expectTurns(-1.0 / 3.0, 1.0 / 3.0, try page.node("Back"));
    try expectTurns(0, 1.0 / 3.0, try filledOf(&page, "Back"));
}

test "ui.bar_layout: a cooldown's shade is over the whole box and sweeps off it from the top" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Whole", page.root, bar(.sweep, 1));
    _ = try page.add("Late", page.root, bar(.sweep, 0.25));
    _ = try page.add("Ready", page.root, bar(.sweep, 0));
    _ = try page.layOut();
    try expectTurns(0, 1, try filledOf(&page, "Whole"));
    // Three quarters of the time are over: from the top round to nine o'clock is clear.
    const late = try filledOf(&page, "Late");
    try expectTurns(0.75, 1, late);
    try expectEqual((try page.node("Late")).rect, late.content);
    try expect(late.color[3] > 0.5 and late.color[3] < 0.9);
    // Nothing is behind it, and when it is over nothing is there.
    try expectEqual(@as(f32, 0), (try page.node("Late")).color[3]);
    try std.testing.expectError(error.NothingFilled, filledOf(&page, "Ready"));
}

test "ui.bar_layout: a style dresses a bar, and the picture of its filled part is uncovered and not squeezed" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    page.theme = try theme_mod.fromJson(
        \\{"styles":{"life":{"image":"ui/frame.png","image_slice":12,"padding":10,"radius":0},
        \\ "life_filled":{"image":"ui/blood.png"},"mana":{"border":2,"border_color":"#ffffff","fill":"#000000"},"mana_filled":{"fill":"#0000ff"}}}
    );
    var life = bar(.bar, 0.5);
    life.size = .{ 420, 40, 0, 0 };
    setString(&life.style, &life.style_len, "life");
    _ = try page.add("Life", page.root, life);
    setString(&life.style, &life.style_len, "mana");
    _ = try page.add("Mana", page.root, life);
    _ = try page.layOut();
    const frame = try page.node("Life");
    try expectEqualStrings("ui/frame.png", frame.texture);
    try expectEqual(@as(f32, 12), frame.image_inset);
    const blood = try filledOf(&page, "Life");
    try expectEqualStrings("ui/blood.png", blood.texture);
    try expectEqual(layout.Rect{ .x = frame.rect.x + 10, .y = frame.rect.y + 10, .w = 400, .h = 20 }, blood.rect);
    try expectEqual(layout.Rect{ .x = frame.rect.x + 10, .y = frame.rect.y + 10, .w = 200, .h = 20 }, blood.clip.?);
    // With no picture it is a box, inside the border.
    const mana = try filledOf(&page, "Mana");
    try expectEqual((416.0 / 2.0), mana.rect.w);
    try expectEqual([4]f32{ 0, 0, 1, 1 }, mana.color);
}

test "ui.bar_layout: a bar that says none of it is the one node it always was" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Plain", page.root, bar(.bar, 0.5));
    _ = try page.layOut();
    try expectEqual(@as(usize, 0), page.pieces(.filled));
    const plain = try page.node("Plain");
    try expectEqual(BarShape.bar, plain.shape);
    try expectEqual(layout.Rect{ .x = plain.rect.x, .y = plain.rect.y, .w = 70, .h = 70 }, plain.fill_rect);
    try expectEqual(@as(f32, 0), plain.border);
}

test "ui.bar_layout: in a list's row both ends of a bar are the row's" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Party", "party", 400, 300);
    var health = bar(.bar, 0);
    health.max = 100;
    health.setSource("{item.health}");
    health.setMaxSource("{item.most}");
    _ = try page.add("Health", list, health);
    const party = try page.store.open("party");
    try party.replace(&.{
        &.{ .{ .name = "health", .value = .{ .number = 30 } }, .{ .name = "most", .value = .{ .number = 40 } } },
        &.{.{ .name = "health", .value = .{ .number = 30 } }},
    });
    _ = try page.layOut();
    var shares: [2]f32 = undefined;
    var found: usize = 0;
    for (page.nodes) |node| if (node.kind == .bar) {
        shares[found] = node.fill;
        found += 1;
    };
    try expectEqual(@as(usize, 2), found);
    try expectEqual(@as(f32, 0.75), shares[0]);
    // A row that says no most has the one the bar's file says.
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), shares[1], 1e-6);
}
