//! **A state no snapshot can carry whole goes in parts**: 64 quests with their steps,
//! a table of 64 variables with long names. The host sends as many whole rows of it as
//! fit, as the difference from the last state the client said it has, and the same ones
//! until the client has them; then it goes on behind those (`cut`). What a part leaves
//! out stays on the client as it is (`lay`), so nothing the client has goes and comes
//! back while the rest is on its way. docs/NETWORKING.md → "The host".
const std = @import("std");
const quantize = @import("quantize.zig");
const replication = @import("replication.zig");

const Allocator = std.mem.Allocator;
const BitWriter = quantize.BitWriter;
const Layout = replication.Layout;
const Record = replication.Record;
const Slot = replication.Slot;
const max_slots = replication.max_slots;

/// A state like any other, and the baseline of the part after it.
pub const Part = struct {
    record: Record,
    /// The slot the next one begins at.
    next: u16,
};

/// The most a value takes, in bytes: a text of 255 and its length.
const value_room: usize = 260;

/// **`baseline` with as many of `record`'s changes as `room` bits carry**, from slot
/// `from` on and around: the rest of a component in whole rows, a place with all its
/// lanes. Null when not even the first of them fits; with `splits` a row may go in two
/// then, for one that no snapshot carries.
pub fn cut(allocator: Allocator, layout: *const Layout, record: *const Record, baseline: *const Record, from: usize, room: usize, splits: bool) error{OutOfMemory}!?Part {
    const slots = layout.slots;
    var places: [max_slots]u32 = undefined;
    findTexts(slots, record, &places);
    var goes: [max_slots]bool = @splat(false);
    var left = room -| slots.len;
    // How many rows there are goes along always, for as many as are there then.
    for (slots, 0..) |slot, index| {
        if (slot.source == .row_count) left -|= bitsOf(slots, record, baseline, &places, index, index + 1);
    }
    var at: usize = if (from < slots.len) from else 0;
    var walked: usize = 0;
    var any = false;
    while (walked < slots.len) {
        const end = rowEnd(slots, at);
        if (slots[at].source == .row_count) {
            walked += 1;
            at = if (end == slots.len) 0 else end;
            continue;
        }
        const bits = bitsOf(slots, record, baseline, &places, at, end);
        if (bits > left) {
            if (any or !splits) break;
            while (at < end) : (at += 1) {
                const one = bitsOf(slots, record, baseline, &places, at, at + 1);
                if (one > left) break;
                left -= one;
                goes[at] = true;
                any = any or record.values[at] != baseline.values[at];
            }
            break;
        }
        left -= bits;
        for (at..end) |index| {
            goes[index] = true;
            any = any or record.values[index] != baseline.values[index];
        }
        walked += end - at;
        at = if (end == slots.len) 0 else end;
    }
    for (slots, 0..) |slot, index| {
        if (slot.source == .row_count) any = any or rowsThere(slots, record, baseline, &goes, index) != baseline.values[index];
    }
    if (!any) return null;

    const values = try allocator.dupe(u64, baseline.values);
    errdefer allocator.free(values);
    var texts: std.ArrayList(u8) = .empty;
    errdefer texts.deinit(allocator);
    var old_places: [max_slots]u32 = undefined;
    findTexts(slots, baseline, &old_places);
    for (slots, 0..) |slot, index| {
        if (goes[index]) values[index] = record.values[index];
        if (slot.source == .row_count) values[index] = rowsThere(slots, record, baseline, &goes, index);
        if (slot.codec == .text) try appendText(allocator, &texts, if (goes[index]) textAt(record, places[index]) else textAt(baseline, old_places[index]));
    }
    return .{ .record = .{ .values = values, .texts = try texts.toOwnedSlice(allocator) }, .next = @intCast(if (at < slots.len) at else 0) };
}

/// **What a client shows of a part**: what came of it, over what it had. A table is
/// not shorter for it: only the whole state says that rows are gone.
pub fn lay(allocator: Allocator, layout: *const Layout, part: *const Record, baseline: *const Record, had: *const Record) error{OutOfMemory}!Record {
    const slots = layout.slots;
    const values = try allocator.dupe(u64, had.values);
    errdefer allocator.free(values);
    var texts: std.ArrayList(u8) = .empty;
    errdefer texts.deinit(allocator);
    var places: [2][max_slots]u32 = undefined;
    findTexts(slots, part, &places[0]);
    findTexts(slots, had, &places[1]);
    for (slots, values, 0..) |slot, *value, index| {
        const came = part.values[index] != baseline.values[index];
        if (came) value.* = part.values[index];
        if (slot.source == .row_count) value.* = @max(part.values[index], had.values[index]);
        if (slot.codec == .text) try appendText(allocator, &texts, if (came) textAt(part, places[0][index]) else textAt(had, places[1][index]));
    }
    return .{ .values = values, .texts = try texts.toOwnedSlice(allocator) };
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

/// What the changes in slots `at` to `end` take, besides the bit every slot has.
fn bitsOf(slots: []const Slot, record: *const Record, baseline: *const Record, places: *const [max_slots]u32, at: usize, end: usize) usize {
    var bits: usize = 0;
    for (at..end) |index| {
        if (record.values[index] == baseline.values[index]) continue;
        var buffer: [value_room]u8 = undefined;
        var writer = BitWriter.init(&buffer);
        const text = if (slots[index].codec == .text) textAt(record, places[index]) else "";
        replication.writeValue(&writer, slots[index], record.values[index], baseline.values[index], text);
        bits += writer.bit;
    }
    return bits;
}

/// How many rows the table counted by slot `count` has when only `goes` came: none
/// past the first that is still to come.
fn rowsThere(slots: []const Slot, record: *const Record, baseline: *const Record, goes: *const [max_slots]bool, count: usize) u64 {
    var rows = record.values[count];
    for (slots, 0..) |slot, index| {
        if (slot.source != .row_field or slot.rows != slots[count].rows) continue;
        if (slot.row < baseline.values[count] or goes[index]) continue;
        if (record.values[index] != baseline.values[index]) rows = @min(rows, slot.row);
    }
    return rows;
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
