//! **A field as rectangles** (docs/UI.md -> "Typing"): its box, what is chosen in
//! it, its words, the line under what is half typed, and the caret.
//!
//! The words are moved so that the caret is in sight: along the line where there is
//! one, down the page where there are many.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const edit_mod = @import("edit.zig");
const field_shape = @import("field_shape.zig");
const font_metrics = @import("font_metrics.zig");
const graphemes = @import("graphemes.zig");
const layout = @import("layout.zig");
const look_mod = @import("look.zig");
const theme_mod = @import("theme.zig");
const text_rules = @import("text_rules.zig");
const view_mod = @import("view.zig");

const Entity = sparse_set.Entity;
const Node = layout.Node;
const Pass = layout.Pass;
const Rect = layout.Rect;
const Shape = field_shape.Shape;
const TextField = components.TextField;
const Error = Pass.Error;

/// Between the box and its words where no style says, pixels at 1080p.
const default_padding: f32 = 10;
/// What stands for a letter of a password.
const dot = "\u{2022}";
/// The caret's and the underline's width, pixels at 1080p.
const caret_width: f32 = 2;
/// How solid the box behind what is chosen is.
const chosen_share: f32 = 0.4;
/// Letters shown past the caret when it goes to where the line is cut.
const look_ahead: f64 = 32;

/// What the component says of what may be typed.
pub fn rulesOf(field: *const TextField) edit_mod.Rules {
    return .{ .max_length = @intCast(@max(field.max_length, 0)), .allow = field.getAllow(), .is_multiline = field.multiline };
}

/// Whether what stands in a field is what it asks for.
pub fn isRight(field: *const TextField, text: []const u8) bool {
    return text_rules.matches(field.getPattern(), text);
}

/// The text of `entity` as its screen has it. Null where nobody types: in a list's
/// row, and in a file being looked at.
fn liveOf(pass: *Pass, entity: Entity, field: *const TextField) Error!?*view_mod.Field {
    if (pass.options.is_design or !pass.row.isNone()) return null;
    const view = pass.options.view orelse return null;
    return try view.fieldFor(entity, try pass.plainLine(field.getText()), rulesOf(field));
}

/// The box of a field, and how its words look.
pub fn describe(pass: *Pass, node: *Node, entity: Entity, given: theme_mod.States) Error!void {
    const theme = pass.options.theme;
    const scale = pass.scale;
    const field = pass.world.getComponent(entity, TextField).?;
    const live = try liveOf(pass, entity, field);
    const text = if (live) |held| held.edit.getText() else try pass.plainLine(field.getText());
    const is_typing = live != null and pass.options.view.?.hasCaret(entity);
    var states = given;
    if (!field.enabled) states.insert(.disabled);
    if (is_typing) states.insert(.focus);
    // An empty field is not wrong yet.
    if (text.len != 0 and !isRight(field, text)) states.insert(.invalid);
    const style = styleOf(try pass.plainLine(field.getStyle()));
    const look = try pass.lookOf(style, states);
    const enabled = !states.contains(.disabled);
    look_mod.applyWords(node, theme, scale, .{
        .size = field.text_size,
        .color = try pass.plainLine(field.getTextColor()),
    }, look, if (enabled) "text" else "muted");
    // Its light is its box's: the words are a piece of their own.
    look_mod.applyBox(node, theme, scale, .{ .fill = try pass.plainLine(field.getColor()) }, look, "background");
    const thin = look_mod.strokePixels(1, scale);
    if (look == null) {
        node.border = thin;
        node.border_color = theme.muted;
    }
    if (states.contains(.focus) and theme.styleIn(style, .focus) == null) {
        node.border = @max(node.border, @round(theme.focus_ring * scale));
        node.border_color = theme.focus;
    }
    if (states.contains(.invalid) and theme.styleIn(style, .invalid) == null) {
        node.border = @max(node.border, thin);
        node.border_color = theme.danger;
    }
    if (!enabled and field.getTextColor().len == 0 and theme.styleIn(style, .disabled) == null) node.text_color = theme.muted;
    node.enabled = enabled;
    node.focusable = enabled and field.visible and (live == null or pass.options.view.?.mirror != entity);
    node.focused = states.contains(.focus);
    node.hovered = states.contains(.hover) and enabled;
    // What a dump and a search read: never what a password is.
    node.text = if (field.password) try dots(pass, text) else try pass.arena.dupe(u8, text);
    node.align_x = 0;
    node.wrap = field.multiline;
    const padding = paddingOf(pass, look);
    node.content = .{ .x = node.rect.x + padding, .y = node.rect.y, .w = @max(node.rect.w - padding * 2, 0), .h = node.rect.h };
    if (field.multiline) {
        const above = paddingAbove(pass, node, padding);
        node.content.y += above;
        node.content.h = @max(node.rect.h - above * 2, 0);
        node.scroll = .vertical;
    }
}

/// Over and under many lines: no more than one line has in a field as tall as a
/// button, so that a field that grows with its text begins as every other one.
fn paddingAbove(pass: *Pass, node: *const Node, padding: f32) f32 {
    const line = pass.metricsOf(node).lineHeight(layout.drawnSize(node.text_size));
    const button = @round(pass.options.theme.button_height * pass.scale);
    return @min(padding, @max(@floor((button - line) / 2), 0));
}

fn styleOf(named: []const u8) []const u8 {
    return if (named.len != 0) named else "field";
}

fn paddingOf(pass: *Pass, look: ?*const theme_mod.Style) f32 {
    const authored = if (look) |found| (if (found.padding >= 0) found.padding else default_padding) else default_padding;
    return @round(authored * pass.scale);
}

fn dots(pass: *Pass, text: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < text.len) : (index = graphemes.next(text, index)) try out.appendSlice(pass.arena, dot);
    return out.items;
}

/// How the words of the field `node` is stand in a room `wide`.
pub fn lookFor(field: *const TextField, node: *const Node, metrics: font_metrics.Metrics, wide: f32, scale: f32) field_shape.Look {
    return .{
        .metrics = metrics,
        .size = layout.drawnSize(node.text_size),
        .width = wide,
        .wraps = field.multiline,
        .mask = if (field.password) dot else "",
        .align_x = switch (field.text_align) {
            .start => null,
            .left => 0,
            .center => 0.5,
            .right => 1,
        },
        .caret = @max(@round(caret_width * scale), 1),
    };
}

/// How tall a field is by itself in a room `wide`: as its lines are.
pub fn naturalSize(pass: *Pass, node: *const Node, entity: Entity, wide: f32) Error![2]f32 {
    const field = pass.world.getComponent(entity, TextField).?;
    const live = try liveOf(pass, entity, field);
    const padding = paddingOf(pass, try pass.lookOf(styleOf(try pass.plainLine(field.getStyle())), .empty));
    const look = lookFor(field, node, pass.metricsOf(node), @max(wide - padding * 2, 0), pass.scale);
    const text = if (live) |held| (try field_shape.Shown.of(pass.working, &held.edit)).text else try pass.plainLine(field.getText());
    const shape = try Shape.of(pass.working, text, look);
    const button = @round(pass.options.theme.button_height * pass.scale);
    return .{ wide, @max(@ceil(shape.height()) + (if (field.multiline) paddingAbove(pass, node, padding) * 2 else 0), button) };
}

/// Everything in the box, which is node `index`.
pub fn layoutField(pass: *Pass, entity: Entity, index: usize, depth: u16) Error!void {
    if (pass.options.arena == null) return;
    const field = pass.world.getComponent(entity, TextField).?;
    const box = pass.out.items[index];
    const live = try liveOf(pass, entity, field);
    const view = pass.options.view;
    const is_typing = live != null and view.?.hasCaret(entity);
    const shown: field_shape.Shown = if (live) |held| try .of(pass.arena, &held.edit) else .{ .text = box.text, .caret = .{}, .chosen = .{ 0, 0 } };
    const is_hint = shown.text.len == 0;
    const text = if (is_hint) try pass.line(field.getPlaceholder()) else shown.text;

    var room = box.content;
    var look = lookFor(field, &box, pass.metricsOf(&box), room.w, pass.scale);
    if (is_hint) look.mask = "";
    var shape = try Shape.of(pass.working, text, look);
    const has_bar = field.multiline and shape.height() > room.h + 0.5 and !is_hint;
    if (has_bar) {
        room.w = @max(room.w - pass.barRoom(), 0);
        look.width = room.w;
        shape = try Shape.of(pass.working, text, look);
        // The room the letters have: what the pointer and the keys go by.
        pass.out.items[index].content = room;
    }
    var loose: view_mod.Area = .{};
    const area = if (live != null) try view.?.areaOf(entity) else &loose;
    const leads = pass.options.kept == null or pass.options.kept.?.leads;
    if (leads) {
        area.x.measure(if (field.multiline) 0 else shape.width / pass.scale, room.w / pass.scale);
        area.y.measure(if (field.multiline) shape.height() / pass.scale else 0, room.h / pass.scale);
        try follow(pass, area, &shape, live, shown.caret, is_typing);
    }
    const dx: f32 = @floatCast(@round(@min(area.x.offset * pass.scale, @max(shape.width - room.w, 0))));
    const dy: f32 = @floatCast(@round(@min(area.y.offset * pass.scale, @max(shape.height() - room.h, 0))));
    // On its one line the words stand in the middle of the box.
    const top = if (field.multiline) room.y - dy else @round(room.y + (room.h - shape.line_height) / 2);

    const outer = pass.clip;
    pass.clip = layout.seenThrough(outer, room.inset(-1, 0));
    defer pass.clip = outer;
    var drawing = Drawing{ .pass = pass, .shape = &shape, .owner = entity, .index = index, .depth = depth, .left = room.x - dx, .top = top, .room = room };
    if (is_typing and shown.chosen[0] != shown.chosen[1]) try drawing.chosen(shown.chosen, chosenColor(pass, field));
    // What is typed may be longer than the field, and scrolls in it; its hint may not.
    try drawing.words(&box, if (is_hint) hintColor(pass) else box.text_color, if (is_hint) .none else if (field.multiline) .vertical else .horizontal);
    if (is_typing) {
        if (shown.composed[0] != shown.composed[1]) try drawing.underline(shown.composed, box.text_color);
        try drawing.caret(if (is_hint) .{} else shown.caret, box.text_color, look.caret);
    }
    if (has_bar) try pass.addBar(entity, index, depth, .{ .x = box.content.right() - pass.barRoom(), .y = room.y, .w = pass.barRoom(), .h = room.h }, &area.y, true);
}

/// The caret into sight, once each time it moved: the wheel may leave it behind.
fn follow(pass: *Pass, area: *view_mod.Area, shape: *const Shape, live: ?*view_mod.Field, caret: edit_mod.Caret, is_typing: bool) Error!void {
    const held = live orelse return;
    if (!is_typing) {
        // Nobody types: a line too long for its field is read from its beginning.
        const first = try shape.place(pass.working, .{});
        if (!shape.look.wraps) area.x.jump(if (first.x > shape.width / 2) area.x.limit() else 0);
        held.seen = 0;
        return;
    }
    if (held.seen == held.edit.revision) return;
    held.seen = held.edit.revision;
    const at = try shape.place(pass.working, caret);
    if (shape.look.wraps) {
        const line: f64 = shape.line_height / pass.scale;
        const above = line * @as(f64, @floatFromInt(at.line));
        if (above < area.y.offset) area.y.jump(above) else if (above + line > area.y.offset + area.y.room) area.y.jump(above + line - area.y.room);
        return;
    }
    const x: f64 = at.x / pass.scale;
    const ahead = @min(look_ahead, area.x.room / 4);
    if (x < area.x.offset) {
        area.x.jump(x - ahead);
    } else if (x + shape.look.caret / pass.scale > area.x.offset + area.x.room) {
        area.x.jump(x + shape.look.caret / pass.scale - area.x.room);
    }
}

/// The style called `hint` says how, as it does for any quiet line.
fn hintColor(pass: *Pass) layout.Color {
    const theme = pass.options.theme;
    const hint = theme.style("hint") orelse return theme.muted;
    return theme.color(hint.getColor(), "muted");
}

/// What the style's `selected` part fills a box with, else the theme's accent, thin.
fn chosenColor(pass: *Pass, field: *const TextField) layout.Color {
    const theme = pass.options.theme;
    if (theme.styleIn(styleOf(field.getStyle()), .selected)) |found| {
        if (found.fill_len != 0) return theme.color(found.getFill(), "accent");
    }
    return look_mod.faded(theme.accent, chosen_share);
}

const Drawing = struct {
    pass: *Pass,
    shape: *const Shape,
    owner: Entity,
    index: usize,
    depth: u16,
    /// Where the text's own left and top are on the window.
    left: f32,
    top: f32,
    room: Rect,

    fn piece(self: *const Drawing, part: layout.Part, rect: Rect) Node {
        const placed = rect.bounded().snapped();
        return .{
            .entity = self.owner,
            .parent = self.index,
            .depth = self.depth,
            .kind = .part,
            .part = part,
            .name = self.pass.out.items[self.index].name,
            .rect = placed,
            .content = placed,
            .clip = self.pass.clip,
        };
    }

    fn lineTop(self: *const Drawing, number: usize) f32 {
        return self.top + self.shape.line_height * @as(f32, @floatFromInt(number));
    }

    /// The lines in sight: from, and to one past them.
    fn seen(self: *const Drawing) [2]usize {
        const above = @max(self.room.y - self.top, 0) / self.shape.line_height;
        const first: usize = @intFromFloat(@floor(above));
        const many: usize = @intFromFloat(@ceil(self.room.h / self.shape.line_height));
        return .{ @min(first, self.shape.lines.len), @min(first + many + 1, self.shape.lines.len) };
    }

    fn chosen(self: *const Drawing, range: [2]usize, color: layout.Color) Error!void {
        const pass = self.pass;
        const lines = self.seen();
        var boxes: std.ArrayList(field_shape.Stretch) = .empty;
        for (lines[0]..lines[1]) |number| try self.shape.stretches(pass.working, number, range[0], range[1], &boxes);
        for (boxes.items) |stretch| {
            var node = self.piece(.chosen, .{ .x = self.left + stretch.x, .y = self.lineTop(stretch.line), .w = stretch.w, .h = self.shape.line_height });
            node.color = color;
            try pass.out.append(pass.allocator, node);
        }
    }

    fn words(self: *const Drawing, box: *const Node, color: layout.Color, scroll: components.ui_common.ScrollMode) Error!void {
        const pass = self.pass;
        if (self.shape.text.len == 0) return;
        var node = box.*;
        node.kind = .part;
        node.part = .words;
        node.parent = self.index;
        node.depth = self.depth;
        node.rect = self.room.bounded().snapped();
        node.content = node.rect;
        node.clip = pass.clip;
        node.scroll = scroll;
        node.color = .{ 0, 0, 0, 0 };
        node.border = 0;
        node.texture = "";
        node.glow = 0;
        node.focusable = false;
        node.focused = false;
        node.hovered = false;
        node.wrap = false;
        node.text_color = color;
        node.text_size = self.shape.look.size;
        // Never what a password is.
        node.text = if (self.shape.look.mask.len == 0) try pass.arena.dupe(u8, self.shape.text) else box.text;
        const lines = self.seen();
        const runs = try pass.arena.alloc(layout.Run, lines[1] - lines[0]);
        for (runs, lines[0]..) |*run, number| {
            const line = try self.shape.drawn(pass.arena, number);
            run.* = .{
                .text = line.line.drawn,
                .x = self.left + line.left - node.rect.x,
                .y = @round(self.lineTop(number) - node.rect.y),
                .w = line.line.width,
            };
        }
        node.runs = runs;
        try pass.out.append(pass.allocator, node);
    }

    fn underline(self: *const Drawing, range: [2]usize, color: layout.Color) Error!void {
        const pass = self.pass;
        const thick = @max(@round(caret_width * pass.scale * 0.75), 1);
        const under = self.shape.look.metrics.baseline(self.shape.look.size) + thick;
        const lines = self.seen();
        var boxes: std.ArrayList(field_shape.Stretch) = .empty;
        for (lines[0]..lines[1]) |number| try self.shape.stretches(pass.working, number, range[0], range[1], &boxes);
        for (boxes.items) |stretch| {
            var node = self.piece(.underline, .{ .x = self.left + stretch.x, .y = self.lineTop(stretch.line) + under, .w = stretch.w, .h = thick });
            node.color = color;
            try pass.out.append(pass.allocator, node);
        }
    }

    fn caret(self: *const Drawing, at: edit_mod.Caret, color: layout.Color, wide: f32) Error!void {
        const pass = self.pass;
        const place = try self.shape.place(pass.working, at);
        var node = self.piece(.caret, .{ .x = @round(self.left + place.x), .y = self.lineTop(place.line), .w = wide, .h = self.shape.line_height });
        node.color = color;
        if (pass.options.kept) |kept| kept.caret = .{ .index = pass.out.items.len, .color = color };
        try pass.out.append(pass.allocator, node);
    }
};

test {
    _ = @import("field_layout_tests.zig");
}
