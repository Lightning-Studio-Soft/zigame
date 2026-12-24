//! **The widgets that hold a value, as rectangles** (docs/UI.md -> "Values"): a slider's
//! track and knob, a tick box, a switch, a row of tabs, a drop-down while it is closed.
//! What they hold is `values.zig`'s; the list a drop-down opens is `popup.zig`'s.
//!
//! Every piece takes its look from the theme by a name of its own: `<style>_knob` when
//! the widget names a style and the theme has that, else `knob`, else what is written
//! here, which goes by the theme's colours alone.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const conditions = @import("conditions.zig");
const contrast = @import("contrast.zig");
const data = @import("data.zig");
const layout = @import("layout.zig");
const look_mod = @import("look.zig");
const options_mod = @import("options.zig");
const theme_mod = @import("theme.zig");
const values = @import("values.zig");
const view_mod = @import("view.zig");
const words = @import("words.zig");

const Entity = sparse_set.Entity;
const Node = layout.Node;
const Pass = layout.Pass;
const Rect = layout.Rect;
const Style = theme_mod.Style;
const States = theme_mod.States;
const Error = Pass.Error;
const Slider = components.Slider;
const Toggle = components.Toggle;
const Tabs = components.Tabs;
const Dropdown = components.Dropdown;

// What no style says, pixels at 1080p.
const track_thickness: f32 = 8;
const knob_size: f32 = 24;
const box_size: f32 = 28;
/// A switch is this much wider than it is tall.
const switch_share: f32 = 1.86;
/// Between a toggle's edge and its box, and between its box and its words.
const toggle_edge: f32 = 8;
const toggle_gap: f32 = 14;
const words_edge: f32 = 16;
const tab_edge: f32 = 22;
const tab_line: f32 = 3;
const icon_gap: f32 = 10;
/// How solid a slider's empty track, a chosen tab and one under the pointer are.
const track_share: f32 = 0.2;
const chosen_share: f32 = 0.22;
const hover_share: f32 = 0.08;
/// The most options whose words are measured for a drop-down that is as wide as they are.
const max_measured: usize = 64;

/// Whether a widget of this kind is laid out here.
pub fn isOne(kind: layout.Kind) bool {
    return switch (kind) {
        .slider, .toggle, .tabs, .dropdown => true,
        else => false,
    };
}

/// The widget itself: its state, its words, what it holds.
pub fn describe(pass: *Pass, node: *Node, entity: Entity, kind: layout.Kind, given: States) Error!void {
    switch (kind) {
        .slider => try describeSlider(pass, node, entity, given),
        .toggle => try describeToggle(pass, node, entity, given),
        .tabs => try describeTabs(pass, node, entity),
        .dropdown => try describeDropdown(pass, node, entity, given),
        else => unreachable,
    }
}

/// The pieces of the widget that is node `index`.
pub fn layoutPieces(pass: *Pass, entity: Entity, index: usize, depth: u16) Error!void {
    switch (pass.out.items[index].kind) {
        .slider => try layoutSlider(pass, entity, index, depth),
        .toggle => try layoutToggle(pass, entity, index, depth),
        .tabs => try layoutTabs(pass, entity, index, depth),
        else => {},
    }
}

/// How big one is by itself.
pub fn naturalSize(pass: *Pass, entity: Entity, kind: layout.Kind, room: [2]f32) Error![2]f32 {
    const button = @round(pass.options.theme.button_height * pass.scale);
    const box = Rect{ .w = room[0], .h = room[1] };
    var node = Node{ .entity = entity, .kind = kind, .rect = box, .content = box };
    switch (kind) {
        .slider => {
            const slider = pass.world.getComponent(entity, Slider).?;
            const long = @round(320 * pass.scale);
            return if (isUpright(slider.direction)) .{ button, long } else .{ long, button };
        },
        .toggle => {
            try describeToggle(pass, &node, entity, .empty);
            const toggle = pass.world.getComponent(entity, Toggle).?;
            const taken = wordsLeft(pass, toggle, try boxOf(pass, toggle)) + @round(toggle_edge * pass.scale);
            return .{ @ceil(widthOf(pass, &node, node.text)) + taken, button };
        },
        .dropdown => {
            try describeDropdown(pass, &node, entity, .empty);
            const options = options_mod.Options.of(pass.world.getComponent(entity, Dropdown).?, pass.options.data);
            var widest = widthOf(pass, &node, node.text);
            var buffer: [2048]u8 = undefined;
            for (0..@min(options.count(), max_measured)) |index| {
                widest = @max(widest, widthOf(pass, &node, options.labelAt(index, &pass.scope, &buffer)));
            }
            return .{ @ceil(widest) + @round(words_edge * pass.scale) * 3 + markSize(pass), button };
        },
        .tabs => {
            const tabs = pass.world.getComponent(entity, Tabs).?;
            const plan = try planOf(pass, tabs, .{ .w = std.math.inf(f32), .h = button });
            const edge = try edgeOf(pass, tabs);
            return .{ @ceil(plan.extent[0]) + edge * 2, @ceil(plan.extent[1]) + edge * 2 };
        },
        else => return .{ 0, 0 },
    }
}

/// How tall one is when its file says no height, in the theme's buttons; null for
/// another widget.
pub fn defaultHeight(world: *const layout.World, entity: Entity) ?f32 {
    if (world.getComponent(entity, Slider)) |slider| return if (isUpright(slider.direction)) 5 else 1;
    if (world.getComponent(entity, Tabs)) |tabs| return if (tabs.way == .row) 1 else @floatFromInt(@max(tabs.tab_count, 1));
    if (world.getComponent(entity, Toggle) != null or world.getComponent(entity, Dropdown) != null) return 1;
    return null;
}

// ─── What they share ─────────────────────────────────────────────────────────

/// What the widget holds here: in this row of a list, when it is in one.
fn valueOf(pass: *Pass, entity: Entity, buffer: []u8) data.Value {
    const holder = values.Holder.of(pass.world, entity) orelse return .none;
    const view = if (pass.options.is_design) null else pass.options.view;
    return holder.read(pass.row.identity, view, &pass.scope, buffer);
}

/// The style of a widget's piece in these states.
pub fn pieceLook(pass: *Pass, own: []const u8, piece: []const u8, states: States) Error!?*const Style {
    var buffer: [name_room]u8 = undefined;
    return pass.lookOf(pieceName(pass, own, piece, &buffer), states);
}

/// Whether the theme says nothing of how a piece looks in `state`.
pub fn lacksState(pass: *Pass, own: []const u8, piece: []const u8, state: theme_mod.State) bool {
    var buffer: [name_room]u8 = undefined;
    return pass.options.theme.styleIn(pieceName(pass, own, piece, &buffer), state) == null;
}

const name_room = theme_mod.max_style_name_len * 2 + 2;

fn pieceName(pass: *Pass, own: []const u8, piece: []const u8, buffer: *[name_room]u8) []const u8 {
    if (own.len == 0) return piece;
    const joined = std.fmt.bufPrint(buffer, "{s}_{s}", .{ own, piece }) catch return piece;
    return if (pass.options.theme.style(joined) != null) joined else piece;
}

/// What the widget's own fields say of its states, and what it says to the input.
fn begin(pass: *Pass, node: *Node, entity: Entity, given: States, enabled: bool, visible: bool) States {
    var states = given;
    if (!enabled) states.insert(.disabled);
    const works = !states.contains(.disabled);
    node.enabled = works;
    node.focusable = works and visible;
    node.focused = pass.isFocusHere(entity);
    node.hovered = states.contains(.hover) and works;
    return states;
}

/// The ring of the thing that has the focus, where no style says how that looks.
fn ring(pass: *Pass, node: *Node) void {
    node.border = @max(node.border, @round(pass.options.theme.focus_ring * pass.scale));
    node.border_color = pass.options.theme.focus;
}

/// A piece of the widget that is node `index`, with nothing drawn yet.
fn pieceOf(pass: *Pass, index: usize, depth: u16, part: layout.Part, rect: Rect) Node {
    const owner = &pass.out.items[index];
    const snapped = rect.bounded().snapped();
    return .{
        .entity = owner.entity,
        .parent = index,
        .depth = depth,
        .kind = .part,
        .part = part,
        .name = owner.name,
        .list = owner.list,
        .row = owner.row,
        .row_index = owner.row_index,
        .rect = snapped,
        .content = snapped,
        .clip = pass.clip,
        .enabled = owner.enabled,
    };
}

fn widthOf(pass: *Pass, node: *const Node, text: []const u8) f32 {
    return pass.metricsOf(node).width(text, layout.drawnSize(node.text_size));
}

fn sizeIn(look: ?*const Style, default: f32) f32 {
    const found = look orelse return default;
    return if (found.size > 0) found.size else default;
}

/// Whether the theme says what a piece is filled with, by a colour or a picture.
fn isFilled(look: ?*const Style) bool {
    const found = look orelse return false;
    return found.fill_len != 0 or found.image_len != 0;
}

fn roundIn(pass: *Pass, look: ?*const Style, default: f32) f32 {
    if (look) |found| if (found.radius >= 0) return @round(found.radius * pass.scale);
    return @floor(default);
}

// ─── A slider ────────────────────────────────────────────────────────────────

/// Whether a slider stands up: it is moved with up and down.
pub fn isUpright(direction: components.ui_common.Direction) bool {
    return direction == .bottom_to_top or direction == .top_to_bottom;
}

/// Where `at` points along `way`, the line the middle of a slider's knob goes on
/// (`Node.fill_rect`): 0 to 1.
pub fn shareAt(direction: components.ui_common.Direction, way: Rect, at: [2]f32) f64 {
    const upright = isUpright(direction);
    const length: f64 = if (upright) way.h else way.w;
    if (!(length > 0)) return 0;
    const share = std.math.clamp((@as(f64, if (upright) at[1] else at[0]) - @as(f64, if (upright) way.y else way.x)) / length, 0, 1);
    return switch (direction) {
        .left_to_right, .top_to_bottom => share,
        .right_to_left, .bottom_to_top => 1 - share,
    };
}

fn describeSlider(pass: *Pass, node: *Node, entity: Entity, given: States) Error!void {
    const slider = pass.world.getComponent(entity, Slider).?;
    _ = begin(pass, node, entity, given, slider.enabled, slider.visible);
    var buffer: [words.value_room]u8 = undefined;
    const number = valueOf(pass, entity, &buffer).asNumber() orelse slider.value;
    node.value = if (std.math.isFinite(number)) number else slider.value;
    node.fill = slider.shareOf(node.value);
}

fn layoutSlider(pass: *Pass, entity: Entity, index: usize, depth: u16) Error!void {
    const theme = pass.options.theme;
    const scale = pass.scale;
    const slider = pass.world.getComponent(entity, Slider).?;
    const owner = pass.out.items[index];
    const style = try pass.plainLine(slider.getStyle());
    const upright = isUpright(slider.direction);
    var states: States = .empty;
    if (owner.hovered) states.insert(.hover);
    if (owner.focused) states.insert(.focus);
    if (!owner.enabled) states.insert(.disabled);
    if (pass.options.view) |view| if (view.pressed.is(.{ .entity = entity, .row = owner.row })) states.insert(.pressed);

    const track_look = try pass.lookOf(look_mod.firstOf(style, "slider"), states);
    const knob_look = try pieceLook(pass, style, "knob", states);
    // The ring round the knob stays in the widget's own box, at both ends too.
    const air = @round(theme.focus_ring * scale);
    const rect = owner.rect.inset(if (upright) 0 else air, if (upright) air else 0);
    const across = if (upright) rect.w else rect.h;
    const long = if (upright) rect.h else rect.w;
    const knob = @min(@round(sizeIn(knob_look, knob_size) * scale), @max(@min(across - air * 2, long), 1));
    const thick = @min(@max(@round(sizeIn(track_look, track_thickness) * scale), 1), across);

    const track_box: Rect = if (upright)
        .{ .x = rect.x + (rect.w - thick) / 2, .y = rect.y, .w = thick, .h = rect.h }
    else
        .{ .x = rect.x, .y = rect.y + (rect.h - thick) / 2, .w = rect.w, .h = thick };
    var track = pieceOf(pass, index, depth, .track, track_box);
    look_mod.applyBox(&track, theme, scale, .{}, track_look, "none");
    if (!isFilled(track_look)) track.color = look_mod.faded(theme.text, track_share);
    track.radius = roundIn(pass, track_look, thick / 2);
    try pass.out.append(pass.allocator, track);

    // From where it begins to the middle of the knob.
    const share: f32 = switch (slider.direction) {
        .left_to_right, .top_to_bottom => owner.fill,
        .right_to_left, .bottom_to_top => 1 - owner.fill,
    };
    const middle = knob / 2 + share * (long - knob);
    pass.out.items[index].fill_rect = rect.inset(if (upright) 0 else knob / 2, if (upright) knob / 2 else 0);
    const filled_look = try pieceLook(pass, style, "filled", states);
    var filled = pieceOf(pass, index, depth, .filled, switch (slider.direction) {
        .left_to_right => .{ .x = track.rect.x, .y = track.rect.y, .w = middle, .h = track.rect.h },
        .right_to_left => .{ .x = track.rect.x + middle, .y = track.rect.y, .w = long - middle, .h = track.rect.h },
        .top_to_bottom => .{ .x = track.rect.x, .y = track.rect.y, .w = track.rect.w, .h = middle },
        .bottom_to_top => .{ .x = track.rect.x, .y = track.rect.y + middle, .w = track.rect.w, .h = long - middle },
    });
    look_mod.applyBox(&filled, theme, scale, .{ .fill = try pass.plainLine(slider.getColor()) }, filled_look, "none");
    if (slider.color_len == 0 and !isFilled(filled_look)) {
        const said = if (track_look) |found| found.getColor() else "";
        filled.color = if (owner.enabled) theme.color(said, "accent") else theme.muted;
    }
    filled.radius = roundIn(pass, filled_look, track.radius);
    try pass.out.append(pass.allocator, filled);

    var handle = pieceOf(pass, index, depth, .knob, if (upright)
        .{ .x = rect.x + (rect.w - knob) / 2, .y = rect.y + middle - knob / 2, .w = knob, .h = knob }
    else
        .{ .x = rect.x + middle - knob / 2, .y = rect.y + (rect.h - knob) / 2, .w = knob, .h = knob });
    look_mod.applyBox(&handle, theme, scale, .{}, knob_look, "none");
    if (!isFilled(knob_look)) handle.color = if (owner.enabled) theme.text else theme.muted;
    handle.radius = roundIn(pass, knob_look, knob / 2);
    if (states.contains(.hover) and lacksState(pass, style, "knob", .hover)) handle.color = look_mod.brighter(handle.color);
    if (owner.focused and lacksState(pass, style, "knob", .focus)) {
        ring(pass, &handle);
        // Round the knob and not on it: a white one shows no ring of a light colour.
        handle.rect = handle.rect.inset(-handle.border, -handle.border);
        handle.content = handle.rect;
        handle.radius += handle.border;
    }
    try pass.out.append(pass.allocator, handle);
}

// ─── A tick box, a switch, a radio button ────────────────────────────────────

/// The name its box has in the theme.
fn boxName(toggle: *const Toggle) []const u8 {
    return switch (toggle.kind) {
        .tick => "tick",
        .@"switch" => "switch",
        .radio => "radio",
    };
}

/// Whether it is on while what it is bound to holds `value`.
pub fn isOn(toggle: *const Toggle, value: data.Value) bool {
    if (toggle.kind != .radio) return value.truthy() and !values.says(value, "false");
    return value != .none and values.says(value, toggle.getValue());
}

/// How big its box is, in physical pixels.
fn boxOf(pass: *Pass, toggle: *const Toggle) Error![2]f32 {
    const look = try pieceLook(pass, try pass.plainLine(toggle.getStyle()), boxName(toggle), .empty);
    const tall = @max(@round(sizeIn(look, box_size) * pass.scale), 1);
    return .{ if (toggle.kind == .@"switch") @round(tall * switch_share) else tall, tall };
}

/// From the widget's left to its words.
fn wordsLeft(pass: *Pass, toggle: *const Toggle, box: [2]f32) f32 {
    const edge = @round(toggle_edge * pass.scale);
    return edge + box[0] + if (toggle.label_len == 0) 0 else @round(toggle_gap * pass.scale);
}

fn describeToggle(pass: *Pass, node: *Node, entity: Entity, given: States) Error!void {
    const theme = pass.options.theme;
    const toggle = pass.world.getComponent(entity, Toggle).?;
    var states = begin(pass, node, entity, given, toggle.enabled, toggle.visible);
    var buffer: [words.value_room]u8 = undefined;
    node.selected = isOn(toggle, valueOf(pass, entity, &buffer));
    node.value = if (node.selected) 1 else 0;
    if (node.selected) states.insert(.selected);
    const style = look_mod.firstOf(try pass.plainLine(toggle.getStyle()), "toggle");
    const look = try pass.lookOf(style, states);
    look_mod.applyBox(node, theme, pass.scale, .{}, look, "none");
    if (node.focused and theme.styleIn(style, .focus) == null) ring(pass, node);
    const own_color = try pass.plainLine(toggle.getTextColor());
    look_mod.applyWords(node, theme, pass.scale, .{ .size = toggle.text_size, .color = own_color }, look, if (node.enabled) "text" else "muted");
    if (!node.enabled and own_color.len == 0 and theme.styleIn(style, .disabled) == null) node.text_color = theme.muted;
    node.text = try pass.line(toggle.getLabel());
    node.align_x = 0;
    node.wrap = false;
    if (pass.options.arena == null) return;
    const left = wordsLeft(pass, toggle, try boxOf(pass, toggle));
    const right = @round(toggle_edge * pass.scale);
    try pass.setRuns(node, .{ .x = node.rect.x + left, .y = node.rect.y, .w = @max(node.rect.w - left - right, 0), .h = node.rect.h }, .dots);
}

fn layoutToggle(pass: *Pass, entity: Entity, index: usize, depth: u16) Error!void {
    const theme = pass.options.theme;
    const scale = pass.scale;
    const toggle = pass.world.getComponent(entity, Toggle).?;
    const owner = pass.out.items[index];
    const style = try pass.plainLine(toggle.getStyle());
    var states: States = .empty;
    if (owner.hovered) states.insert(.hover);
    if (owner.selected) states.insert(.selected);
    if (owner.focused) states.insert(.focus);
    if (!owner.enabled) states.insert(.disabled);
    const name = boxName(toggle);
    const look = try pieceLook(pass, style, name, states);
    const size = try boxOf(pass, toggle);
    const left = owner.rect.x + @round(toggle_edge * scale);
    var box = pieceOf(pass, index, depth, .box, .{ .x = left, .y = owner.rect.y + (owner.rect.h - size[1]) / 2, .w = size[0], .h = size[1] });
    look_mod.applyBox(&box, theme, scale, .{}, look, "none");
    box.selected = owner.selected;
    const tone = if (owner.enabled) theme.accent else theme.muted;
    const is_plain = look == null;
    if (!isFilled(look)) box.color = switch (toggle.kind) {
        .tick => if (owner.selected) tone else theme.background,
        .@"switch" => if (owner.selected) tone else look_mod.faded(theme.text, track_share),
        .radio => theme.background,
    };
    if (is_plain and toggle.kind != .@"switch") {
        box.border = look_mod.strokePixels(2, scale);
        box.border_color = if (owner.selected) tone else theme.muted;
    }
    box.radius = switch (toggle.kind) {
        .tick => @min(roundIn(pass, look, theme.radiusOf(-1) * scale), @floor(size[1] / 3)),
        .@"switch", .radio => roundIn(pass, look, size[1] / 2),
    };
    if (owner.hovered and lacksState(pass, style, name, .hover)) box.color = look_mod.brighter(box.color);
    // What stands out from the colour it is on, whichever the theme has.
    const on_box: theme_mod.Color = if (look != null and look.?.color_len != 0)
        theme.color(look.?.getColor(), "text")
    else if (contrast.ratio(theme.text, contrast.laid(box.color, theme.background)) >= contrast.ratio(theme.background, contrast.laid(box.color, theme.background))) theme.text else theme.background;
    if (toggle.kind == .tick and owner.selected and (look == null or look.?.image_len == 0)) {
        const air = @round(size[1] * 0.2);
        box.mark = .tick;
        box.mark_rect = box.rect.inset(air, air);
        box.text_color = on_box;
    }
    try pass.out.append(pass.allocator, box);
    if (toggle.kind == .tick) return;
    if (toggle.kind == .radio and !owner.selected) return;

    const knob_look = try pieceLook(pass, style, if (toggle.kind == .radio) "dot" else "knob", states);
    const inner = if (toggle.kind == .radio) @round(size[1] * 0.5) else @max(size[1] - @round(size[1] * 0.1) * 2, 1);
    const air = (size[1] - inner) / 2;
    const knob_left = if (toggle.kind == .radio) (size[0] - inner) / 2 else if (owner.selected) size[0] - inner - air else air;
    var knob = pieceOf(pass, index, depth, .knob, .{ .x = box.rect.x + knob_left, .y = box.rect.y + air, .w = inner, .h = inner });
    look_mod.applyBox(&knob, theme, scale, .{}, knob_look, "none");
    if (!isFilled(knob_look)) knob.color = if (toggle.kind == .radio) tone else if (owner.enabled) on_box else theme.muted;
    knob.radius = roundIn(pass, knob_look, inner / 2);
    try pass.out.append(pass.allocator, knob);
}

// ─── Tabs ────────────────────────────────────────────────────────────────────

/// The strip's own padding, in physical pixels.
fn edgeOf(pass: *Pass, tabs: *const Tabs) Error!f32 {
    const look = try pass.lookOf(look_mod.firstOf(try pass.plainLine(tabs.getStyle()), "tabs"), .empty);
    return if (look) |found| @round(@max(found.padding, 0) * pass.scale) else 0;
}

/// Where the tabs that are there go.
const Plan = struct {
    /// Which of the tabs each is, and its box from the strip's left and top.
    indexes: [components.tabs_mod.max_tabs]usize = undefined,
    boxes: [components.tabs_mod.max_tabs]Rect = undefined,
    count: usize = 0,
    extent: [2]f32 = .{ 0, 0 },
};

fn planOf(pass: *Pass, tabs: *const Tabs, room: Rect) Error!Plan {
    const scale = pass.scale;
    var plan = Plan{};
    var probe = Node{};
    try lookOfTab(pass, &probe, tabs, .empty);
    const button = @round(pass.options.theme.button_height * scale);
    const gap = @round(@max(tabs.gap, 0) * scale);
    var total: f32 = 0;
    for (tabs.getTabs(), 0..) |*tab, index| {
        if (!isThere(pass, tab)) continue;
        const label = try pass.line(tab.getLabel());
        const icon = if (tab.icon_len != 0) iconSize(room, button) + (if (label.len != 0) @round(icon_gap * scale) else 0) else 0;
        const wide = @ceil(widthOf(pass, &probe, label)) + icon + @round(tab_edge * scale) * 2;
        plan.indexes[plan.count] = index;
        plan.boxes[plan.count] = .{ .w = wide, .h = button };
        total += if (tabs.way == .row) wide else button;
        plan.count += 1;
    }
    if (plan.count == 0) return plan;
    const gaps = gap * @as(f32, @floatFromInt(plan.count - 1));
    const long = if (tabs.way == .row) room.w else room.h;
    // Shared out alike, or squeezed together when they are too many.
    const free = @max(long - gaps, 0);
    const alike = free / @as(f32, @floatFromInt(plan.count));
    const squeeze: f32 = if (total > free and total > 0) free / total else 1;
    const shares = tabs.fill and std.math.isFinite(alike);
    var at: f32 = 0;
    for (plan.boxes[0..plan.count]) |*box| {
        if (tabs.way == .row) {
            const wide = if (shares) alike else box.w * squeeze;
            box.* = .{ .x = at, .y = 0, .w = wide, .h = if (std.math.isFinite(room.h)) room.h else button };
            at += wide + gap;
        } else {
            const tall = if (shares) alike else box.h * squeeze;
            plan.extent[0] = @max(plan.extent[0], box.w);
            box.* = .{ .x = 0, .y = at, .w = if (std.math.isFinite(room.w)) room.w else box.w, .h = tall };
            at += tall + gap;
        }
    }
    if (tabs.way == .row) plan.extent = .{ total + gaps, button } else plan.extent[1] = total + gaps;
    return plan;
}

fn iconSize(room: Rect, button: f32) f32 {
    return @round(@min(if (std.math.isFinite(room.h)) room.h else button, button) * 0.55);
}

fn isThere(pass: *Pass, tab: *const components.tabs_mod.Tab) bool {
    if (pass.options.is_design or tab.when_len == 0) return true;
    return conditions.met(tab.getWhen(), &pass.scope);
}

/// How the words of a tab look.
fn lookOfTab(pass: *Pass, node: *Node, tabs: *const Tabs, states: States) Error!void {
    const look = try pieceLook(pass, try pass.plainLine(tabs.getStyle()), "tab", states);
    look_mod.applyWords(node, pass.options.theme, pass.scale, .{ .size = tabs.text_size }, look, "text");
}

fn describeTabs(pass: *Pass, node: *Node, entity: Entity) Error!void {
    const tabs = pass.world.getComponent(entity, Tabs).?;
    const look = try pass.lookOf(look_mod.firstOf(try pass.plainLine(tabs.getStyle()), "tabs"), .empty);
    look_mod.applyBox(node, pass.options.theme, pass.scale, .{}, look, "none");
    const edge = try edgeOf(pass, tabs);
    node.content = node.rect.inset(edge, edge);
    node.value = -1;
    var buffer: [words.value_room]u8 = undefined;
    const value = valueOf(pass, entity, &buffer);
    for (tabs.getTabs(), 0..) |*tab, index| {
        if (!values.says(value, tab.getValue())) continue;
        node.value = @floatFromInt(index);
        break;
    }
}

fn layoutTabs(pass: *Pass, entity: Entity, index: usize, depth: u16) Error!void {
    const theme = pass.options.theme;
    const scale = pass.scale;
    const tabs = pass.world.getComponent(entity, Tabs).?;
    const owner = pass.out.items[index];
    const style = try pass.plainLine(tabs.getStyle());
    const plan = try planOf(pass, tabs, owner.content);
    for (plan.indexes[0..plan.count], plan.boxes[0..plan.count]) |tab_index, box| {
        const tab = &tabs.getTabs()[tab_index];
        const spot = view_mod.Spot{ .entity = entity, .row = owner.row, .piece = @intCast(tab_index + 1) };
        var node = pieceOf(pass, index, depth, .tab, box.moved(owner.content.x, owner.content.y));
        node.piece = spot.piece;
        node.focusable = tabs.visible;
        node.selected = owner.value == @as(f64, @floatFromInt(tab_index));
        node.focused = pass.isFocusOn(spot);
        var states: States = .empty;
        if (node.selected) states.insert(.selected);
        if (node.focused) states.insert(.focus);
        if (pass.options.view) |view| {
            if (view.hover.is(spot)) states.insert(.hover);
            if (view.pressed.is(spot)) states.insert(.pressed);
        }
        node.hovered = states.contains(.hover);
        const look = try pieceLook(pass, style, "tab", states);
        look_mod.applyBox(&node, theme, scale, .{}, look, "none");
        const is_marked = node.selected and lacksState(pass, style, "tab", .selected);
        if (is_marked) node.color = look_mod.faded(theme.accent, chosen_share);
        if (node.hovered and !node.selected and lacksState(pass, style, "tab", .hover)) node.color = if (isFilled(look)) look_mod.brighter(node.color) else look_mod.faded(theme.text, hover_share);
        if (node.focused and lacksState(pass, style, "tab", .focus)) ring(pass, &node);
        try lookOfTab(pass, &node, tabs, states);
        node.text = try pass.line(tab.getLabel());
        node.wrap = false;

        const icon = if (tab.icon_len != 0) iconSize(owner.content, @round(theme.button_height * scale)) else 0;
        const air = if (icon > 0 and node.text.len != 0) @round(icon_gap * scale) else 0;
        const side = @min(@round(tab_edge * scale), @floor(node.rect.w / 6));
        const inner = Rect{ .x = node.rect.x + side, .y = node.rect.y, .w = @max(node.rect.w - side * 2, 0), .h = node.rect.h };
        const wide = @min(@ceil(widthOf(pass, &node, node.text)), @max(inner.w - icon - air, 0));
        // The picture and the words are one thing in the middle; in a column they begin
        // at the left.
        const start = if (tabs.way == .row) inner.x + @round((inner.w - wide - icon - air) / 2) else inner.x;
        node.align_x = 0;
        if (pass.options.arena != null) try pass.setRuns(&node, .{ .x = start + icon + air, .y = inner.y, .w = @max(inner.right() - start - icon - air, 0), .h = inner.h }, .dots);
        try pass.out.append(pass.allocator, node);
        const node_index = pass.out.items.len - 1;
        if (is_marked) {
            const thick = @max(@round(tab_line * scale), 1);
            var line = pieceOf(pass, node_index, depth + 1, .underline, if (tabs.way == .row)
                .{ .x = node.rect.x, .y = node.rect.bottom() - thick, .w = node.rect.w, .h = thick }
            else
                .{ .x = node.rect.x, .y = node.rect.y, .w = thick, .h = node.rect.h });
            line.color = theme.accent;
            try pass.out.append(pass.allocator, line);
        }
        if (icon > 0) {
            var picture = pieceOf(pass, node_index, depth + 1, .picture, .{ .x = start, .y = node.rect.y + (node.rect.h - icon) / 2, .w = icon, .h = icon });
            picture.texture = try pass.pictureLine(tab.getIcon());
            picture.color = .{ 1, 1, 1, 1 };
            try pass.out.append(pass.allocator, picture);
        }
    }
}

// ─── A drop-down, closed ─────────────────────────────────────────────────────

fn markSize(pass: *Pass) f32 {
    return @max(@round(pass.options.theme.button_height * 0.22 * pass.scale), 2);
}

/// The style a drop-down takes when it names none: a theme that dresses its buttons
/// dresses it too.
fn dropdownStyle(pass: *Pass, own: []const u8) []const u8 {
    if (own.len != 0) return own;
    return if (pass.options.theme.style("dropdown") != null) "dropdown" else "button";
}

fn describeDropdown(pass: *Pass, node: *Node, entity: Entity, given: States) Error!void {
    const theme = pass.options.theme;
    const scale = pass.scale;
    const dropdown = pass.world.getComponent(entity, Dropdown).?;
    var states = begin(pass, node, entity, given, dropdown.enabled, dropdown.visible);
    const is_open = if (pass.options.view) |view| if (view.popup) |*open| open.owner.is(.{ .entity = entity, .row = pass.row.identity }) else false else false;
    if (is_open) states.insert(.focus);
    const style = dropdownStyle(pass, try pass.plainLine(dropdown.getStyle()));
    const look = try pass.lookOf(style, states);
    look_mod.applyBox(node, theme, scale, .{}, look, "surface");
    if (node.hovered and theme.styleIn(style, .hover) == null) node.color = look_mod.brighter(node.color);
    if ((node.focused or is_open) and theme.styleIn(style, .focus) == null) ring(pass, node);
    look_mod.applyWords(node, theme, scale, .{ .size = dropdown.text_size }, look, if (node.enabled) "text" else "muted");
    if (!node.enabled and theme.styleIn(style, .disabled) == null) node.text_color = theme.muted;
    // The light of such a widget is its box's.
    look_mod.applyBoxGlow(node, theme, scale, .{}, look);

    var buffer: [words.value_room]u8 = undefined;
    const value = valueOf(pass, entity, &buffer);
    const options = options_mod.Options.of(dropdown, pass.options.data);
    const chosen = options.find(value, &pass.scope);
    node.value = if (chosen) |index| @floatFromInt(index) else -1;
    var label_buffer: [2048]u8 = undefined;
    if (chosen) |index| {
        node.text = try pass.arena.dupe(u8, options.labelAt(index, &pass.scope, &label_buffer));
    } else {
        node.text = try pass.line(dropdown.getPlaceholder());
        node.text_color = theme.muted;
    }
    node.align_x = 0;
    node.wrap = false;
    const side = @round(words_edge * scale);
    const mark = markSize(pass);
    node.mark = .down;
    node.mark_rect = (Rect{ .x = node.rect.right() - side - mark, .y = node.rect.y + (node.rect.h - mark * 0.6) / 2, .w = mark, .h = mark * 0.6 }).snapped();
    if (pass.options.arena == null) return;
    try pass.setRuns(node, .{ .x = node.rect.x + side, .y = node.rect.y, .w = @max(node.rect.w - side * 3 - mark, 0), .h = node.rect.h }, .dots);
}

test {
    _ = @import("value_layout_tests.zig");
}
