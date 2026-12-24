//! **A `Setting` as widgets, and the presses that change it** (docs/UI.md ->
//! "Options").
//!
//! Pure, like the slot picker (`save_slots.zig`): when a screen is shown the
//! Session asks this file to make each `Setting`'s row — a `Text` with its
//! label on the left, and on the right, for an amount, a `Bar` with a
//! see-through `Button` over it, or for the switch a `Button` alone. What the
//! bar and the button SHOW is a binding (`{setting.volume.music}`), answered
//! every frame by the host from the player's choice, so nothing here has to
//! be told when it changes. The screen file holds the one component.
//!
//! The presses: `input` looks at one frame of a screen's input before the
//! focus walk takes it — left and right on a focused setting change it
//! instead of moving the focus, a click on a bar sets it where the pointer
//! is, accept flips the switch — and answers the change for the host to make
//! (the host owns the mixer and the progress file).
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const setting_mod = @import("../components/setting.zig");
const ui_common = @import("../components/ui_common.zig");
const layout_mod = @import("layout.zig");
const navigation = @import("navigation.zig");
const stack = @import("stack.zig");

pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
pub const null_entity = sparse_set.null_entity;
pub const Setting = setting_mod.Setting;

/// How much of the row the label takes, in percent; the value takes the rest
/// but a gap.
pub const label_share: f32 = 44;
pub const value_share: f32 = 52;

/// The binding a setting's value shows: `{setting.volume.music}`.
pub fn bindingOf(buffer: []u8, setting: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{{setting.{s}}}", .{setting}) catch "";
}

/// Whether any `Setting` in `world` still has to be made into widgets.
pub fn needsBuild(world: *const World) bool {
    for (world.entitiesWith(Setting)) |entity| {
        const widget = world.getComponent(entity, Setting) orelse continue;
        if (!widget.expanded) return true;
    }
    return false;
}

/// **Make every `Setting` of a shown screen into its widgets.** Done once per
/// shown screen: what the widgets show is a binding, so a change needs no
/// rebuild.
pub fn build(world: *World) !void {
    var widgets: [16]Entity = undefined;
    var count: usize = 0;
    for (world.entitiesWith(Setting)) |entity| {
        if (count == widgets.len) break;
        const widget = world.getComponent(entity, Setting) orelse continue;
        if (widget.expanded) continue;
        widgets[count] = entity;
        count += 1;
    }
    std.mem.sort(Entity, widgets[0..count], {}, ascending);
    for (widgets[0..count]) |entity| try buildOne(world, entity);
}

fn ascending(_: void, left: Entity, right: Entity) bool {
    return left < right;
}

fn buildOne(world: *World, entity: Entity) !void {
    const widget = world.getComponent(entity, Setting).?.*;
    const kind = setting_mod.kindOf(widget.getSetting());
    const has_bar = if (kind) |known| known.isAmount() else false;
    // Ids taken first and sorted, so the tree's order is the draw order: the
    // label, the bar, then the button over it.
    var ids: [3]Entity = undefined;
    const needed: usize = if (has_bar) 3 else 2;
    for (ids[0..needed]) |*id| id.* = try world.createEntity();
    std.mem.sort(Entity, ids[0..needed], {}, ascending);

    var binding_buffer: [64]u8 = undefined;
    const binding = bindingOf(&binding_buffer, widget.getSetting());
    var name_buffer: [world_mod.Name.max_len + 1]u8 = undefined;
    // A copy: naming the parts below may move the world's names.
    const name: world_mod.Name = .init(world.getName(entity) orelse "Setting");
    const owner_name = name.slice();

    var label = components.Text{
        .anchor = .left,
        .pivot = .left,
        .size = .{ label_share, 100, 0, 0 },
        .width_mode = .percent,
        .height_mode = .percent,
        .text_align = .left,
        .wrap = false,
    };
    label.setText(widget.getLabel());
    try world.setName(ids[0], joined(&name_buffer, owner_name, ".label"));
    try world.setParent(ids[0], entity);
    try world.setComponent(ids[0], components.Text, label);

    var next: usize = 1;
    if (has_bar) {
        var bar = components.Bar{
            .anchor = .right,
            .pivot = .right,
            // A HUD bar's defaults — a (24, 24) nudge, inside the safe area —
            // would put it beside its button instead of under it.
            .offset = .{ 0, 0, 0, 0 },
            .safe_area = false,
            .size = .{ value_share, 100, 0, 0 },
            .width_mode = .percent,
            .height_mode = .percent,
            .min = 0,
            .max = 1,
        };
        bar.setSource(binding);
        try world.setName(ids[1], joined(&name_buffer, owner_name, ".bar"));
        try world.setParent(ids[1], entity);
        try world.setComponent(ids[1], components.Bar, bar);
        next = 2;
    }

    var value = components.Button{
        .anchor = .right,
        .pivot = .right,
        .size = .{ value_share, 100, 0, 0 },
        .width_mode = .percent,
        .height_mode = .percent,
    };
    value.setLabel(binding);
    // Over a bar the button is only its words and the focus ring.
    if (has_bar) ui_common.setString(&value.color, &value.color_len, "none");
    const button = ids[next];
    try world.setName(button, joined(&name_buffer, owner_name, ".value"));
    try world.setParent(button, entity);
    try world.setComponent(button, components.Button, value);

    const updated = world.getComponentMut(entity, Setting).?;
    updated.expanded = true;
    updated.value = button;
}

fn joined(buffer: []u8, head: []const u8, tail: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}{s}", .{ head, tail }) catch head;
}

// ─── Pressing ──────────────────────────────────────────────────────────────

/// One change a frame of input asks of a setting.
pub const Change = union(enum) {
    /// Left (−1) or right (+1): an amount moves by its `step`, the switch
    /// flips, a frame rate goes to its neighbour.
    step: i8,
    /// A click on a bar: how far along it, 0 to 1.
    set: f32,
    /// Accept, or a click, on the switch or a frame rate.
    flip,
};

/// What `input` answers: which setting, and how it changes.
pub const Adjust = struct {
    /// The `Setting` entity.
    widget: Entity,
    change: Change,
};

/// **Look at a frame of input before the focus walk does.** Answers the
/// change a press asks of a `Setting`, and takes that press out of `input` so
/// the walk does not also move the focus. Null when the press is not a
/// setting's.
pub fn input(world: *World, nodes: []const layout_mod.Node, focus: *Entity, frame: *stack.Input) ?Adjust {
    // A click lands where the pointer is, focused or not.
    if (frame.click) {
        if (frame.pointer) |point| {
            if (navigation.hit(nodes, point[0], point[1])) |hit| {
                if (owner(world, hit)) |widget_entity| {
                    const widget = world.getComponent(widget_entity, Setting).?;
                    frame.click = false;
                    focus.* = hit;
                    const kind = setting_mod.kindOf(widget.getSetting()) orelse return null;
                    switch (kind) {
                        .fullscreen, .frame_rate => return .{ .widget = widget_entity, .change = .flip },
                        .volume, .render_scale => {
                            const rect = rectOf(nodes, hit) orelse return null;
                            if (rect.w <= 0) return null;
                            return .{ .widget = widget_entity, .change = .{ .set = std.math.clamp((point[0] - rect.x) / rect.w, 0, 1) } };
                        },
                    }
                }
            }
        }
    }
    const widget_entity = owner(world, focus.*) orelse return null;
    const widget = world.getComponent(widget_entity, Setting).?;
    const kind = setting_mod.kindOf(widget.getSetting()) orelse return null;
    if (frame.left or frame.right) {
        const direction: i8 = if (frame.right) 1 else -1;
        frame.left = false;
        frame.right = false;
        return .{ .widget = widget_entity, .change = .{ .step = direction } };
    }
    if (frame.accept and !kind.isAmount()) {
        frame.accept = false;
        return .{ .widget = widget_entity, .change = .flip };
    }
    return null;
}

/// What an amount is after `change`: `now` moved by a step, or the place on
/// its bar that was clicked, snapped to whole steps (so ten clicks on a 0.1
/// bar give ten values, never 0.4999) between `least` and `most`.
pub fn changed(change: Change, now: f32, step: f32, least: f32, most: f32) f32 {
    const by = if (step > 0) step else 0.1;
    const asked = switch (change) {
        .step => |direction| now + by * @as(f32, @floatFromInt(direction)),
        .set => |along| least + along * (most - least),
        .flip => now,
    };
    return std.math.clamp(@round(asked / by) * by, least, most);
}

/// The frame rate after `change`: the next higher or lower one, or from the
/// highest to none again.
pub fn frameRateAfter(change: Change, now: f32) f32 {
    const rates = setting_mod.frame_rates;
    var at: usize = 0;
    for (rates, 0..) |rate, index| if (rate <= now) {
        at = index;
    };
    const direction: i8 = switch (change) {
        .step => |direction| direction,
        .set, .flip => return rates[(at + 1) % rates.len],
    };
    if (direction > 0) return rates[@min(at + 1, rates.len - 1)];
    // A rate of the project's own between two of them: down to the lower one.
    return if (now > rates[at]) rates[at] else rates[at -| 1];
}

/// The `Setting` whose value button this is, or null.
pub fn owner(world: *const World, entity: Entity) ?Entity {
    if (entity == null_entity) return null;
    for (world.entitiesWith(Setting)) |candidate| {
        const widget = world.getComponent(candidate, Setting) orelse continue;
        if (widget.value == entity) return candidate;
    }
    return null;
}

fn rectOf(nodes: []const layout_mod.Node, entity: Entity) ?layout_mod.Rect {
    for (nodes) |node| {
        if (node.entity == entity) return node.rect;
    }
    return null;
}

test {
    _ = @import("setting_rows_tests.zig");
}
