//! **What a slider, a tick box, tabs and a drop-down change in the game** (docs/UI.md ->
//! "Values"): a variable, a component's field, one of the player's options, a value of
//! the list's row it is drawn for. What a screen keeps to itself is `ui/values.zig`'s.
const std = @import("std");
const components = @import("../components/mod.zig");
const variables = @import("../components/variables.zig");
const reactions = @import("../components/reactions.zig");
const setting_mod = @import("../components/setting.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const motion_ops = @import("motion_ops.zig");
const language_ops = @import("language_ops.zig");
const ui_ops = @import("ui_ops.zig");
const ui = @import("../ui/mod.zig");
const World = @import("../ecs/world.zig").World;
const Session = @import("ops.zig").Session;
const log = @import("../util/log.zig").scoped(.ops);

const Value = ui.data.Value;

/// Who writes for the screens of this session.
pub fn writerOf(self: *Session) ui.values.Writer {
    return .{ .ctx = self, .call = write, .slider_step = sliderStep };
}

fn sliderStep(ctx: *anyopaque, slider: *const components.Slider, now: f64, direction: i8) ?f64 {
    if (!std.mem.eql(u8, slider.getBind(), "setting.render_scale")) return null;
    const session: *Session = @ptrCast(@alignCast(ctx));
    if (!gameflow_ops.adaptivePicture(session)) return null;
    // As in Slider.stepped, a continuous slider moves a twentieth of its
    // way per press, a reversed one counts down and none leaves its ends.
    const range = slider.max - slider.min;
    if (range == 0) return null;
    const step = if (slider.step == 0) @abs(range) / 20 else @abs(slider.step);
    const next = gameflow_ops.pictureStep(session, @floatCast(now), step, if (range < 0) -direction else direction);
    return std.math.clamp(next, @min(slider.min, slider.max), @max(slider.min, slider.max));
}

fn write(ctx: *anyopaque, screen: *const World, change: *const ui.values.Change) bool {
    const self: *Session = @ptrCast(@alignCast(ctx));
    return put(self, screen, change);
}

/// Put a value where it is kept. False when nothing goes by that name, or it does not
/// take such a value.
fn put(self: *Session, screen: *const World, change: *const ui.values.Change) bool {
    switch (change.place) {
        .own, .shared => return false,
        .row => |name| return putInRow(self, screen, change, name),
        .outside => |name| {
            if (isOfMatch(self, name)) {
                const told = &self.screen_state.has_told_match;
                if (!told.*) log.warn("{s} changes nothing: \"{s}\" is the match's, the same on every machine, and a screen is this player's alone (docs/UI.md -> \"Values\")", .{ screen.getName(change.entity) orelse "a widget", name });
                told.* = true;
                return false;
            }
            if (putOutside(self, name, change.value)) return true;
            // Said once, not for every step of a knob.
            const said = std.hash.Wyhash.hash(1, name);
            if (self.screen_state.unknown_bind != said) {
                self.screen_state.unknown_bind = said;
                log.warn("\"{s}\" is bound to \"{s}\", which is no variable, option or field that takes this", .{ screen.getName(change.entity) orelse "a widget", name });
            }
            return false;
        },
    }
}

/// Whether it is a value of a game that has to be the same on every machine of a match. A
/// player's options are their own there too.
fn isOfMatch(self: *Session, name: []const u8) bool {
    if (!self.screen_state.is_shared) return false;
    if (std.mem.eql(u8, name, ui.bindings.still_name) or std.mem.eql(u8, name, ui.bindings.language_name)) return false;
    if (std.mem.startsWith(u8, name, "setting.")) return false;
    if (variables.tableConst(&self.world)) |table| if (table.get(name) != null) return true;
    return ui.bindings.targetOf(name, .{ .game = &self.world, .registry = &self.registry }) != null;
}

fn putOutside(self: *Session, name: []const u8, value: Value) bool {
    if (std.mem.eql(u8, name, ui.bindings.still_name)) {
        if (!self.resimulating) motion_ops.setStill(self, isYes(value));
        return true;
    }
    if (std.mem.eql(u8, name, ui.bindings.language_name)) {
        var words: [ui.words.value_room]u8 = undefined;
        return language_ops.choose(self, wordsOf(value, &words));
    }
    if (std.mem.startsWith(u8, name, "setting.")) {
        const kind = setting_mod.kindOf(name["setting.".len..]) orelse return false;
        // The player's own, which no rollback takes back.
        if (self.resimulating) return true;
        switch (kind) {
            .fullscreen => gameflow_ops.setFullscreen(self, isYes(value)),
            .volume => |bus| return gameflow_ops.moveVolume(self, bus, @floatCast(value.asNumber() orelse return false)),
            .render_scale => return gameflow_ops.moveRenderScale(self, @floatCast(value.asNumber() orelse return false)),
            .frame_rate => return gameflow_ops.chooseFrameRate(self, @floatCast(value.asNumber() orelse return false)),
        }
        return true;
    }
    var buffer: [ui.words.value_room]u8 = undefined;
    if (variables.tableConst(&self.world)) |table| if (table.get(name)) |variable| {
        const change = switch (variable.kind) {
            .number => variables.setNumber(&self.world, name, value.asNumber() orelse return false),
            .flag => variables.setFlag(&self.world, name, isYes(value)),
            .text => variables.setText(&self.world, name, wordsOf(value, &buffer)),
        } orelse return false;
        var event = components.event_bus.Event{ .kind = .variable, .source = change.entity, .number = change.number };
        event.setName(name);
        self.bus.emitNextFrame(event);
        return true;
    };
    const target = ui.bindings.targetOf(name, .{ .game = &self.world, .registry = &self.registry }) orelse return false;
    const ptr = self.world.getComponentByMetaMut(target.entity, target.meta) orelse return false;
    reactions.writeText(ptr, target.field, wordsOf(value, &buffer)) catch return false;
    return true;
}

/// A value of the row stays the row's until the table is given again; a script hears of
/// it (`ui_change`) and does with it what the game means by it.
fn putInRow(self: *Session, screen: *const World, change: *const ui.values.Change, name: []const u8) bool {
    if (self.resimulating) return true;
    var at = change.entity;
    for (0..ui.layout.max_depth) |_| {
        if (screen.getComponent(at, components.List)) |list| {
            const rows = self.screen_state.tables.find(list.getItems()) orelse return false;
            const index = rows.indexOf(change.row) orelse return false;
            rows.update(index, &.{.{ .name = name, .value = change.value }}) catch return false;
            return true;
        }
        at = screen.getParent(at) orelse return false;
    }
    return false;
}

fn isYes(value: Value) bool {
    return value.truthy() and !ui.values.says(value, "false");
}

fn wordsOf(value: Value, buffer: []u8) []const u8 {
    if (value == .text) return value.text;
    var writer: std.Io.Writer = .fixed(buffer);
    value.write(&writer) catch {};
    return writer.buffered();
}

/// What a widget holds: the text of a field, a slider's number, true or false for a tick
/// box and a switch, the value of the chosen tab, option or radio button. `row` is the
/// identity of the list's row it is asked in, 0 for none. Null for any other widget.
pub fn read(self: *Session, instance: *ui.Instance, entity: ui.layout.Entity, row: u32, buffer: []u8) ?Value {
    if (ui_ops.fieldText(instance, entity)) |text| return .{ .text = text };
    const world = &instance.world;
    const holder = ui.values.Holder.of(world, entity) orelse return null;
    var names = ui.names.Names{ .sources = ui_ops.sourcesOf(self, world, &instance.view) };
    var scope = ui.words.Scope{ .outside = names.gameOnly(), .strings = &self.strings };
    if (ui.names.rowOf(names.sources.own.?, entity, row)) |found| {
        scope.row = &found.set.rows.items[found.index];
        scope.index = found.index;
    }
    const value = holder.read(row, &instance.view, &scope, buffer);
    const toggle = world.getComponent(entity, components.Toggle) orelse return value;
    return if (toggle.kind == .radio) value else .{ .boolean = ui.value_layout.isOn(toggle, value) };
}

/// Another value for a widget, by a script: `change` is what a person does. False when
/// there is no such widget, or what it is bound to does not take it.
pub fn set(self: *Session, instance: *ui.Instance, entity: ui.layout.Entity, value: Value) bool {
    var buffer: [ui.words.value_room]u8 = undefined;
    if (ui_ops.setFieldText(instance, entity, wordsOf(value, &buffer))) return true;
    const holder = ui.values.Holder.of(&instance.world, entity) orelse return false;
    const view = &instance.view;
    switch (holder.place) {
        .own => view.values.putOwn(view.allocator, .{ .entity = holder.keeper }, value) catch return false,
        .shared => |name| view.values.putShared(view.allocator, name, value) catch return false,
        .row => return false,
        .outside => if (!put(self, &instance.world, &.{ .entity = entity, .place = holder.place, .value = value })) return false,
    }
    view.touch();
    return true;
}

test {
    _ = @import("value_ops_tests.zig");
}
