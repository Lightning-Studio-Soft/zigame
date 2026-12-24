//! **What is in the hand** (docs/UI.md -> "Drag and drop"): a thing that was taken from a
//! screen, what of any screen would take it, and what putting it there does to the tables
//! the two are rows of.
//!
//! The session has one hand (`ops/carry_ops.zig`), for a thing goes from one screen to
//! another. What is here needs no session: who asks brings the row and the names.
const std = @import("std");
const components = @import("../components/mod.zig");
const conditions = @import("conditions.zig");
const data = @import("data.zig");
const strings_mod = @import("strings.zig");
const view_mod = @import("view.zig");
const words = @import("words.zig");
const World = @import("../ecs/world.zig").World;

const DropSlot = components.DropSlot;
const Field = data.Field;
const Row = data.Row;
const Spot = view_mod.Spot;
const Allocator = std.mem.Allocator;

/// The table a thing is a row of and what the thing is called, beside its own values:
/// `{drag.list}`, `{drag.value}`. A value of that name wins.
const list_field = "list";
const value_field = "value";

/// What a place says to what is in the hand.
pub const Answer = enum {
    /// Nothing can be put there.
    none,
    /// It is where the thing is from.
    home,
    takes,
    refuses,
};

/// The place that is asked, and what its lines may say.
pub const Place = struct {
    world: *const World,
    spot: Spot,
    /// The row that is there, for a row of a list.
    row: ?*const Row = null,
    index: usize = 0,
    outside: ?words.Outside = null,
    strings: ?*const strings_mod.Table = null,

    pub fn scope(self: *const Place, drag: ?*const Row) words.Scope {
        return .{ .row = self.row, .index = self.index, .outside = self.outside, .strings = self.strings, .drag = drag };
    }
};

/// A thing, from when it is taken until it is let go.
pub const Carried = struct {
    /// What it was when it was taken, in memory of its own: the row, and the same with
    /// `list` and `value` for whoever names it.
    held: data.Set,
    /// The world of the screen it is from, and where in it.
    world: *const World,
    spot: Spot,
    /// The table it is a row of; empty for a widget that is no row.
    table_buffer: [data.max_set_name_len]u8 = @splat(0),
    table_len: u8 = 0,
    /// What its own place says of what comes there, when it is a slot as well.
    home: ?DropSlot = null,
    /// How many were taken of a row that counts them; null is all of them.
    part: ?f64 = null,
    /// Where its corner is drawn, and how big it was, pixels at 1080p.
    at: [2]f32 = .{ 0, 0 },
    size: [2]f32 = .{ 0, 0 },

    /// Take what stands at `place`. `table` is what its list shows, `value` what it is
    /// called.
    pub fn of(allocator: Allocator, place: *const Place, table_name: []const u8, value: []const u8) error{OutOfMemory}!Carried {
        var out = Carried{ .held = .init(allocator), .world = place.world, .spot = place.spot };
        errdefer out.held.deinit();
        var fields: [data.max_fields]Field = undefined;
        var count: usize = 0;
        if (place.row) |found| for (found.fields()) |field| {
            fields[count] = field;
            count += 1;
        };
        try hold(&out.held, fields[0..count]);
        for ([_]Field{ .{ .name = list_field, .value = .{ .text = table_name } }, .{ .name = value_field, .value = .{ .text = value } } }) |field| {
            if (count == fields.len or out.row().get(field.name) != .none) continue;
            fields[count] = field;
            count += 1;
        }
        try hold(&out.held, fields[0..count]);
        const length = @min(table_name.len, out.table_buffer.len);
        @memcpy(out.table_buffer[0..length], table_name[0..length]);
        out.table_len = @intCast(length);
        if (place.world.getComponent(place.spot.entity, DropSlot)) |slot| out.home = slot.*;
        return out;
    }

    fn hold(held: *data.Set, fields: []const Field) error{OutOfMemory}!void {
        held.insert(held.count(), fields) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A table of two rows is not full, and no row of it was asked for.
            error.TooManyRows, error.NoSuchRow => unreachable,
        };
    }

    pub fn deinit(self: *Carried) void {
        self.held.deinit();
        self.* = undefined;
    }

    /// What it is, as its list had it.
    pub fn row(self: *const Carried) *const Row {
        return &self.held.rows.items[0];
    }

    /// The same with `list` and `value`: what `{drag.…}` says.
    pub fn named(self: *const Carried) *const Row {
        return &self.held.rows.items[1];
    }

    pub fn table(self: *const Carried) []const u8 {
        return self.table_buffer[0..self.table_len];
    }

    /// What it is called in an event, written into `buffer`.
    pub fn valueIn(self: *const Carried, buffer: []u8) []const u8 {
        var writer: std.Io.Writer = .fixed(buffer);
        self.named().get(value_field).write(&writer) catch {};
        return data.cutText(writer.buffered(), buffer.len);
    }

    fn homeSlot(self: *const Carried) ?*const DropSlot {
        return if (self.home) |*own| own else null;
    }

    /// Half as many; what is one of a kind cannot be parted.
    pub fn halve(self: *Carried) error{OutOfMemory}!void {
        const slot = self.homeSlot() orelse return;
        const many = self.part orelse numberOf(self.row(), slot.getAdds()) orelse return;
        if (many < 2) return;
        const half = @ceil(many / 2);
        for (0..self.held.count()) |index| {
            self.held.update(index, &.{.{ .name = slot.getAdds(), .value = .{ .number = half } }}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooManyRows, error.NoSuchRow => unreachable,
            };
        }
        self.part = half;
    }

    // ─── What takes it ───────────────────────────────────────────────────────

    pub fn answer(self: *const Carried, place: *const Place) Answer {
        const slot = place.world.getComponent(place.spot.entity, DropSlot) orelse return .none;
        if (place.world == self.world and place.spot.is(self.spot)) return .home;
        // The room of a list whose rows are the slots.
        if (place.row == null and slot.does == .swap and place.world.hasComponent(place.spot.entity, components.List)) return .none;
        const scope = place.scope(self.named());
        if (!conditions.met(slot.getAccepts(), &scope)) return .refuses;
        const there = place.row orelse return .takes;
        if (self.table_len == 0 or slot.does == .none or slot.does == .move) return .takes;
        if (isBare(there, slot)) return .takes;
        if (self.isSame(there, slot)) return if (roomIn(there, slot, &scope) > 0) .takes else .refuses;
        if (slot.does == .copy and !self.isFrom(place)) return .takes;
        // The two change places: what is there must fit where this was.
        const home = self.homeSlot() orelse return .refuses;
        if (self.part != null) return .refuses;
        const back = words.Scope{ .row = self.row(), .outside = place.outside, .strings = place.strings, .drag = there };
        return if (conditions.met(home.getAccepts(), &back)) .takes else .refuses;
    }

    /// Whether a place shows the table this is from.
    fn isFrom(self: *const Carried, place: *const Place) bool {
        const list = place.world.getComponent(place.spot.entity, components.List) orelse return false;
        return std.mem.eql(u8, list.getItems(), self.table());
    }

    /// Whether what is there is one more of the same: every value is, but for the one that
    /// counts them and those that belong to the two places.
    fn isSame(self: *const Carried, there: *const Row, slot: *const DropSlot) bool {
        const mine = self.row();
        const counts = slot.getAdds();
        if (numberOf(there, counts) == null or numberOf(mine, counts) == null) return false;
        const pairs = [_][2]*const Row{ .{ mine, there }, .{ there, mine } };
        for (pairs) |pair| for (pair[0].fields()) |field| {
            if (std.mem.eql(u8, field.name, counts) or slot.stays(field.name) or self.staysHome(field.name)) continue;
            if (!field.value.eql(pair[1].get(field.name))) return false;
        };
        return true;
    }

    fn staysHome(self: *const Carried, name: []const u8) bool {
        const home = self.homeSlot() orelse return false;
        return home.stays(name);
    }

    // ─── Putting it there ────────────────────────────────────────────────────

    /// **It was let go on a place that takes it**: the tables change as the slot says. What
    /// comes back is the row it is now, 0 when it is none.
    pub fn put(self: *Carried, tables: *const data.Store, place: *const Place) data.Set.Error!u32 {
        const slot = place.world.getComponent(place.spot.entity, DropSlot) orelse return 0;
        const list = place.world.getComponent(place.spot.entity, components.List) orelse return 0;
        if (slot.does == .none or self.table_len == 0) return place.spot.row;
        const from = tables.find(self.table()) orelse return error.NoSuchRow;
        const source = from.indexOf(self.spot.row) orelse return error.NoSuchRow;
        const to = tables.find(list.getItems()) orelse return error.NoSuchRow;
        const target: ?usize = if (place.row) |there| to.indexOf(there.identity) orelse return error.NoSuchRow else null;

        var arena_state = std.heap.ArenaAllocator.init(self.held.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const home = self.homeSlot();
        const mine = try valuesOf(arena, &from.rows.items[source], home, .thing);

        if (slot.does == .move) {
            const index = target orelse to.count();
            if (from == to) {
                try to.move(source, index);
                return self.spot.row;
            }
            try to.insert(index, mine);
            const identity = to.rows.items[@min(index, to.count() - 1)].identity;
            try self.leave(arena, from, source);
            return identity;
        }
        const index = target orelse {
            try to.insert(to.count(), mine);
            return to.rows.items[to.count() - 1].identity;
        };
        const there = &to.rows.items[index];
        const identity = there.identity;
        const stays = try valuesOf(arena, there, slot, .place);
        const scope = place.scope(self.named());
        const is_same = self.isSame(there, slot);
        if (is_same or isBare(there, slot)) {
            const many = self.part orelse numberOf(self.row(), slot.getAdds()) orelse {
                try to.set(index, try joined(arena, stays, mine));
                if (slot.does != .copy or from == to) try self.leave(arena, from, source);
                return identity;
            };
            const were: f64 = if (is_same) numberOf(there, slot.getAdds()).? else 0;
            const moved = @min(many, roomIn(if (is_same) there else null, slot, &scope));
            if (moved <= 0) return identity;
            try to.set(index, try counted(arena, try joined(arena, stays, mine), slot.getAdds(), were + moved));
            if (slot.does == .copy and from != to) return identity;
            const left = numberOf(&from.rows.items[source], slot.getAdds()).? - moved;
            if (left <= 0) {
                try self.leave(arena, from, source);
            } else {
                try from.update(source, &.{.{ .name = slot.getAdds(), .value = .{ .number = left } }});
            }
            return identity;
        }
        if (slot.does == .copy and from != to) {
            try to.set(index, try joined(arena, stays, mine));
            return identity;
        }
        const theirs = try valuesOf(arena, there, slot, .thing);
        const left_behind = try valuesOf(arena, &from.rows.items[source], home, .place);
        try to.set(index, try joined(arena, stays, mine));
        try from.set(source, try joined(arena, left_behind, theirs));
        return identity;
    }

    /// It was let go where nothing takes it, and its `Draggable` says that clears it.
    pub fn clear(self: *Carried, tables: *const data.Store) data.Set.Error!void {
        const from = tables.find(self.table()) orelse return;
        const source = from.indexOf(self.spot.row) orelse return;
        var arena_state = std.heap.ArenaAllocator.init(self.held.allocator);
        defer arena_state.deinit();
        try self.leave(arena_state.allocator(), from, source);
    }

    /// What becomes of the row it was: a slot is empty then, and any other list is a row
    /// shorter.
    fn leave(self: *const Carried, arena: Allocator, from: *data.Set, source: usize) data.Set.Error!void {
        const home = self.homeSlot() orelse return from.remove(source);
        if (home.does == .move) return from.remove(source);
        try from.set(source, try valuesOf(arena, &from.rows.items[source], home, .place));
    }
};

/// Whether a row has nothing in it but what belongs to its place.
pub fn isBare(row: *const Row, slot: ?*const DropSlot) bool {
    for (row.fields()) |field| {
        if (slot) |own| if (own.stays(field.name)) continue;
        if (field.value.truthy()) return false;
    }
    return true;
}

fn numberOf(row: *const Row, name: []const u8) ?f64 {
    return if (name.len == 0) null else row.get(name).asNumber();
}

/// How many more fit into a row; a line that is no number is no limit.
fn roomIn(there: ?*const Row, slot: *const DropSlot, scope: *const words.Scope) f64 {
    const none = std.math.inf(f64);
    if (slot.most_len == 0) return none;
    var buffer: [words.value_room]u8 = undefined;
    const said = std.mem.trim(u8, words.into(&buffer, slot.getMost(), scope), " ");
    const most = (data.Value{ .text = said }).asNumber() orelse return none;
    const were = if (there) |row| numberOf(row, slot.getAdds()) orelse 0 else 0;
    return @max(most - were, 0);
}

/// The values of a row that go with the thing, or those that stay at its place, in memory
/// of the arena: the row they are from is about to change.
fn valuesOf(arena: Allocator, row: *const Row, slot: ?*const DropSlot, which: enum { thing, place }) error{OutOfMemory}![]Field {
    var out: std.ArrayList(Field) = .empty;
    for (row.fields()) |field| {
        const stays = if (slot) |own| own.stays(field.name) else false;
        if (stays != (which == .place)) continue;
        try out.append(arena, .{
            .name = try arena.dupe(u8, field.name),
            .value = if (field.value == .text) .{ .text = try arena.dupe(u8, field.value.text) } else field.value,
        });
    }
    return out.items;
}

/// What stays and what comes, one row; what stays wins.
fn joined(arena: Allocator, stays: []const Field, comes: []const Field) error{OutOfMemory}![]Field {
    var out: std.ArrayList(Field) = .empty;
    try out.appendSlice(arena, stays);
    for (comes) |field| {
        const is_there = for (stays) |own| {
            if (std.mem.eql(u8, own.name, field.name)) break true;
        } else false;
        if (!is_there) try out.append(arena, field);
    }
    return out.items;
}

/// The same with this many of them.
fn counted(arena: Allocator, fields: []Field, name: []const u8, many: f64) error{OutOfMemory}![]Field {
    if (name.len == 0) return fields;
    for (fields) |*field| if (std.mem.eql(u8, field.name, name)) {
        field.value = .{ .number = many };
        return fields;
    };
    var out: std.ArrayList(Field) = .empty;
    try out.appendSlice(arena, fields);
    try out.append(arena, .{ .name = name, .value = .{ .number = many } });
    return out.items;
}

test {
    _ = @import("carry_tests.zig");
}
