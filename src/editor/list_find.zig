//! **The one way the editor's lists are searched**: which entries a few typed
//! words mean, best first, and when a list has a search at all. Pure: no
//! window, no allocator. The field the words are typed in is
//! `search_field.zig`.
//!
//! Every word is found somewhere in the entry (its name, its group, what it
//! says about itself), whatever the case of A to Z, or begins one of the other words
//! people use for it: the list shows none of those, and who looks for gravity must not
//! get a row for its "antigravity". An entry whose name starts with what was typed
//! comes first, then one whose name holds it, then one that is called so (its group,
//! its place, the words people use for it), then one whose description only mentions
//! it; between equals the list's own order decides.
//!
//! ```zig
//! var left = list_find.order(self.search.text(), Row, self.rows[0..self.count], entryOf);
//! while (left.next()) |index| self.drawRow(index);
//! ```
const std = @import("std");

/// **The most entries a list has without a search.** A list that can never hold
/// more has none; one that grows with the project shows it from the next entry on.
pub const most_without: usize = 10;

/// Whether a list of `count` entries shows a search.
pub fn needed(count: usize) bool {
    return count > most_without;
}

/// What a search reads of one entry.
pub const Entry = struct {
    name: []const u8,
    group: []const u8 = "",
    /// Its description, its path: what the list or its tooltip says of it.
    about: []const u8 = "",
    /// The words people use for it that the rest lacks. Never shown, and found from
    /// the start of a word only.
    also: []const u8 = "",
    /// Where it is, when that is more than its group.
    place: []const u8 = "",
};

/// How well an entry fits, best first.
pub const Rank = enum {
    name_starts,
    name_holds,
    /// Every word is in its name, its group or its place, or begins one of the other
    /// words people use for it: "collision" is Collider, before what is said to have one.
    called_so,
    /// Its description has to be read to find it.
    mentioned,
    not_found,
};

/// The ranks of what is found, best first.
pub const found_ranks = [_]Rank{ .name_starts, .name_holds, .called_so, .mentioned };

/// What was typed, without the blanks around it.
pub fn trimmed(query: []const u8) []const u8 {
    return std.mem.trim(u8, query, " \t\r\n");
}

/// How `query` fits `entry`. Nothing typed fits everything alike.
pub fn rankOf(query: []const u8, entry: Entry) Rank {
    const wanted = trimmed(query);
    if (wanted.len == 0) return .name_starts;
    // "follow camera" is FollowCamera, and "ambient-occlusion" ambient_occlusion.
    if (placeIn(entry.name, wanted)) |at| return if (at == 0) .name_starts else .name_holds;
    var rank: Rank = .called_so;
    var words = std.mem.tokenizeAny(u8, wanted, " \t\r\n");
    while (words.next()) |word| {
        if (foundIn(word, &.{&.{ entry.name, entry.group, entry.place }}) or beginsWord(entry.also, word)) continue;
        if (!foundIn(word, &.{&.{entry.about}})) return .not_found;
        rank = .mentioned;
    }
    return rank;
}

/// Whether a word of `text` begins with `start`.
fn beginsWord(text: []const u8, start: []const u8) bool {
    var from: usize = 0;
    while (std.ascii.findIgnoreCasePos(text, from, start)) |at| : (from = at + 1) {
        if (at == 0 or !std.ascii.isAlphanumeric(text[at - 1])) return true;
    }
    return false;
}

/// Whether every word of `query` is found somewhere in the texts of `lists`,
/// whatever the case of a letter from A to Z. For an entry with lists of its own in it.
pub fn foundIn(query: []const u8, lists: []const []const []const u8) bool {
    var words = std.mem.tokenizeAny(u8, query, " \t\r\n");
    next: while (words.next()) |word| {
        for (lists) |list| {
            for (list) |text| if (std.ascii.findIgnoreCase(text, word) != null) continue :next;
        }
        return false;
    }
    return true;
}

/// Whether every word of `query` is found in `entry`.
pub fn matches(query: []const u8, entry: Entry) bool {
    return rankOf(query, entry) != .not_found;
}

/// Where `wanted` starts in `name`, in any case, with the blanks, `_` and `-` of
/// both left out. Null when it is not there, or nothing but those.
fn placeIn(name: []const u8, wanted: []const u8) ?usize {
    for (0..name.len) |start| {
        if (isSeparator(name[start])) continue;
        var at = start;
        var letters: usize = 0;
        for (wanted) |byte| {
            if (isSeparator(byte)) continue;
            while (at < name.len and isSeparator(name[at])) at += 1;
            if (at == name.len or std.ascii.toLower(name[at]) != std.ascii.toLower(byte)) break;
            at += 1;
            letters += 1;
        } else return if (letters == 0) null else start;
    }
    return null;
}

fn isSeparator(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '_' or byte == '-';
}

/// **The entries of `items` that `query` leaves, best first**, by their index.
pub fn order(query: []const u8, comptime Item: type, items: []const Item, comptime entryOf: fn (item: *const Item) Entry) Order(Item, entryOf) {
    return .{ .query = trimmed(query), .items = items };
}

/// See `order`.
pub fn Order(comptime Item: type, comptime entryOf: fn (item: *const Item) Entry) type {
    return struct {
        const Self = @This();

        query: []const u8,
        items: []const Item,
        rank: Rank = .name_starts,
        at: usize = 0,

        /// The next entry's index in the list, or null after the last.
        pub fn next(self: *Self) ?usize {
            while (self.rank != .not_found) {
                while (self.at < self.items.len) {
                    const index = self.at;
                    self.at += 1;
                    if (rankOf(self.query, entryOf(&self.items[index])) == self.rank) return index;
                }
                self.rank = @fromBackingInt(@backingInt(self.rank) + 1);
                self.at = 0;
            }
            return null;
        }

        /// How many are left of the whole list, wherever `next` has got to.
        pub fn count(self: *const Self) usize {
            var total: usize = 0;
            for (self.items) |*item| total += @intFromBool(matches(self.query, entryOf(item)));
            return total;
        }
    };
}

/// **A list with headings, searched**: the indices to draw, into `rows`. A
/// heading stays above the entries that are left of its group and goes with the
/// last of them. The group with the best entry comes first, and in a group the
/// best entry; with nothing typed everything stays where it is.
///
/// `list` has `len`, `isHeading(index)`, `isHidden(index)` (never drawn) and
/// `entry(index)`, whose group the headings are.
pub fn grouped(query: []const u8, list: anytype, rows: []u16) []const u16 {
    const wanted = trimmed(query);
    var out: Rows = .{ .buffer = rows };
    const total = @min(list.len, most_grouped);
    if (wanted.len == 0) {
        for (0..total) |index| if (!list.isHidden(index)) out.add(index);
        return out.slice();
    }
    // Each entry is read once: a list can be every entity of a scene, every frame.
    var ranks: [most_grouped]Rank = undefined;
    for (ranks[0..total], 0..) |*rank, index| {
        const choice = !list.isHeading(index) and !list.isHidden(index);
        rank.* = if (choice) rankOf(wanted, list.entry(index)) else .not_found;
    }
    for (found_ranks) |best| {
        var first: usize = 0;
        while (first < total) {
            var end = first + 1;
            while (end < total and !list.isHeading(end)) end += 1;
            defer first = end;
            if (bestOf(ranks[first..end]) != best) continue;
            if (list.isHeading(first)) out.add(first);
            for (found_ranks) |rank| {
                for (ranks[first..end], first..) |of_entry, index| {
                    if (of_entry == rank) out.add(index);
                }
            }
        }
    }
    return out.slice();
}

/// The most entries `grouped` reads: as many as the longest list has (the
/// entities a field can name).
pub const most_grouped: usize = 4096;

fn bestOf(ranks: []const Rank) Rank {
    var best: Rank = .not_found;
    for (ranks) |rank| {
        if (@backingInt(rank) < @backingInt(best)) best = rank;
    }
    return best;
}

const Rows = struct {
    buffer: []u16,
    count: usize = 0,

    fn add(self: *Rows, index: usize) void {
        if (self.count == self.buffer.len) return;
        self.buffer[self.count] = @intCast(index);
        self.count += 1;
    }

    fn slice(self: *const Rows) []const u16 {
        return self.buffer[0..self.count];
    }
};

test {
    _ = @import("list_find_tests.zig");
}
