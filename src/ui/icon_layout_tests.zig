//! A picture on a button: `icon_layout.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const IconSide = @import("../components/button.zig").IconSide;
const Page = @import("page_test_kit.zig").Page;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn button(label: []const u8, side: IconSide) components.Button {
    var made = components.Button{ .size = .{ 300, 120, 0, 0 }, .icon_side = side };
    made.setLabel(label);
    made.setIcon("ui/sword.png");
    return made;
}

/// The picture of the button called `name`, and the button.
fn both(page: *Page, name: []const u8) ![2]layout.Node {
    for (page.nodes, 0..) |node, index| {
        if (node.kind == .button and std.mem.eql(u8, node.name, name)) {
            try expectEqual(layout.Part.picture, page.nodes[index + 1].part);
            try expectEqual(@as(?usize, index), page.nodes[index + 1].parent);
            return .{ page.nodes[index + 1], node };
        }
    }
    return error.NoSuchButton;
}

test "ui.icon_layout: the picture and the words are one thing in the middle, on whichever side it is" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Left", page.root, button("Attack", .left));
    _ = try page.add("Right", page.root, button("Attack", .right));
    _ = try page.add("Above", page.root, button("Attack", .above));
    _ = try page.add("Below", page.root, button("Attack", .below));
    _ = try page.layOut();
    const left, const on_left = try both(&page, "Left");
    const words_left = on_left.rect.x + on_left.runs[0].x;
    const words_right = words_left + on_left.runs[0].w;
    try expect(left.rect.right() < words_left);
    // As far from one edge as from the other.
    try std.testing.expectApproxEqAbs(left.rect.x - on_left.rect.x, on_left.rect.right() - words_right, 1.5);
    const right, const on_right = try both(&page, "Right");
    try expect(right.rect.x > on_right.rect.x + on_right.runs[0].x + on_right.runs[0].w);
    const above, const on_above = try both(&page, "Above");
    try expect(above.rect.bottom() < on_above.rect.y + on_above.runs[0].y);
    try std.testing.expectApproxEqAbs(on_above.rect.x + 150, above.rect.x + above.rect.w / 2, 0.5);
    const below, const on_below = try both(&page, "Below");
    try expect(below.rect.y > on_below.rect.y + on_below.runs[0].y + 20);
    try expectEqual(left.rect.w, below.rect.w);
}

test "ui.icon_layout: alone it fills the button, or is as big as it says" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var alone = button("", .left);
    alone.size = .{ 72, 72, 0, 0 };
    _ = try page.add("Slot", page.root, alone);
    alone.icon_size = 32;
    alone.enabled = false;
    _ = try page.add("Small", page.root, alone);
    _ = try page.layOut();
    const slot, const on_slot = try both(&page, "Slot");
    try expectEqual(on_slot.rect.inset(6, 6), slot.rect);
    try expectEqual([4]f32{ 1, 1, 1, 1 }, slot.color);
    const small, _ = try both(&page, "Small");
    try expectEqual(@as(f32, 32), small.rect.w);
    // Off, it is there and grey.
    try expect(small.color[3] < 0.5);
}

test "ui.icon_layout: a button that is as wide as what is on it has room for the picture" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var fitting = button("Attack", .left);
    fitting.width_mode = .fit;
    fitting.size = .{ 0, 0, 0, 0 };
    _ = try page.add("With", page.root, fitting);
    fitting.setIcon("");
    _ = try page.add("Without", page.root, fitting);
    _ = try page.layOut();
    const picture, const with = try both(&page, "With");
    const without = try page.node("Without");
    try expectEqual(without.rect.w + picture.rect.w + 10, with.rect.w);
    // Neither is cut.
    try expectEqual(@as(f32, 0), with.cut);
}

test "ui.icon_layout: a row with no picture for it has the button with its words alone" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Skills", "skills", 400, 400);
    var skill = button("{item.name}", .left);
    skill.size = .{ 300, 60, 0, 0 };
    skill.setIcon("ui/{item.icon}.png");
    _ = try page.add("Skill", list, skill);
    const skills = try page.store.open("skills");
    try skills.replace(&.{
        &.{ .{ .name = "name", .value = .{ .text = "Fire" } }, .{ .name = "icon", .value = .{ .text = "fire" } } },
        &.{.{ .name = "name", .value = .{ .text = "Ice" } }},
    });
    _ = try page.layOut();
    try expectEqual(@as(usize, 1), page.pieces(.picture));
    for (page.nodes) |node| if (node.part == .picture) try std.testing.expectEqualStrings("ui/fire.png", node.texture);
}
