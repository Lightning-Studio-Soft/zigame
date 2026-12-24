//! **A picture on a button** (docs/UI.md -> "A picture on a button"): beside its words,
//! over or under them, or alone. The picture and the words are one thing in the middle.
const std = @import("std");
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const look_mod = @import("look.zig");

const Button = components.Button;
const Node = layout.Node;
const Pass = layout.Pass;
const Rect = layout.Rect;
const Error = Pass.Error;

/// Between the picture and the words, and round a picture that is alone, pixels at
/// 1080p.
const gap: f32 = 10;
const edge: f32 = 6;
/// How big it is of the words' height, and how solid on a button that is off.
const words_share: f32 = 1.3;
const off_share: f32 = 0.4;

fn isBeside(button: *const Button) bool {
    return button.icon_side == .left or button.icon_side == .right;
}

/// How big the picture is. `box` is the button's, for one that has no words.
fn sizeOf(pass: *Pass, button: *const Button, node: *const Node, box: Rect) f32 {
    if (button.icon_size > 0) return @round(@min(button.icon_size, layout.max_coordinate) * pass.scale);
    if (node.text.len != 0) return @round(node.text_size * words_share);
    return @max(@min(box.w, box.h) - @round(edge * pass.scale) * 2, 0);
}

/// How big the words and the picture are together, for a button that is as big as what
/// is on it.
pub fn withPicture(pass: *Pass, button: *const Button, node: *const Node, words: [2]f32) [2]f32 {
    if (button.icon_len == 0) return words;
    const tall = @round(pass.options.theme.button_height * pass.scale);
    const size = sizeOf(pass, button, node, .{ .w = tall, .h = tall });
    if (node.text.len == 0) return .{ size, size };
    const air = @round(gap * pass.scale);
    return if (isBeside(button)) .{ words[0] + air + size, @max(words[1], size) } else .{ @max(words[0], size), words[1] + air + size };
}

/// The picture of a button that has one, and its words beside it. `node` is the button,
/// not yet among the others.
pub fn place(pass: *Pass, button: *const Button, node: *Node) Error!?Node {
    if (button.icon_len == 0) return null;
    const texture = try pass.pictureLine(button.getIcon());
    if (texture.len == 0) return null;
    const box = node.rect;
    const size = sizeOf(pass, button, node, box);
    var at = Rect{ .x = box.x + (box.w - size) / 2, .y = box.y + (box.h - size) / 2, .w = size, .h = size };
    if (node.text.len != 0 and pass.options.arena != null) {
        const air = @round(gap * pass.scale);
        const side = @round(edge * pass.scale);
        const metrics = pass.metricsOf(node);
        const text_size = layout.drawnSize(node.text_size);
        if (isBeside(button)) {
            const wide = @min(@ceil(metrics.width(node.text, text_size)), @max(box.w - size - air - side * 2, 0));
            const start = box.x + @round((box.w - wide - air - size) / 2);
            const is_left = button.icon_side == .left;
            at.x = if (is_left) start else start + wide + air;
            node.align_x = 0;
            try pass.setRuns(node, .{ .x = if (is_left) start + size + air else start, .y = box.y, .w = @max(wide, 1), .h = box.h }, .dots);
        } else {
            const tall = metrics.lineHeight(text_size);
            const start = box.y + @round((box.h - tall - air - size) / 2);
            const is_above = button.icon_side == .above;
            at.y = if (is_above) start else start + tall + air;
            try pass.setRuns(node, .{ .x = box.x + side, .y = if (is_above) start + size + air else start, .w = @max(box.w - side * 2, 1), .h = tall }, .dots);
        }
    }
    return .{
        .entity = node.entity,
        .kind = .part,
        .part = .picture,
        .name = node.name,
        .list = node.list,
        .row = node.row,
        .row_index = node.row_index,
        .rect = at.bounded().snapped(),
        .content = at.bounded().snapped(),
        .clip = node.clip,
        .texture = texture,
        .color = look_mod.faded(.{ 1, 1, 1, 1 }, if (node.enabled) 1 else off_share),
        .enabled = node.enabled,
    };
}

test {
    _ = @import("icon_layout_tests.zig");
}
