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
const screen_ops = @import("../ops/screen_ops.zig");
const hud = @import("../gpu/hud.zig");
const ui_layout = @import("../ui/layout.zig");
const bidi = @import("../ui/bidi.zig");
const button_picture = @import("../ui/button_picture.zig");
const button_run = @import("../ui/button_run.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
/// One widget as the layout has it, or one piece of it.
pub const Node = ui_layout.Node;

/// Who draws the 3D models on the screens (docs/UI.md -> "A 3D model on a screen"), where
/// there is a graphics card: the page is told which picture is whose, and when to take it over.
pub const Pictures = struct {
    ctx: *anyopaque,
    /// Give every model among `nodes` its `picture`, drawn as it is to look now.
    prepareFn: *const fn (ctx: *anyopaque, session: *Session, nodes: []Node, width: u32, height: u32) void,
    /// Another number whenever `picture` has been drawn again.
    drawnFn: *const fn (ctx: *anyopaque, picture: u32) u64,
};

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
    /// The line begins at the right, by its first letter. The page turns it by itself.
    leftward: ?bool = null,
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
    /// An `Image` of a game made with 1.0 is not cut at its round corners; left out where
    /// it is, as all below is where there is nothing to say.
    cut: ?bool = null,
    // Lists and what scrolls (docs/UI.md -> "Lists").
    /// Which piece of a list a `part` is.
    part: ?[]const u8 = null,
    /// What of it can be seen.
    clip: ?[4]f32 = null,
    /// Its words in lines and in their places, from its left and top.
    runs: ?[]const Run = null,
    mark: ?[]const u8 = null,
    mark_rect: ?[4]f32 = null,
    /// A round bar, or the filled part of one.
    round: ?Round = null,
    /// A widget on its way (docs/UI.md -> "Movement"): how much bigger it is drawn, how far
    /// away, and how much of it is seen. Everything else here says how it stands at rest.
    drawn: ?[4]f32 = null,
    /// Its picture of a 3D model: which one (`zigame_web_model`), and which drawing of it.
    model: ?[2]u64 = null,
};

/// What of a ring, a pie or a cooldown's shade is there: between two turns from the top.
const Round = struct { shape: []const u8, box: [4]f32, from: f32, to: f32, thickness: f32, rounded: bool };

/// One line of words where the layout put it.
const Run = struct { text: []const u8, x: f32, y: f32 };

/// The field that is typed in, while one is: the page lets the browser make text of
/// the keys, and shows a phone's keyboard.
const Typing = struct {
    /// Where the caret is, for an input method's list.
    caret: [4]f32,
    /// A password: no browser learns it.
    secret: bool,
    multiline: bool,
    /// A pad types, with the keyboard on the screen: a phone's own stays away.
    pad: bool,
};

/// The buttons drawn between letters this frame (docs/CONTROLS.md → "Button
/// prompts"), each under the characters a line has for it
/// (`ui/button_run.zig`): what they are made of, in letters' heights, so the
/// page has no table of its own.
const ButtonPictures = struct {
    map: std.StringArrayHashMapUnmanaged(button_run.Picture) = .empty,

    /// Remember every picture in `line`, which must outlive the document.
    fn add(self: *ButtonPictures, arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}!void {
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

    pub fn jsonStringify(self: ButtonPictures, jws: anytype) !void {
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
    typing: ?Typing = null,
    /// Where things that have a menu are, when any has one: a finger that is held still
    /// there is the pointer's right button (`connectInput` in `web/zigame.js`).
    menus: ?[]const [4]f32 = null,
    /// Left out while no text has one.
    pictures: ?ButtonPictures = null,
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

/// `writeWith` where nobody draws the 3D models on the screens: their places stay empty.
pub fn write(
    scratch: std.mem.Allocator,
    session: *Session,
    width: u32,
    height: u32,
    out: *std.Io.Writer.Allocating,
) error{OutOfMemory}!void {
    return writeWith(scratch, session, width, height, null, out);
}

/// This frame's labels and widgets for a `width` x `height` canvas, as JSON in
/// `out` (cleared first). `scratch` is for the lists; everything in the
/// document is copied into `out`, so it outlives the world changing.
pub fn writeWith(
    scratch: std.mem.Allocator,
    session: *Session,
    width: u32,
    height: u32,
    pictures: ?Pictures,
    out: *std.Io.Writer.Allocating,
) error{OutOfMemory}!void {
    out.clearRetainingCapacity();
    var arena_state = std.heap.ArenaAllocator.init(scratch);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var items: std.ArrayList(hud.Item) = .empty;
    defer items.deinit(scratch);
    if (!session.hidesLabels()) try hud.collect(scratch, &session.world, width, height, &items);
    var nodes: std.ArrayList(ui_layout.Node) = .empty;
    defer nodes.deinit(session.allocator);
    try session.presentationNodes(width, height, &nodes);
    if (pictures) |drawer| drawer.prepareFn(drawer.ctx, session, nodes.items, width, height);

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
        .leftward = if (session.theme.draws_as_written and bidi.isNeeded(item.text) and bidi.beginsLeftward(item.text)) true else null,
    };
    const widgets = try scratch.alloc(Widget, nodes.items.len);
    defer scratch.free(widgets);
    var count: usize = 0;
    for (nodes.items) |*node| {
        // Scrolled out of sight, or gone.
        if (!node.isSeen() or !(node.drawn.zoom > 0) or !(node.drawn.seen > 0)) continue;
        widgets[count] = try describe(arena, node);
        if (pictures) |drawer| if (node.picture != 0) {
            widgets[count].model = .{ node.picture, drawer.drawnFn(drawer.ctx, node.picture) };
        };
        count += 1;
    }
    // The lines a widget's words are broken into are parts of its text.
    var buttons: ButtonPictures = .{};
    for (labels) |label| try buttons.add(arena, label.text);
    for (widgets[0..count]) |widget| try buttons.add(arena, widget.text);
    std.json.Stringify.value(Frame{
        .width = width,
        .height = height,
        .labels = labels,
        .widgets = widgets[0..count],
        .typing = typingOf(session),
        .menus = try menusOf(arena, session, width, height),
        .pictures = if (buttons.map.count() == 0) null else buttons,
        .colors = changeOf(session),
    }, .{ .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
}

fn menusOf(arena: std.mem.Allocator, session: *Session, width: u32, height: u32) error{OutOfMemory}!?[]const [4]f32 {
    var places: std.ArrayList([4]f32) = .empty;
    for (session.screens.shown()) |instance| {
        const world = &instance.world;
        if (world.entitiesWith(components.ContextMenu).len == 0) continue;
        if (!instance.takesPointer()) continue;
        for (try screen_ops.screenNodes(session, instance, width, height)) |*node| {
            if (node.part != .none or node.leaves or !node.isSeen() or !world.hasComponent(node.entity, components.ContextMenu)) continue;
            try places.append(arena, rectOf(if (node.clip) |clip| node.rect.meet(clip) else node.rect));
        }
    }
    return if (places.items.len == 0) null else places.items;
}

fn typingOf(session: *Session) ?Typing {
    const instance = session.screens.typingIn() orelse return null;
    const field = instance.world.getComponent(instance.view.typing, components.TextField) orelse return null;
    const caret = session.caretRect() orelse return null;
    return .{ .caret = rectOf(caret), .secret = field.password, .multiline = field.multiline, .pad = session.isPadTyping() };
}

/// One node for the page: the fields its painter draws from, each finite and
/// each word UTF-8.
fn describe(arena: std.mem.Allocator, node: *const ui_layout.Node) error{OutOfMemory}!Widget {
    return .{
        .kind = @tagName(node.kind),
        .rect = rectOf(node.rect),
        .color = lanes(node.color),
        .border_color = lanes(node.border_color),
        .border = finite(node.border),
        .radius = finite(node.radius),
        .text = if (node.words_apart) "" else try utf8(arena, node.text),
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
        .cut = if (node.kind == .image and !node.as_written) false else null,
        .part = if (node.part != .none) @tagName(node.part) else null,
        .clip = if (node.clip) |clip| rectOf(clip) else null,
        .runs = if (node.runs.len != 0) try runsOf(arena, node.runs) else null,
        .mark = if (node.mark != .none) @tagName(node.mark) else null,
        .mark_rect = if (node.mark != .none) rectOf(node.mark_rect) else null,
        .round = if (node.shape == .bar) null else .{
            .shape = @tagName(node.shape),
            .box = rectOf(node.content),
            .from = finite(node.turns[0]),
            .to = finite(node.turns[1]),
            .thickness = finite(node.thickness),
            .rounded = node.rounded,
        },
        .drawn = if (node.drawn.isRest()) null else lanes(.{ node.drawn.zoom, node.drawn.by[0], node.drawn.by[1], node.drawn.seen }),
    };
}

fn runsOf(arena: std.mem.Allocator, runs: []const ui_layout.Run) error{OutOfMemory}![]const Run {
    const lines = try arena.alloc(Run, runs.len);
    for (runs, lines) |run, *line| line.* = .{ .text = try utf8(arena, run.text), .x = finite(run.x), .y = finite(run.y) };
    return lines;
}

test {
    _ = @import("ui_frame_tests.zig");
}
