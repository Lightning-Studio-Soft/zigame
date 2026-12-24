//! **What a page paints over the canvas**: this frame's HUD labels and screen
//! widgets as one JSON document (docs/WEB.md -> "The screens and the HUD").
//!
//! Natively both are painted by dvui over SDL (`gpu/hud_dvui.zig`), which a
//! browser has neither of. The page paints them instead, with the canvas's 2D
//! context on a layer above the WebGPU canvas (`web/zigame-ui.js`), from exactly
//! the lists the native overlay paints: `hud.collect` for the labels and
//! `Session.presentationNodes` for the widgets — the same layout pass, so a
//! button is where the lint, the hit test and the native frame say it is.
//! Labels first, widgets over them: a screen's dimmer covers the HUD, as natively.
const std = @import("std");
const ops_mod = @import("../ops/ops.zig");
const player_ops = @import("../ops/player_ops.zig");
const color_vision = @import("../runtime/color_vision.zig");
const hud = @import("../gpu/hud.zig");
const ui_layout = @import("../ui/layout.zig");
const button_picture = @import("../ui/button_picture.zig");
const button_run = @import("../ui/button_run.zig");

const Session = ops_mod.Session;

/// One HUD `Label`, placed.
const Label = struct {
    text: []const u8,
    x: f32,
    y: f32,
    align_x: f32,
    align_y: f32,
    size: u16,
    color: [4]f32,
    font: []const u8,
    bold: bool,
    outline: f32,
    outline_color: [4]f32,
    shadow: f32,
    shadow_color: [4]f32,
    keep_inside: bool,
};

/// One widget, in the target's physical pixels (`ui_layout.Node`, minus the
/// fields only the lint reads).
const Widget = struct {
    kind: []const u8,
    rect: [4]f32,
    color: [4]f32,
    border_color: [4]f32,
    border: f32,
    radius: f32,
    text: []const u8,
    text_size: f32,
    text_color: [4]f32,
    align_x: f32,
    wrap: bool,
    bold: bool,
    outline: f32,
    outline_color: [4]f32,
    shadow: f32,
    font: []const u8,
    texture: []const u8,
    fit: []const u8,
    fill_rect: [4]f32,
    focused: bool,
    dim: f32,
    // Glow and a panel's picture (docs/UI.md -> "Styles and glow").
    glow: f32,
    glow_color: [4]f32,
    glow_strength: f32,
    image_slice: f32,
    image_inset: f32,
};

/// The buttons drawn between letters this frame (docs/CONTROLS.md → "Button
/// prompts"), each under the characters a line has for it
/// (`ui/button_run.zig`): what they are made of, in letters' heights, so the
/// page has no table of its own.
const Pictures = struct {
    map: std.StringArrayHashMapUnmanaged(button_run.Picture) = .empty,

    /// Remember every picture in `line`, which must outlive the document.
    fn add(self: *Pictures, arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}!void {
        if (!button_run.has(line)) return;
        var runs = button_run.iterate(line);
        while (true) {
            const from = runs.at;
            switch (runs.next() orelse return) {
                .words => {},
                .picture => |picture| try self.map.put(arena, line[from..runs.at], picture),
            }
        }
    }

    pub fn jsonStringify(self: Pictures, jws: anytype) !void {
        try jws.beginObject();
        for (self.map.keys(), self.map.values()) |characters, picture| {
            const drawing = button_picture.of(picture.shape, picture.mark);
            try jws.objectField(characters);
            try jws.beginObject();
            inline for (.{ .width, .letters, .room }) |field| {
                try jws.objectField(@tagName(field));
                try jws.write(@field(drawing, @tagName(field)));
            }
            try jws.objectField("height");
            try jws.write(button_picture.height);
            try jws.objectField("margin");
            try jws.write(button_picture.margin);
            try jws.objectField("legend");
            try jws.write(picture.legend);
            try jws.objectField("ops");
            try jws.beginArray();
            for (drawing.slice()) |op| try writePart(jws, op);
            try jws.endArray();
            try jws.endObject();
        }
        try jws.endObject();
    }

    /// `[kind, tone, numbers…]`: a box its corners and their roundness above
    /// and below, a shape its points, a line whether it is closed, how thick it
    /// is and its points, letters their middle.
    fn writePart(jws: anytype, op: button_picture.Op) !void {
        try jws.beginArray();
        try jws.write(@tagName(op));
        try jws.write(@tagName(op.tone()));
        switch (op) {
            .box => |box| for ([_]f32{ box.from[0], box.from[1], box.to[0], box.to[1], box.upper, box.lower }) |number| try jws.write(number),
            .shape => |shape| for (shape.points.slice()) |point| for (point) |number| try jws.write(number),
            .line => |line| {
                try jws.write(line.closed);
                try jws.write(line.thickness);
                for (line.points.slice()) |point| for (point) |number| try jws.write(number);
            },
            .letters => |letters| for (letters.at) |number| try jws.write(number),
        }
        try jws.endArray();
    }
};

/// The document.
const Frame = struct {
    width: u32,
    height: u32,
    labels: []const Label,
    widgets: []const Widget,
    /// Left out while no text has one.
    pictures: ?Pictures = null,
    /// What the player wants every colour changed by (docs/CONTROLS.md →
    /// "Colours"), the canvas' and these: the three rows of
    /// `color_vision.Matrix`, over linear light. Left out while they want none.
    colors: ?[12]f32 = null,
};

fn changeOf(session: *Session) ?[12]f32 {
    const matrix: color_vision.Matrix = player_ops.colorChange(session) orelse return null;
    return matrix[0] ++ matrix[1] ++ matrix[2];
}

fn rectOf(rect: ui_layout.Rect) [4]f32 {
    return lanes(.{ rect.x, rect.y, rect.w, rect.h });
}

// ─── What JSON.parse accepts ───────────────────────────
// std.json writes an f32 infinity as a bare `inf` and a string that is not
// UTF-8 as an array of numbers — both of which a page's `JSON.parse` refuses,
// stopping the web game where the native overlay painted on. Every number the
// document carries is finite and every string is UTF-8.

fn finite(value: f32) f32 {
    return if (std.math.isFinite(value)) value else 0;
}

fn lanes(values: [4]f32) [4]f32 {
    return .{ finite(values[0]), finite(values[1]), finite(values[2]), finite(values[3]) };
}

/// `text` when it is UTF-8, else a copy with every bad byte as U+FFFD.
fn utf8(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    if (std.unicode.utf8ValidateSlice(text)) return text;
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < text.len) {
        const length = std.unicode.utf8ByteSequenceLength(text[index]) catch 0;
        if (length != 0 and index + length <= text.len and std.unicode.utf8ValidateSlice(text[index .. index + length])) {
            try out.appendSlice(arena, text[index .. index + length]);
            index += length;
        } else {
            try out.appendSlice(arena, "\u{FFFD}");
            index += 1;
        }
    }
    return out.items;
}

/// This frame's labels and widgets for a `width` x `height` canvas, as JSON in
/// `out` (cleared first). `scratch` is for the lists; everything in the
/// document is copied into `out`, so it outlives the world changing.
pub fn write(
    scratch: std.mem.Allocator,
    session: *Session,
    width: u32,
    height: u32,
    out: *std.Io.Writer.Allocating,
) error{OutOfMemory}!void {
    out.clearRetainingCapacity();
    var arena_state = std.heap.ArenaAllocator.init(scratch);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var items: std.ArrayList(hud.Item) = .empty;
    defer items.deinit(scratch);
    try hud.collect(scratch, &session.world, width, height, &items);
    var nodes: std.ArrayList(ui_layout.Node) = .empty;
    defer nodes.deinit(session.allocator);
    try session.presentationNodes(width, height, &nodes);

    const labels = try scratch.alloc(Label, items.items.len);
    defer scratch.free(labels);
    for (items.items, labels) |item, *label| label.* = .{
        .text = try utf8(arena, item.text),
        .x = finite(item.x),
        .y = finite(item.y),
        .align_x = finite(item.align_x),
        .align_y = finite(item.align_y),
        .size = item.size_px,
        .color = lanes(item.color),
        .font = try utf8(arena, item.font),
        .bold = item.bold,
        .outline = finite(item.outline),
        .outline_color = lanes(item.outline_color),
        .shadow = finite(item.shadow),
        .shadow_color = lanes(item.shadow_color),
        .keep_inside = item.keep_inside,
    };
    const widgets = try scratch.alloc(Widget, nodes.items.len);
    defer scratch.free(widgets);
    for (nodes.items, widgets) |node, *widget| widget.* = .{
        .kind = @tagName(node.kind),
        .rect = rectOf(node.rect),
        .color = lanes(node.color),
        .border_color = lanes(node.border_color),
        .border = finite(node.border),
        .radius = finite(node.radius),
        .text = try utf8(arena, node.text),
        .text_size = @max(finite(node.text_size), @as(f32, @floatFromInt(hud.min_size_px))),
        .text_color = lanes(node.text_color),
        .align_x = finite(node.align_x),
        .wrap = node.wrap,
        .bold = node.bold,
        .outline = finite(node.outline),
        .outline_color = lanes(node.outline_color),
        .shadow = finite(node.shadow),
        .font = try utf8(arena, node.font),
        .texture = try utf8(arena, node.texture),
        .fit = @tagName(node.fit),
        .fill_rect = rectOf(node.fill_rect),
        .focused = node.focused,
        .dim = finite(node.dim),
        .glow = finite(node.glow),
        .glow_color = lanes(node.glow_color),
        .glow_strength = finite(node.glow_strength),
        .image_slice = finite(node.image_slice),
        .image_inset = finite(node.image_inset),
    };
    var pictures: Pictures = .{};
    for (labels) |label| try pictures.add(arena, label.text);
    for (widgets) |widget| try pictures.add(arena, widget.text);
    std.json.Stringify.value(Frame{
        .width = width,
        .height = height,
        .labels = labels,
        .widgets = widgets,
        .pictures = if (pictures.map.count() == 0) null else pictures,
        .colors = changeOf(session),
    }, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
}

test {
    _ = @import("ui_frame_tests.zig");
}
