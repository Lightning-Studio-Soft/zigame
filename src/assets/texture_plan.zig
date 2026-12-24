//! **Which levels of which textures the graphics memory holds** (docs/ASSETS.md
//! → "Streamed textures"): from what each takes, what the screen asks of it and
//! how much room there is, the level each should start at. Numbers in, numbers
//! out: `gpu/texture_stream.zig` fetches and lets go.
//!
//! 1. When every texture fits whole, every texture is whole.
//! 2. Otherwise each has the level the screen asks for, and one nobody asks for
//!    is down to its smallest levels.
//! 3. When even that does not fit, levels go one at a time, first where a pixel
//!    of the screen loses least for the memory it frees.
//! 4. What room is left goes first to the next larger level of what the screen
//!    shows, the one it will ask for soonest before the rest: walking up to a
//!    wall, the level is there when it starts to show.
//! 5. Then what is loaded stays, what was asked for last before the rest:
//!    looking back costs nothing.
//!
//! Core tier, nothing allocated.
const std = @import("std");
const level_file = @import("level_file.zig");

pub const most_levels = level_file.most_levels;

pub const Item = struct {
    /// What it takes with each level as its first, the larger levels included
    /// in none but the first.
    bytes: [most_levels]u32,
    /// Its first level at its smallest: it is never held with fewer.
    last: u8,
    /// The first level it can have at all: a graphics card takes a largest size.
    finest: u8 = 0,
    /// Its first level now, or once what is on its way is there.
    held: u8,
    /// The first level the screen asks for; `last` when nothing does.
    need: u8,
    /// How far the screen is from asking for the level before `need`, in levels:
    /// 0 at the next step, 1 or more not soon.
    next: f32 = 1,
    /// How much of the screen it covers, of 1; 0 when nothing shows it.
    cover: f32 = 0,
    /// Frames since something asked for it.
    idle: u32 = 0,
};

pub const Sum = struct {
    /// What the levels asked for take.
    wanted: u64 = 0,
    /// What the plan takes.
    planned: u64 = 0,
    /// Whether every texture is whole.
    whole: bool = false,

    /// What was asked for and has no room.
    pub fn short(self: Sum) u64 {
        return self.wanted -| self.planned;
    }
};

/// One texture in the order levels are taken away or given back.
pub const Place = struct { key: f32, index: u32 };

/// The first level each of `items` should have, in `first`. `places` is room
/// to sort them in; all three are as long as each other.
pub fn plan(items: []const Item, room: u64, first: []u8, places: []Place) Sum {
    std.debug.assert(first.len == items.len and places.len == items.len);
    var sum = Sum{};
    var whole: u64 = 0;
    for (items) |*item| whole += item.bytes[item.finest];
    for (items, first) |*item, *level| {
        level.* = std.math.clamp(item.need, item.finest, item.last);
        sum.wanted += item.bytes[level.*];
    }
    if (whole <= room) {
        for (items, first) |*item, *level| level.* = item.finest;
        sum.planned = whole;
        sum.whole = true;
        return sum;
    }
    sum.planned = if (sum.wanted > room) shed(items, room, first, places, sum.wanted) else keep(items, room, first, places, lookAhead(items, room, first, places, sum.wanted));
    return sum;
}

/// What is loaded counts as this much nearer to being asked for, so that two
/// alike do not take turns with every step of the camera.
const holds = 0.25;

fn lookAhead(items: []const Item, room: u64, first: []u8, places: []Place, wanted: u64) u64 {
    var total = wanted;
    var count: usize = 0;
    for (items, first, 0..) |*item, level, index| {
        if (item.next >= 1 or level <= item.finest) continue;
        places[count] = .{ .key = item.next - @as(f32, if (item.held < level) holds else 0), .index = @intCast(index) };
        count += 1;
    }
    order(places[0..count]);
    for (places[0..count]) |place| {
        const item = &items[place.index];
        const level = &first[place.index];
        const more = item.bytes[level.* - 1] - item.bytes[level.*];
        if (total + more > room) continue;
        total += more;
        level.* -= 1;
    }
    return total;
}

/// The smallest key first, those alike as they came.
fn order(places: []Place) void {
    std.mem.sortUnstable(Place, places, {}, struct {
        fn sooner(_: void, left: Place, right: Place) bool {
            return if (left.key == right.key) left.index < right.index else left.key < right.key;
        }
    }.sooner);
}

/// How much a pixel of the screen loses when `item` starts a level after
/// `level`, for each byte that frees: four times as much for each level that
/// is gone already. What is loaded counts double, so that two alike do not
/// change places with every step of the camera.
fn loss(item: *const Item, level: u8) f32 {
    const freed: f32 = @floatFromInt(item.bytes[level] - item.bytes[level + 1]);
    const gone: f32 = @floatFromInt(level -| item.need);
    const seen = @max(item.cover, 1e-6) * @exp2(2 * gone);
    return seen * @as(f32, if (item.held <= level) 2 else 1) / @max(freed, 1);
}

fn shed(items: []const Item, room: u64, first: []u8, places: []Place, wanted: u64) u64 {
    var total = wanted;
    var count: usize = 0;
    for (items, first, 0..) |*item, level, index| {
        if (level >= item.last) continue;
        places[count] = .{ .key = loss(item, level), .index = @intCast(index) };
        count += 1;
    }
    const heap = places[0..count];
    var start = count / 2;
    while (start > 0) {
        start -= 1;
        sink(heap, start);
    }
    while (total > room and count > 0) {
        const top = &places[0];
        const item = &items[top.index];
        const level = &first[top.index];
        total -= item.bytes[level.*] - item.bytes[level.* + 1];
        level.* += 1;
        if (level.* < item.last) {
            top.key = loss(item, level.*);
        } else {
            count -= 1;
            places[0] = places[count];
        }
        if (count > 0) sink(places[0..count], 0);
    }
    return total;
}

/// Move the entry at `from` down a heap whose smallest key is on top.
fn sink(heap: []Place, from: usize) void {
    var at = from;
    while (true) {
        var least = at;
        for ([2]usize{ at * 2 + 1, at * 2 + 2 }) |child| {
            if (child < heap.len and heap[child].key < heap[least].key) least = child;
        }
        if (least == at) return;
        std.mem.swap(Place, &heap[at], &heap[least]);
        at = least;
    }
}

fn keep(items: []const Item, room: u64, first: []u8, places: []Place, wanted: u64) u64 {
    var total = wanted;
    var count: usize = 0;
    for (items, first, 0..) |*item, level, index| {
        if (item.held >= level) continue;
        places[count] = .{ .key = @floatFromInt(item.idle), .index = @intCast(index) };
        count += 1;
    }
    order(places[0..count]);
    for (places[0..count]) |place| {
        const item = &items[place.index];
        const level = &first[place.index];
        const base = total - item.bytes[level.*];
        // As much of it as fits.
        for (item.held..level.*) |held| {
            if (base + item.bytes[held] > room) continue;
            total = base + item.bytes[held];
            level.* = @intCast(held);
            break;
        }
    }
    return total;
}

/// How soon to load `item` from level `to` on: what is blurred first, by what
/// the screen gains for each byte, then what it will ask for next, the soonest
/// first, and only after all of that what nobody asked for.
pub fn urgency(item: *const Item, to: u8) f32 {
    std.debug.assert(to < item.held);
    const bytes: f32 = @floatFromInt(item.bytes[to] - item.bytes[item.held]);
    const missing: f32 = @floatFromInt(item.held - to);
    // A megabyte is the unit: for each byte it would be lost beside the 1.
    const gain = @max(item.cover, 1e-6) * @exp2(2 * missing) / @max(bytes / (1 << 20), 1e-6);
    if (blurred(item)) return 1 + gain;
    if (item.next < 1) return 1 - item.next / 2;
    return gain / (2 + 2 * gain);
}

/// Whether the screen asks for more of it than there is, or will be once what
/// is on its way has come.
pub fn blurred(item: *const Item) bool {
    return @max(item.need, item.finest) < item.held;
}

test {
    _ = @import("texture_plan_tests.zig");
}
