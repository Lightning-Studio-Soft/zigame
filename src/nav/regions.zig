//! Floors split into regions that polygons can be drawn round: no region lies
//! over itself, none mixes two kinds of ground, and a narrow place such as a
//! doorway is where one ends and the next begins (docs/NAVIGATION.md → "How the
//! ground is found", step 3).
//!
//! It is the watershed of the distance to the nearest wall, flooded from the
//! middle of every open place outwards. Two basins that meet become one when the
//! narrowing between them is slight.
const std = @import("std");
const voxels = @import("voxels.zig");
const open_field = @import("open_field.zig");

const Allocator = std.mem.Allocator;
const OpenField = open_field.OpenField;
const none = open_field.none;

/// A region smaller than this many cells joins the neighbour it shares the most edge with.
const small_region: u32 = 60;
/// An island smaller than this many cells is a speck, not a place to stand.
const speck: u32 = 4;

pub const Regions = struct {
    /// The region of each span, from 1; 0 for a span in none.
    labels: []u32,
    count: u32,
    /// How far each span is from the edge of its kind of ground, in half cells.
    far: []const u16 = &.{},
    /// True when the tile has more than one kind of ground.
    mixed: bool = false,
};

pub fn split(arena: Allocator, field: *const OpenField) Allocator.Error!Regions {
    var flood: Flood = try .init(arena, field);
    const far = try distances(arena, field, .same);
    try flood.run(far);
    try flood.joinSmall();
    var regions = try flood.compact();
    regions.far = far;
    return regions;
}

/// Where a kind of ground ends.
pub const Edge = enum {
    /// Where another kind begins too.
    same,
    /// Only where there is nothing to stand on.
    any,
};

/// The span one step to `direction` that is the same kind of ground, or `none`.
fn sameGround(field: *const OpenField, span: u32, direction: u2) u32 {
    return onGround(field, span, direction, .same);
}

fn onGround(field: *const OpenField, span: u32, direction: u2, comptime edge: Edge) u32 {
    const next = field.openLink(span, direction);
    if (next == none or (edge == .same and field.spans[next].top.area != field.spans[span].top.area)) return none;
    return next;
}

/// How far each open span is from the edge of its ground, in half cells (2 a
/// step across a side, 3 across a corner).
pub fn distances(arena: Allocator, field: *const OpenField, comptime edge: Edge) Allocator.Error![]u16 {
    const result = try arena.alloc(u16, field.spans.len);
    for (result, 0..) |*distance, index| {
        const span: u32 = @intCast(index);
        distance.* = 0;
        if (!field.open[span]) continue;
        distance.* = std.math.maxInt(u16) / 2;
        for (0..4) |side| {
            if (onGround(field, span, @intCast(side), edge) == none) distance.* = 1;
        }
    }
    for (0..result.len) |index| relax(field, result, @intCast(index), 0, 3, 3, 2, edge);
    var index = result.len;
    while (index > 0) {
        index -= 1;
        relax(field, result, @intCast(index), 2, 1, 1, 0, edge);
    }
    return result;
}

/// Shorten a span's distance by way of two sides, and the corner past each.
fn relax(field: *const OpenField, result: []u16, span: u32, first: u2, first_turn: u2, second: u2, second_turn: u2, comptime edge: Edge) void {
    if (!field.open[span]) return;
    var best = result[span];
    inline for (.{ .{ first, first_turn }, .{ second, second_turn } }) |way| {
        const beside = onGround(field, span, way[0], edge);
        if (beside != none) {
            best = @min(best, result[beside] + 2);
            const corner = onGround(field, beside, way[1], edge);
            if (corner != none) best = @min(best, result[corner] + 3);
        }
    }
    result[span] = best;
}

/// One basin while it grows.
const Basin = struct {
    /// Itself, or the basin it was joined to.
    parent: u32,
    peak: u16,
    size: u32 = 0,
    /// Its spans in columns that have more than one floor, as a list.
    first: u32 = none,
    last: u32 = none,
    stacked: u32 = 0,
};

const Flood = struct {
    arena: Allocator,
    field: *const OpenField,
    labels: []u32,
    basins: std.ArrayList(Basin) = .empty,
    /// The next span of the same basin's `first` list.
    next: []u32,

    fn init(arena: Allocator, field: *const OpenField) Allocator.Error!Flood {
        const labels = try arena.alloc(u32, field.spans.len);
        @memset(labels, 0);
        const next = try arena.alloc(u32, field.spans.len);
        @memset(next, none);
        var flood: Flood = .{ .arena = arena, .field = field, .labels = labels, .next = next };
        // Basin 0 is "none", so a label of 0 needs no other test.
        try flood.basins.append(arena, .{ .parent = 0, .peak = 0 });
        return flood;
    }

    fn root(self: *Flood, label: u32) u32 {
        var at = label;
        while (self.basins.items[at].parent != at) {
            const parent = self.basins.items[at].parent;
            self.basins.items[at].parent = self.basins.items[parent].parent;
            at = self.basins.items[at].parent;
        }
        return at;
    }

    fn isOwn(self: *const Flood, span: u32) bool {
        const cell = self.field.cellOf(span);
        return self.field.grid.isOwn(cell[0], cell[1]);
    }

    /// The spans that share a column with `span`, itself included.
    fn columnOf(self: *const Flood, span: u32) [2]u32 {
        const column = self.field.spans[span].column;
        return .{ self.field.starts[column], self.field.starts[column + 1] };
    }

    /// True when `basin` already has another floor of the span's column, or of
    /// one beside it that is not the same ground: the end of a ramp and the
    /// open floor under it. An outline round both would run along itself. Where
    /// a floor begins under another its first cells are closed, so such a
    /// column always has two of them.
    fn liesOver(self: *Flood, span: u32, basin: u32) bool {
        const range = self.columnOf(span);
        if (range[1] - range[0] < 2) return false;
        for (range[0]..range[1]) |other| {
            if (other != span and self.isIn(@intCast(other), basin)) return true;
        }
        const field = self.field;
        for (0..4) |side| {
            const first: u2 = @intCast(side);
            const turned = first +% 1;
            const column = open_field.columnBeside(&field.grid, field.spans[span].column, first, 1) orelse continue;
            const joined = field.links[span][first];
            for (field.starts[column]..field.starts[column + 1]) |other| {
                if (other != joined and self.isIn(@intCast(other), basin)) return true;
            }
            const corner = open_field.columnBeside(&field.grid, column, turned, 1) orelse continue;
            const aside = field.links[span][turned];
            const one = if (joined != none) field.links[joined][turned] else none;
            const two = if (aside != none) field.links[aside][first] else none;
            for (field.starts[corner]..field.starts[corner + 1]) |other| {
                if (other != one and other != two and self.isIn(@intCast(other), basin)) return true;
            }
        }
        return false;
    }

    fn isIn(self: *Flood, span: u32, basin: u32) bool {
        return self.labels[span] != 0 and self.root(self.labels[span]) == basin;
    }

    fn overlap(self: *Flood, left: u32, right: u32) bool {
        const shorter = if (self.basins.items[left].stacked <= self.basins.items[right].stacked) left else right;
        const longer = if (shorter == left) right else left;
        var span = self.basins.items[shorter].first;
        while (span != none) : (span = self.next[span]) {
            if (self.liesOver(span, longer)) return true;
        }
        return false;
    }

    fn add(self: *Flood, span: u32, basin: u32) void {
        self.labels[span] = basin;
        const entry = &self.basins.items[basin];
        entry.size += 1;
        const range = self.columnOf(span);
        if (range[1] - range[0] < 2) return;
        if (entry.last == none) entry.first = span else self.next[entry.last] = span;
        entry.last = span;
        entry.stacked += 1;
    }

    /// Make one basin of two; the older one keeps its number.
    fn join(self: *Flood, left: u32, right: u32) u32 {
        const kept = @min(left, right);
        const gone = @max(left, right);
        const source = self.basins.items[gone];
        const target = &self.basins.items[kept];
        self.basins.items[gone].parent = kept;
        target.peak = @max(target.peak, source.peak);
        target.size += source.size;
        target.stacked += source.stacked;
        if (source.first != none) {
            if (target.last == none) target.first = source.first else self.next[target.last] = source.first;
            target.last = source.last;
        }
        return kept;
    }

    /// The basins round a span, each once.
    fn beside(self: *Flood, span: u32, found: *[4]u32) []u32 {
        var count: usize = 0;
        for (0..4) |side| {
            const next = sameGround(self.field, span, @intCast(side));
            if (next == none or self.labels[next] == 0) continue;
            const basin = self.root(self.labels[next]);
            if (std.mem.indexOfScalar(u32, found[0..count], basin) != null) continue;
            found[count] = basin;
            count += 1;
        }
        return found[0..count];
    }

    /// Give every span of the tile's own cells to a basin, the farthest from a wall first.
    fn run(self: *Flood, far: []const u16) Allocator.Error!void {
        for (try self.inOrder(far)) |span| {
            var storage: [4]u32 = undefined;
            const around = self.beside(span, &storage);
            var best: u32 = 0;
            for (around) |basin| {
                if (self.liesOver(span, basin)) continue;
                const peak = self.basins.items[basin].peak;
                if (best == 0 or peak > self.basins.items[best].peak or
                    (peak == self.basins.items[best].peak and basin < best)) best = basin;
            }
            if (best == 0) {
                best = @intCast(self.basins.items.len);
                try self.basins.append(self.arena, .{ .parent = best, .peak = far[span] });
            }
            self.add(span, best);
            for (around) |basin| {
                const other = self.root(basin);
                best = self.root(best);
                if (other == best) continue;
                const lower = @min(self.basins.items[other].peak, self.basins.items[best].peak);
                if (lower - far[span] > @max(4, lower / 4)) continue;
                if (!self.overlap(other, best)) best = self.join(other, best);
            }
        }
    }

    /// The tile's own open spans, the farthest from a wall first, then as they lie.
    fn inOrder(self: *Flood, far: []const u16) Allocator.Error![]u32 {
        var highest: u16 = 0;
        for (far) |distance| highest = @max(highest, distance);
        const starts = try self.arena.alloc(u32, @as(usize, highest) + 2);
        @memset(starts, 0);
        for (far, 0..) |distance, span| {
            if (distance != 0 and self.isOwn(@intCast(span))) starts[highest - distance + 1] += 1;
        }
        for (1..starts.len) |index| starts[index] += starts[index - 1];
        const order = try self.arena.alloc(u32, starts[starts.len - 1]);
        for (far, 0..) |distance, span| {
            if (distance == 0 or !self.isOwn(@intCast(span))) continue;
            const slot = &starts[highest - distance];
            order[slot.*] = @intCast(span);
            slot.* += 1;
        }
        return order;
    }

    /// Join the small regions to a neighbour, whatever lies between.
    fn joinSmall(self: *Flood) Allocator.Error!void {
        const Pair = struct {
            small: u32,
            other: u32,

            fn before(_: void, left: @This(), right: @This()) bool {
                return if (left.small != right.small) left.small < right.small else left.other < right.other;
            }
        };
        var pairs: std.ArrayList(Pair) = .empty;
        for (self.labels, 0..) |label, index| {
            if (label == 0) continue;
            const basin = self.root(label);
            if (self.basins.items[basin].size >= small_region) continue;
            for (0..4) |side| {
                const next = sameGround(self.field, @intCast(index), @intCast(side));
                if (next == none or self.labels[next] == 0) continue;
                const other = self.root(self.labels[next]);
                if (other != basin) try pairs.append(self.arena, .{ .small = basin, .other = other });
            }
        }
        std.sort.pdq(Pair, pairs.items, {}, Pair.before);
        var at: usize = 0;
        while (at < pairs.items.len) {
            const small = pairs.items[at].small;
            var best: u32 = 0;
            var longest: usize = 0;
            while (at < pairs.items.len and pairs.items[at].small == small) {
                const other = pairs.items[at].other;
                const start = at;
                while (at < pairs.items.len and pairs.items[at].small == small and pairs.items[at].other == other) at += 1;
                if (at - start <= longest) continue;
                const left = self.root(small);
                const right = self.root(other);
                if (left == right or self.overlap(left, right)) continue;
                longest = at - start;
                best = other;
            }
            if (best == 0) continue;
            const left = self.root(small);
            const right = self.root(best);
            if (left != right) _ = self.join(left, right);
        }
    }

    /// True for an island too small to stand on that ends inside the tile.
    fn isSpeck(self: *Flood, basin: u32, touches: []const bool) bool {
        return self.basins.items[basin].size < speck and !touches[basin];
    }

    /// Number the regions that are left from 1, in the order they are met.
    fn compact(self: *Flood) Allocator.Error!Regions {
        const touches = try self.arena.alloc(bool, self.basins.items.len);
        @memset(touches, false);
        for (self.labels, 0..) |label, index| {
            if (label == 0) continue;
            for (0..4) |side| {
                const next = self.field.openLink(@intCast(index), @intCast(side));
                if (next == none) continue;
                if (self.labels[next] == 0 or self.root(self.labels[next]) != self.root(label)) touches[self.root(label)] = true;
            }
        }
        const numbers = try self.arena.alloc(u32, self.basins.items.len);
        @memset(numbers, 0);
        var count: u32 = 0;
        var area: u8 = 0;
        var mixed = false;
        for (self.labels, self.field.spans) |*label, *span| {
            if (label.* == 0) continue;
            const basin = self.root(label.*);
            if (self.isSpeck(basin, touches)) {
                label.* = 0;
                continue;
            }
            if (numbers[basin] == 0) {
                count += 1;
                numbers[basin] = count;
            }
            label.* = numbers[basin];
            if (area == 0) area = span.top.area;
            mixed = mixed or span.top.area != area;
        }
        return .{ .labels = self.labels, .count = count, .mixed = mixed };
    }
};
