//! **A state no snapshot can carry whole goes in parts**: 64 quests with their steps,
//! a table of 64 variables with long names, a character that lies with every finger
//! bent by hand. The host sends as many whole rows of it as fit, as the difference from
//! the last state the client said it has, and the same ones until the client has them;
//! then it goes on behind those (`cut`). What a part leaves out stays on the client as
//! it is (`lay`), so nothing the client has goes and comes back while the rest is on
//! its way. Where a thing is goes in every part, and a **fall** goes whole or not at
//! all: half of one is a body with its arms somewhere else. docs/NETWORKING.md →
//! "The host".
const std = @import("std");
const quantize = @import("quantize.zig");
const replication = @import("replication.zig");

const Allocator = std.mem.Allocator;
const BitWriter = quantize.BitWriter;
const Layout = replication.Layout;
const Record = replication.Record;
const Slot = replication.Slot;
const Table = replication.Table;
const max_slots = replication.max_slots;

/// A state like any other, and the baseline of the part after it.
pub const Part = struct {
    record: Record,
    /// The slot the next one begins at.
    next: u16,
};

/// The most a value takes, in bytes: a text of 255 and its length.
const value_room: usize = 260;

/// **`baseline` with as many of `record`'s changes as `room` bits carry**: its fall and
/// where it is, then from slot `from` on and around, the rest of a component in whole
/// rows, a place with all its lanes. Null when its fall doesn't fit, or not even the
/// first of the others; with `splits` a row may go in two then, for one that no
/// snapshot carries.
pub fn cut(allocator: Allocator, layout: *const Layout, record: *const Record, baseline: *const Record, from: usize, room: usize, splits: bool) error{OutOfMemory}!?Part {
    const slots = layout.slots;
    var chosen = Chosen{ .layout = layout, .record = record, .baseline = baseline };
    findTexts(slots, record, &chosen.places);
    const ahead = chosen.aheadBits();
    if (ahead > room) return null;
    chosen.left = room - ahead;
    for (layout.tableList()) |*table| {
        if (!table.waits and !chosen.take(table.slots.first, table.slots.first + table.slots.count)) return null;
    }
    for ([_]?usize{ layout.position, layout.rotation, layout.velocity }) |place| {
        if (place) |first| _ = chosen.take(first, rowEnd(slots, first));
    }
    var at: usize = if (from < slots.len) from else 0;
    var walked: usize = 0;
    var any = false;
    while (walked < slots.len) {
        const end = rowEnd(slots, at);
        if (slots[at].source != .row_count and !chosen.goes[at] and !chosen.isEarly(at)) {
            if (!chosen.take(at, end)) {
                if (!any and splits and layout.tableOf(at) == null) while (at < end and chosen.take(at, at + 1)) : (at += 1) {};
                break;
            }
            any = any or chosen.differs(at, end);
        }
        walked += end - at;
        at = if (end == slots.len) 0 else end;
    }

    var buffer: [max_slots]u64 = undefined;
    const now = buffer[0..slots.len];
    for (slots, now, 0..) |slot, *value, index| {
        value.* = if (slot.source == .row_count) chosen.rowsThere(index) else if (chosen.goes[index]) record.values[index] else baseline.values[index];
    }
    // No row of a table is past its last one (`replication.Table`).
    for (slots, now, 0..) |slot, *value, index| {
        if (layout.isEmpty(index, now)) value.* = slot.empty;
    }
    if (std.mem.eql(u64, now, baseline.values)) return null;
    const values = try allocator.dupe(u64, now);
    errdefer allocator.free(values);
    var texts: std.ArrayList(u8) = .empty;
    errdefer texts.deinit(allocator);
    var old_places: [max_slots]u32 = undefined;
    findTexts(slots, baseline, &old_places);
    for (slots, 0..) |slot, index| {
        if (slot.codec != .text) continue;
        const text = if (layout.isEmpty(index, now)) "" else if (chosen.goes[index]) textAt(record, chosen.places[index]) else textAt(baseline, old_places[index]);
        try appendText(allocator, &texts, text);
    }
    return .{ .record = .{ .values = values, .texts = try texts.toOwnedSlice(allocator) }, .next = @intCast(if (at < slots.len) at else 0) };
}

/// Which of a state's changes go in a part, and what room is left.
const Chosen = struct {
    layout: *const Layout,
    record: *const Record,
    baseline: *const Record,
    /// Where in `record.texts` each slot's text begins.
    places: [max_slots]u32 = undefined,
    goes: [max_slots]bool = @splat(false),
    left: usize = 0,

    /// What is said before any value, in bits: which slots changed, and how many rows
    /// there are, for as many as are there then.
    fn aheadBits(self: *const Chosen) usize {
        var bits: usize = self.layout.table_count;
        for (self.layout.tableList()) |*table| {
            if (table.differs(self.baseline, self.record)) bits += table.headBits(self.record);
        }
        for (self.layout.slots, 0..) |slot, index| {
            if (self.layout.tableOf(index) != null) continue;
            bits += 1;
            if (slot.source == .row_count) bits += self.bitsOf(index, index + 1);
        }
        return bits;
    }

    /// Slots `at` to `end` go, when there is room for what changed of them.
    fn take(self: *Chosen, at: usize, end: usize) bool {
        const bits = self.bitsOf(at, end);
        if (bits > self.left) return false;
        self.left -= bits;
        @memset(self.goes[at..end], true);
        return true;
    }

    fn differs(self: *const Chosen, at: usize, end: usize) bool {
        return !std.mem.eql(u64, self.record.values[at..end], self.baseline.values[at..end]);
    }

    /// What the changes in slots `at` to `end` take, besides what is said ahead.
    fn bitsOf(self: *const Chosen, at: usize, end: usize) usize {
        var bits: usize = 0;
        for (at..end) |index| {
            const slot = self.layout.slots[index];
            if (self.layout.tableOf(index)) |table| {
                // Said ahead, or gone with the others past the last one.
                if (index == table.count or table.isPast(index, self.record.values[table.count])) continue;
                // A bit for each slot of a row that changed.
                if (table.rowOf(index) != null and (index - table.rows.first) % table.each == 0 and self.differs(index, index + table.each)) bits += table.each;
            }
            if (self.goes[index]) continue;
            const value = self.record.values[index];
            const old = self.baseline.values[index];
            if (value == old) continue;
            var buffer: [value_room]u8 = undefined;
            var writer = BitWriter.init(&buffer);
            replication.writeValue(&writer, slot, value, old, if (slot.codec == .text) textAt(self.record, self.places[index]) else "");
            bits += writer.bit;
        }
        return bits;
    }

    /// Whether slot `at` is of a new row of a table, and the one before it is not there:
    /// it has to wait for that one.
    fn isEarly(self: *const Chosen, at: usize) bool {
        const table = self.layout.tableOf(at) orelse return false;
        const row = table.rowOf(at) orelse return false;
        return row > self.baseline.values[table.count] and !self.goes[at - table.each];
    }

    /// How many rows the table counted by slot `count` has when only what goes came:
    /// none past the first that is still to come.
    fn rowsThere(self: *const Chosen, count: usize) u64 {
        const slots = self.layout.slots;
        var rows = self.record.values[count];
        for (slots, 0..) |slot, index| {
            if (slot.source != .row_field or slot.rows != slots[count].rows) continue;
            if (slot.row < self.baseline.values[count] or self.goes[index]) continue;
            if (self.record.values[index] != self.baseline.values[index]) rows = @min(rows, slot.row);
        }
        return rows;
    }
};

/// **What a client shows of a part**: what came of it, over what it had. A table is
/// not shorter for it: only the whole state says that rows are gone. A fall is what the
/// part says, which has all of it.
pub fn lay(allocator: Allocator, layout: *const Layout, part: *const Record, baseline: *const Record, had: *const Record) error{OutOfMemory}!Record {
    const slots = layout.slots;
    const values = try allocator.dupe(u64, had.values);
    errdefer allocator.free(values);
    var texts: std.ArrayList(u8) = .empty;
    errdefer texts.deinit(allocator);
    var places: [2][max_slots]u32 = undefined;
    findTexts(slots, part, &places[0]);
    findTexts(slots, had, &places[1]);
    var news: [Table.most]bool = undefined;
    for (layout.tableList(), news[0..layout.table_count]) |*table, *is_news| is_news.* = !table.waits or table.differs(baseline, part);
    for (slots, values, 0..) |slot, *value, index| {
        const table: ?*const Table, const is_news = for (layout.tableList(), news[0..layout.table_count]) |*one, is_news| {
            if (one.slots.has(index)) break .{ one, is_news };
        } else .{ null, true };
        const came = is_news and if (table) |one| cameOf(one, part, baseline, had, index) else part.values[index] != baseline.values[index];
        if (came) value.* = part.values[index];
        if (slot.source == .row_count and is_news and (table == null or table.?.waits)) value.* = @max(part.values[index], had.values[index]);
        if (slot.codec == .text) try appendText(allocator, &texts, if (came) textAt(part, places[0][index]) else textAt(had, places[1][index]));
    }
    return .{ .values = values, .texts = try texts.toOwnedSlice(allocator) };
}

/// Whether a part with news of `table` brought its slot `index`: all of a fall, else the
/// rows that are others than before, each whole, and those the client had not.
fn cameOf(table: *const Table, part: *const Record, baseline: *const Record, had: *const Record, index: usize) bool {
    if (!table.waits) return true;
    const row = table.rowOf(index) orelse return part.values[index] != baseline.values[index];
    if (row >= part.values[table.count]) return false;
    return row >= had.values[table.count] or !std.mem.eql(u64, table.valuesOf(row, part.values), table.valuesOf(row, baseline.values));
}

/// Where what begins at slot `at` and is only right together ends: a row, or a field
/// with its lanes.
fn rowEnd(slots: []const Slot, at: usize) usize {
    const first = slots[at];
    var end = at + 1;
    while (end < slots.len) : (end += 1) {
        const slot = slots[end];
        if (slot.source != first.source) break;
        switch (first.source) {
            .row_field => if (slot.rows != first.rows or slot.row != first.row) break,
            .field => if (slot.descriptor != first.descriptor) break,
            .velocity => {},
            .presence, .row_count => break,
        }
    }
    return end;
}

/// Where in `record.texts` each slot's text begins.
fn findTexts(slots: []const Slot, record: *const Record, places: *[max_slots]u32) void {
    var at: usize = 0;
    for (slots, places[0..slots.len]) |slot, *place| {
        place.* = @intCast(at);
        if (slot.codec == .text and at < record.texts.len) at += 1 + @as(usize, record.texts[at]);
    }
}

fn textAt(record: *const Record, place: usize) []const u8 {
    if (place >= record.texts.len) return "";
    const rest = record.texts[place + 1 ..];
    return rest[0..@min(record.texts[place], rest.len)];
}

fn appendText(allocator: Allocator, texts: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!void {
    try texts.append(allocator, @intCast(text.len));
    try texts.appendSlice(allocator, text);
}

test {
    _ = @import("state_sync_part_tests.zig");
}
