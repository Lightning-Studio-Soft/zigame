//! **A tree of boxes a ray can be walked through** (docs/RENDERING.md → "The
//! scene rays are traced through"): built here on the CPU, walked on the GPU
//! by `shaders/trace_scene.wgsl` and here by `walk`, its twin for tests and for
//! what the CPU asks itself.
//!
//! - Four boxes to a node, each side one byte on a grid of the node's own, so a
//!   node is 64 bytes: four loads on the GPU. A box is only ever rounded
//!   outward, so nothing inside is missed.
//! - Split by the surface-area heuristic over a few bins (Wald 2007), then two
//!   levels of the binary tree folded into one (Wald, Benthin and Boulos 2008).
//! - One tree is made for a mesh's triangles, one for the instances of a scene:
//!   the builder sees boxes, never what is in them.
//!
//! Core tier: no GPU. Deterministic: the same boxes give the same tree.
const std = @import("std");
const math = @import("../math/vec.zig");
const culling = @import("culling.zig");

const Allocator = std.mem.Allocator;
const Vec = math.Vec;

/// Boxes in one node.
pub const width = 4;

/// A child that isn't there. Its box is inside out, so no ray enters it.
pub const no_child: u32 = 0xffff_ffff;
/// Set in a child that is a leaf: `leaf_bit | (count - 1) << 28 | first`.
pub const leaf_bit: u32 = 0x8000_0000;
const count_shift = 28;
const first_mask: u32 = (1 << count_shift) - 1;
/// The most things one leaf can hold (three bits of the child).
pub const most_in_leaf: u32 = 8;
/// The most things one tree can hold.
pub const most_items: usize = first_mask;

/// Room for a walk's open nodes, on the CPU and in the shader (`trace_stack`).
/// `Tree.stack` says what a tree needs; a walk through a scene needs its
/// instances' tree and the deepest mesh's together.
pub const stack_size: u32 = 64;

/// An axis-aligned box (shared with culling).
pub const Box = culling.Box;

/// Whether every side of `box` is a number and none is inside out.
pub fn isWhole(box: Box) bool {
    for (box.min, box.max) |low, high| {
        if (!std.math.isFinite(low) or !std.math.isFinite(high) or low > high) return false;
    }
    return true;
}

/// The box around both.
pub fn joined(left: Box, right: Box) Box {
    var both = left;
    for (&both.min, &both.max, right.min, right.max) |*low, *high, other_low, other_high| {
        low.* = @min(low.*, other_low);
        high.* = @max(high.*, other_high);
    }
    return both;
}

/// One node: four children, their boxes and where each leads. 64 bytes, read by
/// the shader as four `vec4<u32>`.
pub const Node = extern struct {
    /// The corner the boxes are measured from.
    origin: [3]f32,
    /// The grid's step along each axis, as the exponent bits of an `f32`: x in
    /// the low byte, then y, then z. The top byte is how many children there are.
    steps: u32,
    lo_x: [width]u8,
    hi_x: [width]u8,
    lo_y: [width]u8,
    hi_y: [width]u8,
    lo_z: [width]u8,
    hi_z: [width]u8,
    spare: [2]u32 = .{ 0, 0 },
    children: [width]u32,

    /// The grid's step along `axis`.
    pub fn step(self: *const Node, axis: u2) f32 {
        return @bitCast(((self.steps >> (8 * @as(u5, axis))) & 0xff) << 23);
    }

    /// How many children the node has.
    pub fn count(self: *const Node) u32 {
        return self.steps >> 24;
    }

    /// The box of child `slot`, as a ray meets it.
    pub fn childBox(self: *const Node, slot: usize) Box {
        const lows = [3]u8{ self.lo_x[slot], self.lo_y[slot], self.lo_z[slot] };
        const highs = [3]u8{ self.hi_x[slot], self.hi_y[slot], self.hi_z[slot] };
        var box: Box = undefined;
        for (&box.min, &box.max, lows, highs, self.origin, 0..) |*low, *high, low_steps, high_steps, base, axis| {
            const unit = self.step(@intCast(axis));
            low.* = base + @as(f32, @floatFromInt(low_steps)) * unit;
            high.* = base + @as(f32, @floatFromInt(high_steps)) * unit;
        }
        return box;
    }
};

comptime {
    std.debug.assert(@sizeOf(Node) == 64);
}

/// What a child that is a leaf holds: `count` things from `first` on, in the
/// tree's own order.
pub const Leaf = struct {
    first: u32,
    count: u32,

    /// The leaf `child` names, or null when it leads to another node.
    pub fn of(child: u32) ?Leaf {
        if (child == no_child or child & leaf_bit == 0) return null;
        return .{ .first = child & first_mask, .count = ((child >> count_shift) & (most_in_leaf - 1)) + 1 };
    }

    fn encode(self: Leaf) u32 {
        std.debug.assert(self.count >= 1 and self.count <= most_in_leaf and self.first <= first_mask);
        return leaf_bit | (self.count - 1) << count_shift | self.first;
    }
};

pub const Options = struct {
    /// The most things a leaf holds: 1 for instances, a few for triangles.
    leaf: u32 = 4,
    /// Split in halves instead of by cost: a worse tree, never a deep one.
    balanced: bool = false,
};

/// A finished tree. `nodes[0]` is its root, also when nothing is in it.
pub const Tree = struct {
    nodes: []Node,
    /// Which of the builder's boxes each leaf slot holds: a box that wasn't
    /// valid is in no leaf, so this can be shorter than what was given.
    order: []u32,
    bounds: Box,
    /// The most nodes a walk can have waiting at once (`stack_size`).
    stack: u32,

    pub fn deinit(self: *Tree, allocator: Allocator) void {
        allocator.free(self.nodes);
        allocator.free(self.order);
        self.* = undefined;
    }
};

/// Put `tree` around `boxes`: the ones it was built over, moved since. Every node
/// becomes as large as what it holds, and what that comes to together is the
/// answer: it grows as things move among each other, and a tree built anew is then
/// the better one. Null, and nothing done, when these can't be the same boxes.
pub fn stretch(allocator: Allocator, tree: *Tree, boxes: []const Box) Allocator.Error!?f32 {
    if (tree.order.len != boxes.len or boxes.len == 0) return null;
    for (boxes) |box| if (!isWhole(box)) return null;
    const nothing: Binary = .{ .lo = empty_lo, .hi = empty_hi, .first = 0, .count = 0, .depth = 0 };
    const around = try allocator.alloc(Binary, tree.nodes.len);
    defer allocator.free(around);
    var together: f32 = 0;
    // Every node comes after the one above it.
    var index = tree.nodes.len;
    while (index > 0) {
        index -= 1;
        const children = tree.nodes[index].children;
        const count = tree.nodes[index].count();
        var held: [width]Binary = @splat(nothing);
        var whole = nothing;
        for (held[0..count], children[0..count]) |*inner, child| {
            if (Leaf.of(child)) |leaf| {
                for (tree.order[leaf.first..][0..leaf.count]) |number| {
                    const box = &boxes[number];
                    inner.lo = @min(inner.lo, Vec{ box.min[0], box.min[1], box.min[2], 0 });
                    inner.hi = @max(inner.hi, Vec{ box.max[0], box.max[1], box.max[2], 0 });
                }
            } else inner.* = around[child];
            whole.lo = @min(whole.lo, inner.lo);
            whole.hi = @max(whole.hi, inner.hi);
        }
        tree.nodes[index] = pack(held[0..count], children[0..count]);
        around[index] = whole;
        together += whole.area();
    }
    tree.bounds = .{ .min = .{ around[0].lo[0], around[0].lo[1], around[0].lo[2] }, .max = .{ around[0].hi[0], around[0].hi[1], around[0].hi[2] } };
    return together;
}

/// One box while the tree is built. Its number rides in `lo`'s last lane, so a
/// box is one move of 32 bytes.
const Item = struct {
    lo: Vec,
    hi: Vec,

    fn number(self: *const Item) u32 {
        return @bitCast(self.lo[3]);
    }
};

/// A node of the binary tree the wide one is folded from.
const Binary = struct {
    lo: Vec,
    hi: Vec,
    first: u32,
    count: u32,
    /// The left child, the right one after it; 0 (the root) in a leaf.
    left: u32 = 0,
    depth: u32,

    fn area(self: *const Binary) f32 {
        return halfArea(self.lo, self.hi);
    }
};

const bins = 16;
/// Past this depth the builder splits in halves, whatever the cost says: boxes
/// placed to make a deep tree (each half the size of the last) can't.
const deepest_by_cost = 40;

/// The bounds nothing has been added to yet.
const empty_lo: Vec = @splat(std.math.floatMax(f32));
const empty_hi: Vec = @splat(-std.math.floatMax(f32));

/// Half the surface of a box, 0 for one nothing was added to.
fn halfArea(lo: Vec, hi: Vec) f32 {
    const size = hi - lo;
    if (size[0] < 0) return 0;
    return size[0] * size[1] + size[1] * size[2] + size[2] * size[0];
}

const Bin = struct {
    lo: Vec = empty_lo,
    hi: Vec = empty_hi,
    count: u32 = 0,

    fn add(self: *Bin, other: Bin) void {
        self.lo = @min(self.lo, other.lo);
        self.hi = @max(self.hi, other.hi);
        self.count += other.count;
    }
};

/// Where a node is cut: things whose bin along `axis` is under `bin` go left.
const Cut = struct {
    axis: u2,
    bin: u32,
    cost: f32,
};

/// A tree over `boxes`. A box that isn't finite or is inside out is left out.
pub fn build(allocator: Allocator, boxes: []const Box, options: Options) Allocator.Error!Tree {
    std.debug.assert(boxes.len <= most_items);
    const leaf_size = std.math.clamp(options.leaf, 1, most_in_leaf);

    const items = try allocator.alloc(Item, boxes.len);
    defer allocator.free(items);
    var total: u32 = 0;
    for (boxes, 0..) |box, number| {
        if (!isWhole(box)) continue;
        items[total] = .{
            .lo = .{ box.min[0], box.min[1], box.min[2], @bitCast(@as(u32, @intCast(number))) },
            .hi = .{ box.max[0], box.max[1], box.max[2], 0 },
        };
        total += 1;
    }
    if (total == 0) return emptyTree(allocator);

    const binary = try allocator.alloc(Binary, 2 * @as(usize, total) - 1);
    defer allocator.free(binary);
    try split(allocator, items[0..total], binary, leaf_size, options.balanced);

    const order = try allocator.alloc(u32, total);
    errdefer allocator.free(order);
    for (order, items[0..total]) |*slot, *item| slot.* = item.number();

    const nodes = try fold(allocator, binary, options.balanced);
    errdefer allocator.free(nodes);
    return .{
        .nodes = nodes,
        .order = order,
        .bounds = .{ .min = .{ binary[0].lo[0], binary[0].lo[1], binary[0].lo[2] }, .max = .{ binary[0].hi[0], binary[0].hi[1], binary[0].hi[2] } },
        .stack = try stackNeed(allocator, nodes),
    };
}

fn emptyTree(allocator: Allocator) Allocator.Error!Tree {
    const nodes = try allocator.alloc(Node, 1);
    errdefer allocator.free(nodes);
    nodes[0] = pack(&.{}, &.{});
    return .{ .nodes = nodes, .order = try allocator.alloc(u32, 0), .bounds = .{ .min = .{ 0, 0, 0 }, .max = .{ 0, 0, 0 } }, .stack = 0 };
}

/// Fill `binary` from its root down, moving `items` so that every node holds a
/// run of them.
fn split(allocator: Allocator, items: []Item, binary: []Binary, leaf_size: u32, balanced: bool) Allocator.Error!void {
    binary[0] = boundsOf(items, 0, @intCast(items.len), 0);
    var used: u32 = 1;
    var waiting: std.ArrayList(u32) = .empty;
    defer waiting.deinit(allocator);
    try waiting.append(allocator, 0);
    while (waiting.pop()) |index| {
        const node = &binary[index];
        if (node.count <= 1) continue;
        const run = items[node.first..][0..node.count];
        const by_cost = !balanced and node.depth < deepest_by_cost;
        const left_count = if (by_cost) cutByCost(node, run, leaf_size) else cutInHalf(run, leaf_size);
        const left = left_count orelse continue;
        node.left = used;
        binary[used] = boundsOf(items, node.first, left, node.depth + 1);
        binary[used + 1] = boundsOf(items, node.first + left, node.count - left, node.depth + 1);
        try waiting.append(allocator, used + 1);
        try waiting.append(allocator, used);
        used += 2;
    }
}

fn boundsOf(items: []const Item, first: u32, count: u32, depth: u32) Binary {
    var lo = empty_lo;
    var hi = empty_hi;
    for (items[first..][0..count]) |item| {
        lo = @min(lo, item.lo);
        hi = @max(hi, item.hi);
    }
    return .{ .lo = lo, .hi = hi, .first = first, .count = count, .depth = depth };
}

/// Twice the middle of a box, its last lane 0.
inline fn middle(item: *const Item) Vec {
    const both = item.lo + item.hi;
    return .{ both[0], both[1], both[2], 0 };
}

/// Move `run` so that its first part goes left, and say how many that is. Null
/// when it is better (or only possible) as a leaf.
fn cutByCost(node: *const Binary, run: []Item, leaf_size: u32) ?u32 {
    var lo = empty_lo;
    var hi = empty_hi;
    for (run) |*item| {
        const centre = middle(item);
        lo = @min(lo, centre);
        hi = @max(hi, centre);
    }
    const size = hi - lo;
    // Everything in one spot: no cut tells them apart, so halves of the list.
    if (!(@max(size[0], size[1], size[2]) > 0)) return cutInHalf(run, leaf_size);

    // Room under `bins`, so the furthest one lands in the last bin.
    var scale: Vec = @splat(0);
    inline for (0..3) |axis| {
        if (size[axis] > 0) scale[axis] = @min(@as(f32, bins) * 0.9999 / size[axis], std.math.floatMax(f32));
    }
    var table: [3][bins]Bin = @splat(@splat(.{}));
    for (run) |*item| {
        const place = binOf(middle(item), lo, scale);
        const one: Bin = .{ .lo = item.lo, .hi = item.hi, .count = 1 };
        inline for (0..3) |axis| table[axis][place[axis]].add(one);
    }

    var best: ?Cut = null;
    inline for (0..3) |axis| {
        if (size[axis] > 0) {
            if (cheapest(&table[axis], axis)) |cut| {
                if (best == null or cut.cost < best.?.cost) best = cut;
            }
        }
    }
    const cut = best orelse return cutInHalf(run, leaf_size);
    // One step down costs about what testing one thing does.
    const area = @max(node.area(), std.math.floatMin(f32));
    const as_leaf: f32 = @floatFromInt(run.len);
    if (run.len <= leaf_size and as_leaf <= 1.0 + cut.cost / area) return null;

    var left: u32 = 0;
    var right: u32 = @intCast(run.len);
    while (left < right) {
        if (binOf(middle(&run[left]), lo, scale)[cut.axis] < cut.bin) {
            left += 1;
        } else {
            right -= 1;
            std.mem.swap(Item, &run[left], &run[right]);
        }
    }
    std.debug.assert(left > 0 and left < run.len);
    return left;
}

/// Which bin a middle falls in along each axis.
inline fn binOf(centre: Vec, lo: Vec, scale: Vec) [4]u32 {
    const place = @min((centre - lo) * scale, @as(Vec, @splat(bins - 1)));
    // A lane of an axis without size is 0 * 0; the last lane too.
    const whole: @Vector(4, i32) = @intFromFloat(@max(place, @as(Vec, @splat(0))));
    return @bitCast(whole);
}

/// The cheapest cut between two bins of one axis, null when all is in one bin.
fn cheapest(table: *const [bins]Bin, axis: u2) ?Cut {
    var right_cost: [bins]f32 = undefined;
    var right: Bin = .{};
    var place: usize = bins;
    while (place > 1) {
        place -= 1;
        right.add(table[place]);
        right_cost[place] = halfArea(right.lo, right.hi) * @as(f32, @floatFromInt(right.count));
    }
    const total = right.count + table[0].count;
    var best: ?Cut = null;
    var left: Bin = .{};
    for (1..bins) |bin| {
        left.add(table[bin - 1]);
        if (left.count == 0 or left.count == total) continue;
        const cost = halfArea(left.lo, left.hi) * @as(f32, @floatFromInt(left.count)) + right_cost[bin];
        if (best == null or cost < best.?.cost) best = .{ .axis = axis, .bin = @intCast(bin), .cost = cost };
    }
    return best;
}

/// Halves of `run`, along its longest side.
fn cutInHalf(run: []Item, leaf_size: u32) ?u32 {
    if (run.len <= leaf_size) return null;
    var lo = empty_lo;
    var hi = empty_hi;
    for (run) |*item| {
        lo = @min(lo, middle(item));
        hi = @max(hi, middle(item));
    }
    const size = hi - lo;
    const axis: usize = if (size[0] >= size[1] and size[0] >= size[2]) 0 else if (size[1] >= size[2]) 1 else 2;
    std.mem.sortUnstable(Item, run, axis, struct {
        fn before(along: usize, left: Item, right: Item) bool {
            const left_middle = @as([4]f32, middle(&left))[along];
            const right_middle = @as([4]f32, middle(&right))[along];
            // The number breaks a tie, so equal boxes always sort alike.
            return if (left_middle == right_middle) left.number() < right.number() else left_middle < right_middle;
        }
    }.before);
    return @intCast(run.len / 2);
}

/// The wide tree of a binary one: a node takes its two children's children,
/// the largest first, until it has four. Largest is the widest, or the fullest
/// for a balanced tree, which keeps it as shallow as it can be.
fn fold(allocator: Allocator, binary: []const Binary, balanced: bool) Allocator.Error![]Node {
    var nodes: std.ArrayList(Node) = .empty;
    errdefer nodes.deinit(allocator);
    const Waiting = struct { from: u32, to: u32 };
    var waiting: std.ArrayList(Waiting) = .empty;
    defer waiting.deinit(allocator);
    try nodes.append(allocator, undefined);
    try waiting.append(allocator, .{ .from = 0, .to = 0 });
    while (waiting.pop()) |next| {
        var slots: [width]u32 = undefined;
        slots[0] = next.from;
        var used: usize = 1;
        while (used < width) {
            var largest: ?usize = null;
            var most: f32 = -1;
            for (slots[0..used], 0..) |slot, place| {
                if (binary[slot].left == 0) continue;
                const size: f32 = if (balanced) @floatFromInt(binary[slot].count) else binary[slot].area();
                if (size <= most) continue;
                most = size;
                largest = place;
            }
            const place = largest orelse break;
            const left = binary[slots[place]].left;
            slots[place] = left;
            slots[used] = left + 1;
            used += 1;
        }
        var boxes: [width]Binary = undefined;
        var children: [width]u32 = undefined;
        // The nodes below one node sit beside each other.
        for (slots[0..used], boxes[0..used], children[0..used]) |slot, *box, *child| {
            box.* = binary[slot];
            if (box.left == 0) {
                child.* = Leaf.encode(.{ .first = box.first, .count = box.count });
                continue;
            }
            child.* = @intCast(nodes.items.len);
            try nodes.append(allocator, undefined);
        }
        var place = used;
        while (place > 0) {
            place -= 1;
            if (children[place] & leaf_bit == 0) try waiting.append(allocator, .{ .from = slots[place], .to = children[place] });
        }
        nodes.items[next.to] = pack(boxes[0..used], children[0..used]);
    }
    return nodes.toOwnedSlice(allocator);
}

/// Round `boxes` outward onto a grid of 255 steps an axis.
fn pack(boxes: []const Binary, children: []const u32) Node {
    var node: Node = .{
        .origin = .{ 0, 0, 0 },
        .steps = 0,
        .lo_x = @splat(255),
        .hi_x = @splat(0),
        .lo_y = @splat(255),
        .hi_y = @splat(0),
        .lo_z = @splat(255),
        .hi_z = @splat(0),
        .children = @splat(no_child),
    };
    var lo = empty_lo;
    var hi = empty_hi;
    for (boxes) |box| {
        lo = @min(lo, box.lo);
        hi = @max(hi, box.hi);
    }
    if (boxes.len == 0) {
        // Step 1 of an exponent of 1: a box of no size at the origin.
        node.steps = 0x00010101;
        return node;
    }
    const lows = [3]*[width]u8{ &node.lo_x, &node.lo_y, &node.lo_z };
    const highs = [3]*[width]u8{ &node.hi_x, &node.hi_y, &node.hi_z };
    var steps: u32 = @as(u32, @intCast(boxes.len)) << 24;
    inline for (0..3) |axis| {
        // What a sum of two numbers of this size may be off by, so a surface that
        // lies in a box's side is inside the box for the shader too.
        const slack = @max(@abs(lo[axis]), @abs(hi[axis])) * 4 * std.math.floatEps(f32);
        const base = lo[axis] - slack;
        const top = hi[axis] + slack;
        node.origin[axis] = base;
        var exponent = stepExponent(base, top);
        while (!reaches(base, top, exponent) and exponent < 254) exponent += 1;
        steps |= @as(u32, exponent) << (8 * axis);
        const unit: f32 = @bitCast(@as(u32, exponent) << 23);
        for (boxes, 0..) |box, slot| {
            lows[axis][slot] = stepsUnder(base, unit, box.lo[axis] - slack);
            highs[axis][slot] = stepsOver(base, unit, box.hi[axis] + slack);
        }
    }
    node.steps = steps;
    @memcpy(node.children[0..children.len], children);
    return node;
}

/// The exponent bits of the smallest power of two whose 255 steps span `lo` to
/// `hi`, about: `reaches` settles the last one.
fn stepExponent(lo: f32, hi: f32) u8 {
    const step = (@as(f64, hi) - @as(f64, lo)) / 255.0;
    if (!(step > 0)) return 1;
    const exponent = @ceil(@log2(step));
    return @intFromFloat(std.math.clamp(exponent + 127, 1, 254));
}

fn reaches(lo: f32, hi: f32, exponent: u8) bool {
    const unit: f32 = @bitCast(@as(u32, exponent) << 23);
    return lo + 255.0 * unit >= hi;
}

fn stepsUnder(base: f32, unit: f32, value: f32) u8 {
    var steps: f32 = std.math.clamp(@floor((value - base) / unit), 0, 255);
    while (steps > 0 and base + steps * unit > value) steps -= 1;
    return @intFromFloat(steps);
}

fn stepsOver(base: f32, unit: f32, value: f32) u8 {
    var steps: f32 = std.math.clamp(@ceil((value - base) / unit), 0, 255);
    while (steps < 255 and base + steps * unit < value) steps += 1;
    return @intFromFloat(steps);
}

/// The most nodes a walk through `nodes` can have waiting: all but one of a
/// node's children, and what the deepest of them needs. Every node comes after
/// the one above it, so one pass from the end knows them all.
fn stackNeed(allocator: Allocator, nodes: []const Node) Allocator.Error!u32 {
    const need = try allocator.alloc(u32, nodes.len);
    defer allocator.free(need);
    var index = nodes.len;
    while (index > 0) {
        index -= 1;
        const node = &nodes[index];
        var below: u32 = 0;
        for (node.children[0..node.count()]) |child| {
            if (child & leaf_bit == 0) below = @max(below, need[child]);
        }
        need[index] = below + (node.count() -| 1);
    }
    return need[0];
}

/// A ray from `origin` along `direction` (any length: distances are in
/// lengths of it).
pub const Ray = struct {
    origin: [3]f32,
    direction: [3]f32,
};

/// Walk `nodes` along `ray`, the nearest box first, and hand every leaf the ray
/// may meet before `limit` to `visitor.leaf(first, count, limit) bool`. The
/// visitor lowers `limit` when it finds something nearer, and answers true to
/// end the walk. The shader's walk step for step, without its two levels.
pub fn walk(nodes: []const Node, ray: Ray, limit: *f32, visitor: anytype) void {
    var stack: [stack_size]u32 = undefined;
    var waiting: u32 = 0;
    var inverse: [3]f32 = undefined;
    for (&inverse, ray.direction) |*over, along| over.* = 1.0 / awayFromZero(along);
    var current: u32 = 0;
    while (true) {
        if (Leaf.of(current)) |leaf| {
            if (visitor.leaf(leaf.first, leaf.count, limit)) return;
        } else {
            const node = &nodes[current];
            var entered: [width]Entered = undefined;
            var count: usize = 0;
            for (node.children[0..node.count()], 0..) |child, slot| {
                const entry = enter(node.childBox(slot), ray.origin, inverse, limit.*) orelse continue;
                var place = count;
                while (place > 0 and entered[place - 1].at > entry) : (place -= 1) entered[place] = entered[place - 1];
                entered[place] = .{ .at = entry, .child = child };
                count += 1;
            }
            if (count > 0) {
                var place = count;
                while (place > 1) {
                    place -= 1;
                    std.debug.assert(waiting < stack_size);
                    stack[waiting] = entered[place].child;
                    waiting += 1;
                }
                current = entered[0].child;
                continue;
            }
        }
        if (waiting == 0) return;
        waiting -= 1;
        current = stack[waiting];
    }
}

const Entered = struct { at: f32, child: u32 };

/// `value`, or the smallest number the walk divides by.
fn awayFromZero(value: f32) f32 {
    const least = 1e-18;
    if (@abs(value) >= least) return value;
    return if (std.math.signbit(value)) -least else least;
}

/// How far along the ray `box` is entered, null when it isn't before `limit`.
fn enter(box: Box, origin: [3]f32, inverse: [3]f32, limit: f32) ?f32 {
    var near: f32 = 0;
    var far = limit;
    for (box.min, box.max, origin, inverse) |low, high, from, over| {
        const first = (low - from) * over;
        const second = (high - from) * over;
        near = @max(near, @min(first, second));
        far = @min(far, @max(first, second));
    }
    return if (near <= far) near else null;
}

test {
    _ = @import("trace_bvh_tests.zig");
}
