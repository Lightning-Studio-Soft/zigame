//! **What a `{name}` on a screen means** (docs/UI.md -> "Bindings"), for whatever
//! asks: a line of words, a bar, a condition, a list's filter. In this order:
//!
//! ```
//! {level.name}  {setting.volume.music}   the host's own (`bindings.Extra`)
//! {Bag.count}   {Bag.selected.name}      a list of this screen, by its name
//! {Search.value}                         what stands in a text field of it
//! {Volume.value}  {Hard.on}  {screen.page}   what a slider, a tick box, tabs hold
//! {coins}                                the game's variables
//! {Player/Health.current}                a component field of a game entity
//! {time}                                 the seconds the game has run
//! {link}                                 the link that was pressed, in its row
//! ```
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const field_access = @import("../ecs/field_access.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const variables = @import("../components/variables.zig");
const bindings = @import("bindings.zig");
const data = @import("data.zig");
const field_layout = @import("field_layout.zig");
const graphemes = @import("graphemes.zig");
const options_mod = @import("options.zig");
const strings_mod = @import("strings.zig");
const tips_mod = @import("tips.zig");
const value_layout = @import("value_layout.zig");
const values = @import("values.zig");
const view_mod = @import("view.zig");
const words = @import("words.zig");

const World = world_mod.World;
const Entity = sparse_set.Entity;

/// The screen a line is on: what its lists show and what is chosen in them.
pub const Own = struct {
    world: *const World,
    view: *view_mod.View,
    tables: *const data.Store,
};

/// Answers for one screen; lives where it is made and is asked through
/// `outside`.
pub const Names = struct {
    sources: bindings.Sources,
    own: ?Own = null,

    pub fn outside(self: *Names) words.Outside {
        return .{ .ctx = self, .lookup = lookup, .number = numberOf };
    }

    /// Only what the screen itself knows: what a reaction row's line is filled
    /// with, where `{coins}` stays as written for the label that shows it.
    pub fn ownOnly(self: *Names) words.Outside {
        return .{ .ctx = self, .lookup = lookupNow };
    }

    /// …and what is in the hand: by the time a label says the line it may be let go.
    fn lookupNow(ctx: *anyopaque, name: []const u8, buffer: []u8) ?data.Value {
        const self: *Names = @ptrCast(@alignCast(ctx));
        if (!std.mem.startsWith(u8, name, words.drag_prefix)) return lookupOwn(ctx, name, buffer);
        const value = self.hostValue(name, buffer) orelse return null;
        return if (value.text.len == 0) null else value;
    }

    fn lookup(ctx: *anyopaque, name: []const u8, buffer: []u8) ?data.Value {
        const self: *Names = @ptrCast(@alignCast(ctx));
        if (self.hostValue(name, buffer)) |value| return value;
        if (lookupOwn(ctx, name, buffer)) |value| return value;
        return self.gameValue(name);
    }

    /// Everything but the screen's own: what a slider or a tick box may be bound to.
    fn lookupGame(ctx: *anyopaque, name: []const u8, buffer: []u8) ?data.Value {
        const self: *Names = @ptrCast(@alignCast(ctx));
        return self.hostValue(name, buffer) orelse self.gameValue(name);
    }

    /// The names that are not this screen's.
    pub fn gameOnly(self: *Names) words.Outside {
        return .{ .ctx = self, .lookup = lookupGame, .number = numberOf };
    }

    fn hostValue(self: *const Names, name: []const u8, buffer: []u8) ?data.Value {
        const extra = self.sources.extra orelse return null;
        return .{ .text = extra.lookup(extra.ctx, name, buffer) orelse return null };
    }

    fn gameValue(self: *const Names, name: []const u8) ?data.Value {
        const game = self.sources.game orelse return null;
        if (variables.tableConst(game)) |table| if (table.get(name)) |variable| return switch (variable.kind) {
            .number => .{ .number = variable.number },
            .flag => .{ .boolean = variable.flag },
            .text => .{ .text = variable.getText() },
        };
        if (fieldValue(self.sources, name)) |value| return value;
        if (!std.mem.eql(u8, name, bindings.time_name)) return null;
        return .ofNumber(self.sources.time orelse return null);
    }

    fn numberOf(ctx: *anyopaque, name: []const u8) ?f64 {
        const self: *Names = @ptrCast(@alignCast(ctx));
        const extra = self.sources.extra orelse return null;
        const number = extra.number orelse return null;
        return data.tidy(number(extra.ctx, name) orelse return null);
    }

    fn lookupOwn(ctx: *anyopaque, name: []const u8, buffer: []u8) ?data.Value {
        const self: *Names = @ptrCast(@alignCast(ctx));
        const own = self.own orelse return null;
        const dot = std.mem.indexOfScalar(u8, name, '.') orelse return null;
        if (std.mem.startsWith(u8, name, values.shared_prefix)) return sharedValue(own, name[values.shared_prefix.len..]);
        const entity = bindings.findByName(own.world, name[0..dot]) orelse return null;
        const asked = name[dot + 1 ..];
        if (own.world.getComponent(entity, components.TextField)) |field| return typedValue(own, entity, field, asked, buffer);
        if (own.world.getComponent(entity, components.List)) |list| return listValue(own, entity, list, asked);
        return self.heldValue(own, entity, asked, buffer);
    }

    /// What `{<Slider>.value}` and its like say: what it holds (`value`), whether a
    /// toggle is on (`on`), and the words of what a drop-down has chosen (`label`).
    fn heldValue(self: *Names, own: Own, entity: Entity, asked: []const u8, buffer: []u8) ?data.Value {
        const holder = values.Holder.of(own.world, entity) orelse return null;
        const scope = words.Scope{ .outside = self.gameOnly(), .strings = self.sources.strings };
        const value = holder.read(0, own.view, &scope, buffer);
        if (std.mem.eql(u8, asked, "value")) return value;
        if (std.mem.eql(u8, asked, "on")) {
            const toggle = own.world.getComponent(entity, components.Toggle) orelse return null;
            return .{ .boolean = value_layout.isOn(toggle, value) };
        }
        if (!std.mem.eql(u8, asked, "label")) return null;
        if (own.world.getComponent(entity, components.Tabs)) |tabs| {
            for (tabs.getTabs()) |*tab| if (values.says(value, tab.getValue())) return .{ .text = words.into(buffer, strings_mod.spoken(self.sources.strings, tab.getLabel()), &scope) };
            return .none;
        }
        const dropdown = own.world.getComponent(entity, components.Dropdown) orelse return null;
        const options = options_mod.Options.of(dropdown, own.tables);
        const index = options.find(value, &scope) orelse return .none;
        return .{ .text = options.labelAt(index, &scope, buffer) };
    }
};

/// What `{screen.page}` says: what somebody put there, else what the widget bound to it
/// begins with. A name no widget has is nobody's.
fn sharedValue(own: Own, name: []const u8) ?data.Value {
    if (own.view.values.shared.get(name)) |value| return value;
    const begins = values.beginsAs(own.world, name);
    return if (begins == .none and !values.isShared(own.world, name)) null else begins;
}

/// What `{<TextField>.…}` says: the text itself (`value`), its letters as a person
/// counts them (`length`), and whether it is as its pattern asks (`valid`).
fn typedValue(own: Own, entity: Entity, field: *const components.TextField, asked: []const u8, buffer: []u8) ?data.Value {
    const text = if (own.view.fields.get(entity)) |held| held.edit.getText() else field.getText();
    if (std.mem.eql(u8, asked, "value")) {
        const kept = graphemes.beginningOf(text, buffer.len);
        @memcpy(buffer[0..kept.len], kept);
        return .{ .text = buffer[0..kept.len] };
    }
    if (std.mem.eql(u8, asked, "length")) return .{ .number = @floatFromInt(graphemes.count(text)) };
    if (std.mem.eql(u8, asked, "valid")) return .{ .boolean = field_layout.isRight(field, text) };
    return null;
}

/// What `{<List>.…}` says: how many rows are shown (`count`) or chosen (`chosen`),
/// or a value of the chosen row (`selected.price`; of the first one chosen when
/// there are several). Nothing at all when none is.
fn listValue(own: Own, entity: Entity, list: *const components.List, asked: []const u8) ?data.Value {
    const held = own.view.lists.get(entity);
    if (std.mem.eql(u8, asked, "count")) return .{ .number = @floatFromInt(if (held) |live| live.order.items.len else 0) };
    if (std.mem.eql(u8, asked, "chosen")) return .{ .number = @floatFromInt(if (held) |live| live.selected.count() else 0) };
    if (std.mem.eql(u8, asked, "selected")) return .{ .boolean = if (held) |live| live.selected.count() != 0 else false };
    if (!std.mem.startsWith(u8, asked, "selected.")) return null;
    const live = held orelse return .none;
    if (live.selected.count() == 0) return .none;
    const set = own.tables.find(list.getItems()) orelse return .none;
    const index = set.indexOf(live.selected.keys()[0]) orelse return .none;
    return set.rows.items[index].get(asked["selected.".len..]);
}

/// A component's field as a value: `Health.current` of the first entity with one,
/// `Player/Health.current` of that one.
fn fieldValue(sources: bindings.Sources, name: []const u8) ?data.Value {
    const found = bindings.fieldOf(name, sources) orelse return null;
    return switch (found.field.field_type) {
        .float => .ofNumber(field_access.readFloat(found.ptr, found.field)),
        .int => .{ .number = @floatFromInt(field_access.readInt(found.ptr, found.field)) },
        .bool => .{ .boolean = field_access.readBool(found.ptr, found.field) },
        .string => .{ .text = field_access.readString(found.ptr, found.field) },
        .enum_field => .{ .text = field_access.readEnumName(found.ptr, found.field) orelse "" },
        else => null,
    };
}

/// The row of a list something happened in: its table, and its place there.
pub const Happened = struct { list: Entity, set: *const data.Set, index: usize };

/// The list row an event of a screen is about, or null. In a tooltip it is the row that
/// is about.
pub fn rowOf(own: Own, source: Entity, row: u32) ?Happened {
    if (row == 0 or row >= view_mod.first_piece) return null;
    if (tips_mod.isRow(row)) return own.view.tips.rowOf(own, row);
    var at = source;
    for (0..16) |_| {
        if (own.world.getComponent(at, components.List)) |list| {
            const set = own.tables.find(list.getItems()) orelse return null;
            return .{ .list = at, .set = set, .index = set.indexOf(row) orelse return null };
        }
        at = own.world.getParent(at) orelse return null;
    }
    return null;
}

test {
    _ = @import("names_tests.zig");
}
