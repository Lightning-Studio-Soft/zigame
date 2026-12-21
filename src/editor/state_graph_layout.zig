//! **Where an animation state machine's graph is drawn** (docs/EDITOR.md →
//! "The state graph"): every state a box, every transition an arrow with its
//! `when` written short on a pill, worked out from the machine file alone, in
//! logical pixels on a 4-pixel grid. Pure: no dvui, no world. The sheet, the
//! PNG door and the tests all lay out through `build`, so they agree.
//!
//! **How.** Each layer the machine plays on is a lane of its own (a transition
//! never crosses layers). In a lane the states go into columns, left to right:
//!
//! - **Ranks.** A walk from the entry state (then from "Any state", then from
//!   any state still unseen, each in the file's order) turns every transition
//!   that leads back into the walk into a back edge, and every transition into
//!   the entry state too, so the entry is always the first column. A state's
//!   rank is the longest run of forward transitions that reaches it.
//! - **Columns.** A rank is the node column `2 × rank`; the odd column after a
//!   state holds the pill of each transition that leaves it (to the right, or
//!   to the left for a back edge), and a transition that spans more columns
//!   passes through each one in a thin slot of its own. So every column is a
//!   stack of disjoint things, and every arrow is a run straight through a
//!   column inside its own slot or a curve in the gutter between two columns,
//!   where nothing is: **no arrow crosses a box or a pill, and no box or pill
//!   touches another, whatever the machine's shape** (`overlaps` counts it,
//!   and the tests hold it at zero over thousands of random machines).
//! - **Order and height.** Each column is ordered by where its neighbours are
//!   (the barycentre, three sweeps; ties keep the file's order), then each
//!   thing is moved as close to the height of its neighbours as the stack
//!   allows (an isotonic fit, a few sweeps), so a chain of states reads as a
//!   straight line.
//!
//! The same file lays out the same way every time: nothing here reads a clock,
//! a hash or an address. Adding a state moves little: the others keep their
//! columns and their order, and only the column it joins makes room.
const std = @import("std");
const animation = @import("../animation/animation.zig");

const machine_mod = animation.states_machine;
const condition_mod = animation.states_condition;
const Machine = machine_mod.Machine;
const Allocator = std.mem.Allocator;

/// Every position and size here is a multiple of this, in logical pixels: a
/// whole physical pixel at 1.0, 1.25, 1.5, 1.75 and 2.0.
pub const grid: f32 = 4;

/// The kinds of text the layout measures.
pub const TextStyle = enum {
    /// A state's name (medium weight, body size).
    name,
    /// The line under it: the clip, its speed, "once".
    detail,
    /// A transition's `when` on its pill.
    label,
    /// A lane's title ("Animator", "Arms").
    title,
};

/// **How wide a text is**, in logical pixels, in the font the view draws it
/// with. The view passes dvui's measure; a test passes `fixed`, which is
/// deterministic on every machine.
pub const Measure = struct {
    ctx: ?*const anyopaque = null,
    width_of: *const fn (ctx: ?*const anyopaque, text: []const u8, style: TextStyle) f32,

    pub fn width(self: Measure, text: []const u8, style: TextStyle) f32 {
        return self.width_of(self.ctx, text, style);
    }

    /// A fixed advance per byte: what a headless caller and a test measure with.
    pub fn fixed() Measure {
        return .{ .width_of = fixedWidth };
    }
};

fn fixedWidth(_: ?*const anyopaque, text: []const u8, style: TextStyle) f32 {
    const advance: f32 = switch (style) {
        .name => 7.5,
        .detail, .label, .title => 6.5,
    };
    return advance * @as(f32, @floatFromInt(text.len));
}

/// The sizes the layout is made of, logical pixels. Every one is a multiple of
/// `grid`.
pub const Metrics = struct {
    node_min_width: f32 = 112,
    node_max_width: f32 = 208,
    node_height: f32 = 48,
    node_pad_x: f32 = 12,
    /// Room kept beside a state's name for its seconds while the game plays
    /// ("12.3 s"), so the layout is the same stopped and playing.
    time_room: f32 = 44,
    /// Vertical room each arrow takes where it meets a box's side.
    port_spacing: f32 = 12,
    label_height: f32 = 20,
    label_pad_x: f32 = 8,
    label_min_width: f32 = 36,
    label_max_width: f32 = 176,
    /// Between two columns: where the arrows bend.
    gutter: f32 = 40,
    /// Between two boxes stacked in a column.
    node_gap: f32 = 24,
    /// Between a pill or a passing arrow and whatever is next to it.
    item_gap: f32 = 8,
    passage_height: f32 = 4,
    /// The width of a pill column that holds no pill.
    empty_column: f32 = 16,
    /// The arc of a transition from a state to itself, over the box.
    loop_height: f32 = 20,
    title_height: f32 = 20,
    title_gap: f32 = 8,
    lane_gap: f32 = 32,
    /// Left of the first column: the entry mark.
    entry_margin: f32 = 32,
};

pub const Point = struct {
    x: f32,
    y: f32,
};

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn right(self: Rect) f32 {
        return self.x + self.w;
    }

    pub fn bottom(self: Rect) f32 {
        return self.y + self.h;
    }

    pub fn centerY(self: Rect) f32 {
        return self.y + self.h / 2;
    }

    /// Whether the two share any area (touching edges do not).
    pub fn intersects(self: Rect, other: Rect) bool {
        return self.x < other.right() and other.x < self.right() and self.y < other.bottom() and other.y < self.bottom();
    }

    /// Whether `point` is inside, more than `inset` from every edge.
    pub fn containsInner(self: Rect, point: Point, inset: f32) bool {
        return point.x > self.x + inset and point.x < self.right() - inset and point.y > self.y + inset and point.y < self.bottom() - inset;
    }
};

pub const NodeKind = enum {
    /// One of the machine's states.
    state,
    /// "Any state": where a lane's transitions from `*` start.
    any,
};

pub const Node = struct {
    kind: NodeKind,
    /// The state's index in `Machine.stateList()` (`.state` only).
    state: u8 = 0,
    lane: u8,
    column: u16,
    rect: Rect,
    /// Where the lane's machine starts: the first of its states listed.
    entry: bool = false,
};

pub const Edge = struct {
    /// The transition's index in `Machine.transitionList()`.
    transition: u8,
    /// Node indices.
    from: u16,
    to: u16,
    /// From "Any state" (`from: "*"`).
    any: bool = false,
    /// Drawn right to left: the walk met it going back.
    back: bool = false,
    /// From a state to itself: one arc over the box, `points` is a cubic's
    /// four points (start, two controls, end).
    self_loop: bool = false,
    /// The pill with the `when` on it.
    label: Rect,
    /// The `when`, written short (`shortWhen`), owned by the graph.
    text: []const u8,
    /// The arrow, from the side of `from` to the side of `to`: each pair of
    /// consecutive points is joined by a cubic with level ends (a straight
    /// run when the two are at one height). The head is at the last point.
    points: []Point,
};

pub const Lane = struct {
    /// The layer: "" is the `Animator`.
    layer: []const u8,
    /// Its title, "Animator" or the layer's name.
    title: Rect,
    /// Everything of the lane, the title included.
    area: Rect,
    /// The entry state's node, and the dot its mark starts from.
    entry: u16,
    entry_mark: Point,
};

/// A laid-out machine. Every slice is the graph's, freed by `deinit`.
pub const Graph = struct {
    nodes: []Node = &.{},
    edges: []Edge = &.{},
    lanes: []Lane = &.{},
    width: f32 = 0,
    height: f32 = 0,
    /// Transitions not drawn: a `from` or `to` the machine has no state for,
    /// or across layers (`zigame check` names each).
    unshown: usize = 0,

    pub fn deinit(self: *Graph, allocator: Allocator) void {
        for (self.edges) |edge| {
            allocator.free(edge.points);
            allocator.free(edge.text);
        }
        allocator.free(self.edges);
        allocator.free(self.nodes);
        allocator.free(self.lanes);
        self.* = .{};
    }

    /// The node of state `index` (`Machine.stateList()`), or null.
    pub fn nodeOfState(self: *const Graph, index: usize) ?u16 {
        for (self.nodes, 0..) |node, position| {
            if (node.kind == .state and node.state == index) return @intCast(position);
        }
        return null;
    }

    /// The edge drawn for transition `index`, or null.
    pub fn edgeOfTransition(self: *const Graph, index: usize) ?u16 {
        for (self.edges, 0..) |edge, position| {
            if (edge.transition == index) return @intCast(position);
        }
        return null;
    }
};

/// What a lane's title says for `layer`.
pub fn laneTitle(layer: []const u8) []const u8 {
    return if (layer.len == 0) "Animator" else layer;
}

/// What "Any state"'s box says.
pub const any_name = "Any state";
pub const any_detail = "from every state";

/// **A state's second line**: its clip (or that it plays nothing), how fast
/// when not 1, and "once" for a clip that does not loop.
pub fn detailText(buffer: []u8, state: *const machine_mod.State) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    const clip = state.getClip();
    writer.writeAll(if (clip.len == 0) "no clip" else clip) catch return writer.buffered();
    if (state.speed != 1) writer.print(" ×{d}", .{state.speed}) catch return writer.buffered();
    if (!state.loop) writer.writeAll(" · once") catch return writer.buffered();
    return writer.buffered();
}

/// **A `when`, written short**: each condition as `name`, `!name` or
/// `name > 0.1`, joined by ", "; "always" for an empty one. A `when` that
/// does not read is shown as written (`zigame check` says why).
pub fn shortWhen(buffer: []u8, when: []const u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    const trimmed = std.mem.trim(u8, when, " \t\r\n");
    if (trimmed.len == 0) {
        writer.writeAll("always") catch {};
        return writer.buffered();
    }
    var conditions = condition_mod.Iterator.init(trimmed);
    var first = true;
    while (true) {
        const next = conditions.next() catch {
            var raw: std.Io.Writer = .fixed(buffer);
            raw.writeAll(trimmed) catch {};
            return raw.buffered();
        };
        const condition = next orelse break;
        if (!first) writer.writeAll(", ") catch break;
        first = false;
        switch (condition.op) {
            .truthy => writer.writeAll(condition.name) catch break,
            .falsy => writer.print("!{s}", .{condition.name}) catch break,
            else => writer.print("{s} {s} {d}", .{ condition.name, condition.op.text(), condition.value }) catch break,
        }
    }
    return writer.buffered();
}

fn up(value: f32) f32 {
    return @ceil(value / grid - 1e-4) * grid;
}

fn near(value: f32) f32 {
    return @round(value / grid) * grid;
}

const ItemKind = enum { node, label, passage };

/// One thing in a column: a box, a pill or a slot an arrow passes through.
const Item = struct {
    kind: ItemKind,
    column: u16,
    /// The graph node (`.node`).
    node: u16 = 0,
    /// The edge (`.label`, `.passage`).
    edge: u16 = 0,
    width: f32,
    height: f32,
    /// From the item's top to the height its arrows meet it at (a box's
    /// middle, below any arcs over it).
    anchor: f32,
    top: f32 = 0,
    /// Deterministic order among equals: the file's.
    tie: u32,
    position: u32 = 0,
    key: f32 = 0,
};

/// Two items of adjacent columns an arrow joins: `left` is in the lower column.
const Link = struct {
    left: u32,
    right: u32,
    edge: u16,
};

/// A lane's own working state while it is laid out.
const LaneWork = struct {
    allocator: Allocator,
    items: std.ArrayList(Item) = .empty,
    links: std.ArrayList(Link) = .empty,
    /// Item indices per column, in order.
    columns: std.ArrayList(std.ArrayList(u32)) = .empty,

    fn deinit(self: *LaneWork) void {
        for (self.columns.items) |*column| column.deinit(self.allocator);
        self.columns.deinit(self.allocator);
        self.links.deinit(self.allocator);
        self.items.deinit(self.allocator);
    }

    fn add(self: *LaneWork, item: Item) Allocator.Error!u32 {
        while (self.columns.items.len <= item.column) try self.columns.append(self.allocator, .empty);
        const index: u32 = @intCast(self.items.items.len);
        try self.items.append(self.allocator, item);
        try self.columns.items[item.column].append(self.allocator, index);
        return index;
    }

    fn anchorY(self: *const LaneWork, index: u32) f32 {
        const item = self.items.items[index];
        return item.top + item.anchor;
    }
};

/// A transition of the lane being laid out, with its ends as lane nodes.
const LaneEdge = struct {
    transition: u8,
    from: u16,
    to: u16,
    any: bool,
    back: bool = false,
};

/// **Lay out `machine`.** The caller frees the result with `Graph.deinit`.
pub fn build(allocator: Allocator, machine: *const Machine, measure: Measure, metrics: Metrics) Allocator.Error!Graph {
    var nodes: std.ArrayList(Node) = .empty;
    errdefer nodes.deinit(allocator);
    var edges: std.ArrayList(Edge) = .empty;
    errdefer {
        for (edges.items) |edge| {
            allocator.free(edge.points);
            allocator.free(edge.text);
        }
        edges.deinit(allocator);
    }
    var lanes: std.ArrayList(Lane) = .empty;
    errdefer lanes.deinit(allocator);

    var layer_names: [animation_layers_capacity][]const u8 = undefined;
    const layers = machine.layerNames(&layer_names);
    var graph: Graph = .{};
    var lane_top: f32 = 0;
    for (layers, 0..) |layer, lane_index| {
        const area = try buildLane(allocator, machine, measure, metrics, layer, @intCast(lane_index), lane_top, &nodes, &edges, &lanes, &graph.unshown);
        graph.width = @max(graph.width, area.right());
        lane_top = area.bottom() + metrics.lane_gap;
        graph.height = area.bottom();
    }
    // Every lane's tile is the graph's width, so the lanes read as one
    // column of bands rather than boxes of their own sizes.
    for (lanes.items) |*lane| lane.area.w = graph.width - lane.area.x;
    // A transition whose `to` is no state at all belongs to no lane.
    for (machine.transitionList()) |*transition| {
        if (machine.findState(transition.getTo()) == null) graph.unshown += 1;
    }
    graph.nodes = try nodes.toOwnedSlice(allocator);
    errdefer allocator.free(graph.nodes);
    graph.edges = try edges.toOwnedSlice(allocator);
    errdefer allocator.free(graph.edges);
    graph.lanes = try lanes.toOwnedSlice(allocator);
    return graph;
}

const animation_layers_capacity = machine_mod.max_states;

fn stateIndexInLane(machine: *const Machine, layer: []const u8, name: []const u8) ?usize {
    for (machine.stateList(), 0..) |*state, index| {
        if (std.mem.eql(u8, state.getName(), name)) {
            return if (std.mem.eql(u8, state.getLayer(), layer)) index else null;
        }
    }
    return null;
}

fn buildLane(
    allocator: Allocator,
    machine: *const Machine,
    measure: Measure,
    metrics: Metrics,
    layer: []const u8,
    lane_index: u8,
    lane_top: f32,
    nodes: *std.ArrayList(Node),
    edges: *std.ArrayList(Edge),
    lanes: *std.ArrayList(Lane),
    unshown: *usize,
) Allocator.Error!Rect {
    const first_node: u16 = @intCast(nodes.items.len);
    // The lane's states, in the file's order; the first is the entry.
    for (machine.stateList(), 0..) |*state, index| {
        if (!std.mem.eql(u8, state.getLayer(), layer)) continue;
        try nodes.append(allocator, .{ .kind = .state, .state = @intCast(index), .lane = lane_index, .column = 0, .rect = .{}, .entry = nodes.items.len == first_node });
    }

    // The lane's transitions, ends as lane-local node numbers.
    var lane_edges: std.ArrayList(LaneEdge) = .empty;
    defer lane_edges.deinit(allocator);
    var loops: std.ArrayList(LaneEdge) = .empty;
    defer loops.deinit(allocator);
    var any_node: ?u16 = null;
    for (machine.transitionList(), 0..) |*transition, index| {
        const to_state = machine.findState(transition.getTo()) orelse continue;
        if (!std.mem.eql(u8, to_state.getLayer(), layer)) continue;
        const to = localOf(machine, nodes.items[first_node..], to_state) orelse continue;
        if (transition.fromAny()) {
            if (any_node == null) {
                any_node = @intCast(nodes.items.len - first_node);
                try nodes.append(allocator, .{ .kind = .any, .lane = lane_index, .column = 0, .rect = .{} });
            }
            try lane_edges.append(allocator, .{ .transition = @intCast(index), .from = any_node.?, .to = to, .any = true });
            continue;
        }
        const from_index = stateIndexInLane(machine, layer, transition.getFrom()) orelse {
            unshown.* += 1;
            continue;
        };
        const from = localOf(machine, nodes.items[first_node..], &machine.stateList()[from_index]).?;
        if (from == to) {
            try loops.append(allocator, .{ .transition = @intCast(index), .from = from, .to = to, .any = false });
        } else {
            try lane_edges.append(allocator, .{ .transition = @intCast(index), .from = from, .to = to, .any = false });
        }
    }
    const node_count: u16 = @intCast(nodes.items.len - first_node);
    const lane_nodes = nodes.items[first_node..];

    // Ranks: break the cycles, then the longest forward run to each node.
    const ranks = try allocator.alloc(u16, node_count);
    defer allocator.free(ranks);
    try rankNodes(allocator, node_count, any_node, lane_edges.items, ranks);
    for (lane_nodes, ranks) |*node, rank| node.column = rank * 2;

    var work: LaneWork = .{ .allocator = allocator };
    defer work.deinit();

    // Boxes: sized from their words, all of a column as wide as its widest.
    var detail_buffer: [machine_mod.clip_capacity + 32]u8 = undefined;
    const node_items = try allocator.alloc(u32, node_count);
    defer allocator.free(node_items);
    for (lane_nodes, 0..) |node, local| {
        const name_width, const detail_width = switch (node.kind) {
            .state => .{
                measure.width(machine.stateList()[node.state].getName(), .name),
                measure.width(detailText(&detail_buffer, &machine.stateList()[node.state]), .detail),
            },
            .any => .{ measure.width(any_name, .name), measure.width(any_detail, .detail) },
        };
        const content = @max(name_width + metrics.time_room, detail_width) + 2 * metrics.node_pad_x;
        const width = up(std.math.clamp(content, metrics.node_min_width, metrics.node_max_width));
        const tie: u32 = switch (node.kind) {
            // The entry first, "Any state" next, then the file's order.
            .state => if (node.entry) 0 else 2 + @as(u32, node.state),
            .any => 1,
        };
        node_items[local] = try work.add(.{ .kind = .node, .column = node.column, .node = first_node + @as(u16, @intCast(local)), .width = width, .height = metrics.node_height, .anchor = metrics.node_height / 2, .tie = tie });
    }

    // Each transition's chain: its source, its pill in the next column, a
    // slot in every column after that, its target.
    const lane_first_edge: u16 = @intCast(edges.items.len);
    var text_buffer: [machine_mod.when_capacity * 2]u8 = undefined;
    for (lane_edges.items) |lane_edge| {
        // Ranks always part the two ends (`rankNodes`); never draw one that
        // somehow did not.
        if (lane_nodes[lane_edge.from].column == lane_nodes[lane_edge.to].column) {
            unshown.* += 1;
            continue;
        }
        const edge_index: u16 = @intCast(edges.items.len);
        const transition = &machine.transitionList()[lane_edge.transition];
        const text = try allocator.dupe(u8, shortWhen(&text_buffer, transition.getWhen()));
        const label_width = up(std.math.clamp(measure.width(text, .label) + 2 * metrics.label_pad_x, metrics.label_min_width, metrics.label_max_width));
        edges.append(allocator, .{
            .transition = lane_edge.transition,
            .from = first_node + lane_edge.from,
            .to = first_node + lane_edge.to,
            .any = lane_edge.any,
            .back = lane_edge.back,
            .label = .{ .w = label_width, .h = metrics.label_height },
            .text = text,
            .points = &.{},
        }) catch |err| {
            allocator.free(text);
            return err;
        };
        const from_column = lane_nodes[lane_edge.from].column;
        const to_column = lane_nodes[lane_edge.to].column;
        const forward = to_column > from_column;
        var previous = node_items[lane_edge.from];
        var column = from_column;
        var first = true;
        while (true) {
            column = if (forward) column + 1 else column - 1;
            if (column == to_column) break;
            const item = if (first)
                try work.add(.{ .kind = .label, .column = column, .edge = edge_index, .width = label_width, .height = metrics.label_height, .anchor = metrics.label_height / 2, .tie = 1000 + @as(u32, lane_edge.transition) })
            else
                try work.add(.{ .kind = .passage, .column = column, .edge = edge_index, .width = 0, .height = metrics.passage_height, .anchor = metrics.passage_height / 2, .tie = 1000 + @as(u32, lane_edge.transition) });
            first = false;
            try work.links.append(allocator, if (forward) .{ .left = previous, .right = item, .edge = edge_index } else .{ .left = item, .right = previous, .edge = edge_index });
            previous = item;
        }
        const target = node_items[lane_edge.to];
        try work.links.append(allocator, if (forward) .{ .left = previous, .right = target, .edge = edge_index } else .{ .left = target, .right = previous, .edge = edge_index });
    }

    // Arcs over a box: their pills stack above the arc, in the box's item.
    for (loops.items) |loop| {
        const transition = &machine.transitionList()[loop.transition];
        const text = try allocator.dupe(u8, shortWhen(&text_buffer, transition.getWhen()));
        const label_width = up(std.math.clamp(measure.width(text, .label) + 2 * metrics.label_pad_x, metrics.label_min_width, metrics.label_max_width));
        edges.append(allocator, .{
            .transition = loop.transition,
            .from = first_node + loop.from,
            .to = first_node + loop.to,
            .self_loop = true,
            .label = .{ .w = label_width, .h = metrics.label_height },
            .text = text,
            .points = &.{},
        }) catch |err| {
            allocator.free(text);
            return err;
        };
        const item = &work.items.items[node_items[loop.from]];
        const zone = metrics.label_height + metrics.item_gap;
        item.height += zone;
        item.anchor += zone;
        item.width = @max(item.width, label_width);
    }
    for (lane_nodes, 0..) |_, local| {
        const item = &work.items.items[node_items[local]];
        if (item.height > metrics.node_height) {
            // The arc itself, once, under the stacked pills.
            item.height += metrics.loop_height;
            item.anchor += metrics.loop_height;
        }
    }

    // A box grows to give each arrow on its busier side room.
    for (lane_nodes, 0..) |_, local| {
        var left: usize = 0;
        var right: usize = 0;
        for (work.links.items) |link| {
            if (link.left == node_items[local]) right += 1;
            if (link.right == node_items[local]) left += 1;
        }
        const needed = up(@as(f32, @floatFromInt(@max(left, right) + 1)) * metrics.port_spacing);
        if (needed > metrics.node_height) {
            const item = &work.items.items[node_items[local]];
            const grow = needed - metrics.node_height;
            item.height += grow;
            item.anchor += grow / 2;
        }
    }

    try orderColumns(&work);
    try placeColumns(&work, metrics);

    // Column edges: every box of a column as wide as the widest, a pill
    // column as wide as its widest pill.
    const column_count = work.columns.items.len;
    const column_x = try allocator.alloc(f32, column_count + 1);
    defer allocator.free(column_x);
    const column_w = try allocator.alloc(f32, column_count);
    defer allocator.free(column_w);
    for (work.columns.items, 0..) |column, index| {
        var widest: f32 = if (index % 2 == 1) metrics.empty_column else metrics.node_min_width;
        for (column.items) |item_index| widest = @max(widest, work.items.items[item_index].width);
        column_w[index] = widest;
    }
    column_x[0] = metrics.entry_margin;
    for (0..column_count) |index| column_x[index + 1] = column_x[index] + column_w[index] + metrics.gutter;

    const content_top = lane_top + metrics.title_height + metrics.title_gap;
    var content_bottom: f32 = content_top;
    for (work.items.items) |item| content_bottom = @max(content_bottom, content_top + item.top + item.height);

    // Boxes and pills where they landed.
    for (work.items.items) |item| {
        const x = column_x[item.column];
        const top = content_top + item.top;
        switch (item.kind) {
            .node => {
                const node = &nodes.items[item.node];
                // The box is the item's lower part: arcs and their pills over it.
                const height = boxHeight(item);
                node.rect = .{ .x = x, .y = top + item.height - height, .w = column_w[item.column], .h = height };
            },
            .label => {
                const edge = &edges.items[item.edge];
                edge.label.x = x + @floor((column_w[item.column] - edge.label.w) / 2 / grid) * grid;
                edge.label.y = top;
            },
            .passage => {},
        }
    }

    // The arrows: through the chain, meeting each box at a port of its own.
    try routeEdges(allocator, &work, nodes.items, edges.items[lane_first_edge..], lane_first_edge, column_x, content_top, metrics);

    var lane_right: f32 = column_x[column_count] - metrics.gutter;
    for (edges.items[lane_first_edge..]) |edge| {
        if (edge.self_loop) lane_right = @max(lane_right, edge.label.right());
    }
    lane_right = @max(lane_right, up(metrics.entry_margin + measure.width(laneTitle(layer), .title)));
    const entry_node = first_node;
    const entry_rect = nodes.items[entry_node].rect;
    const area: Rect = .{ .x = 0, .y = lane_top, .w = lane_right, .h = content_bottom - lane_top };
    try lanes.append(allocator, .{
        .layer = layer,
        .title = .{ .x = 0, .y = lane_top, .w = up(measure.width(laneTitle(layer), .title)), .h = metrics.title_height },
        .area = area,
        .entry = entry_node,
        .entry_mark = .{ .x = metrics.entry_margin / 2 - grid, .y = entry_rect.centerY() },
    });
    return area;
}

/// The box's height inside its item: the item without the arcs over it.
fn boxHeight(item: Item) f32 {
    // The anchor is the box's middle: everything under it is the box's
    // lower half, the same height again above it.
    return 2 * (item.height - item.anchor);
}

fn localOf(machine: *const Machine, lane_nodes: []const Node, state: *const machine_mod.State) ?u16 {
    const base = machine.stateList().ptr;
    const index = (@intFromPtr(state) - @intFromPtr(base)) / @sizeOf(machine_mod.State);
    for (lane_nodes, 0..) |node, local| {
        if (node.kind == .state and node.state == index) return @intCast(local);
    }
    return null;
}

/// Break the cycles and rank: `ranks[node]` is the longest run of forward
/// transitions from a node with none into it. Marks each edge turned back.
fn rankNodes(allocator: Allocator, count: u16, any_node: ?u16, lane_edges: []LaneEdge, ranks: []u16) Allocator.Error!void {
    const Mark = enum { unseen, open, done };
    const marks = try allocator.alloc(Mark, count);
    defer allocator.free(marks);
    @memset(marks, .unseen);
    // Every transition into the entry is a back edge: the entry stays first.
    for (lane_edges) |*edge| {
        if (edge.to == 0) edge.back = true;
    }
    // An explicit stack of (node, next edge to try).
    const Frame = struct { node: u16, next: usize };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(allocator);
    var roots: std.ArrayList(u16) = .empty;
    defer roots.deinit(allocator);
    try roots.append(allocator, 0);
    if (any_node) |any| try roots.append(allocator, any);
    for (0..count) |node| {
        if (node != 0 and (any_node == null or node != any_node.?)) try roots.append(allocator, @intCast(node));
    }
    for (roots.items) |root| {
        if (marks[root] != .unseen) continue;
        marks[root] = .open;
        try stack.append(allocator, .{ .node = root, .next = 0 });
        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            var advanced = false;
            while (top.next < lane_edges.len) {
                const edge = &lane_edges[top.next];
                top.next += 1;
                if (edge.from != top.node) continue;
                if (edge.to == 0) continue;
                switch (marks[edge.to]) {
                    .open => edge.back = true,
                    .done => {},
                    .unseen => {
                        marks[edge.to] = .open;
                        try stack.append(allocator, .{ .node = edge.to, .next = 0 });
                        advanced = true;
                        break;
                    },
                }
            }
            if (advanced) continue;
            marks[stack.items[stack.items.len - 1].node] = .done;
            _ = stack.pop();
        }
    }
    // Longest path over the forward graph (a back edge counts reversed).
    @memset(ranks, 0);
    const incoming = try allocator.alloc(u32, count);
    defer allocator.free(incoming);
    @memset(incoming, 0);
    for (lane_edges) |edge| incoming[if (edge.back) edge.from else edge.to] += 1;
    var ready: std.ArrayList(u16) = .empty;
    defer ready.deinit(allocator);
    for (0..count) |node| {
        if (incoming[node] == 0) try ready.append(allocator, @intCast(node));
    }
    var cursor: usize = 0;
    while (cursor < ready.items.len) : (cursor += 1) {
        const node = ready.items[cursor];
        for (lane_edges) |edge| {
            const source = if (edge.back) edge.to else edge.from;
            const target = if (edge.back) edge.from else edge.to;
            if (source != node) continue;
            ranks[target] = @max(ranks[target], ranks[node] + 1);
            incoming[target] -= 1;
            if (incoming[target] == 0) try ready.append(allocator, target);
        }
    }
}

/// Order each column by where its neighbours are: column 0 as the file has
/// it (the entry first), then three sweeps, right, left, right.
fn orderColumns(work: *LaneWork) Allocator.Error!void {
    for (work.columns.items) |*column| {
        std.mem.sort(u32, column.items, work, lessByTie);
        renumber(work, column.items);
    }
    const count = work.columns.items.len;
    if (count < 2) return;
    var sweep: usize = 0;
    while (sweep < 3) : (sweep += 1) {
        const rightward = sweep % 2 == 0;
        var step: usize = 0;
        while (step < count - 1) : (step += 1) {
            const index = if (rightward) step + 1 else count - 2 - step;
            const column = work.columns.items[index].items;
            for (column) |item_index| {
                const item = &work.items.items[item_index];
                var sum: f32 = 0;
                var seen: f32 = 0;
                for (work.links.items) |link| {
                    const other = if (rightward)
                        (if (link.right == item_index) link.left else continue)
                    else
                        (if (link.left == item_index) link.right else continue);
                    sum += @floatFromInt(work.items.items[other].position);
                    seen += 1;
                }
                item.key = if (seen > 0) sum / seen else @floatFromInt(item.position);
            }
            // Column 0 keeps the file's order: the entry stays on top.
            if (index == 0) continue;
            std.mem.sort(u32, column, work, lessByKey);
            renumber(work, column);
        }
    }
}

fn renumber(work: *LaneWork, column: []const u32) void {
    for (column, 0..) |item_index, position| work.items.items[item_index].position = @intCast(position);
}

fn lessByTie(work: *LaneWork, left: u32, right: u32) bool {
    return work.items.items[left].tie < work.items.items[right].tie;
}

fn lessByKey(work: *LaneWork, left: u32, right: u32) bool {
    const a = work.items.items[left];
    const b = work.items.items[right];
    if (a.key != b.key) return a.key < b.key;
    if (a.position != b.position) return a.position < b.position;
    return a.tie < b.tie;
}

fn gapBetween(above: Item, below: Item, metrics: Metrics) f32 {
    return if (above.kind == .node and below.kind == .node) metrics.node_gap else metrics.item_gap;
}

/// Heights: each column stacked, then moved toward its neighbours' heights,
/// the order and the gaps kept; finally on the grid, the lane's top at 0.
fn placeColumns(work: *LaneWork, metrics: Metrics) Allocator.Error!void {
    const allocator = work.allocator;
    for (work.columns.items) |column| {
        var top: f32 = 0;
        for (column.items, 0..) |item_index, position| {
            const item = &work.items.items[item_index];
            if (position > 0) top += gapBetween(work.items.items[column.items[position - 1]], item.*, metrics);
            item.top = top;
            top += item.height;
        }
    }
    const count = work.columns.items.len;
    var desired: std.ArrayList(f32) = .empty;
    defer desired.deinit(allocator);
    var round: usize = 0;
    while (round < 8 and count > 1) : (round += 1) {
        const rightward = round % 2 == 0;
        var step: usize = 0;
        while (step < count - 1) : (step += 1) {
            const index = if (rightward) step + 1 else count - 2 - step;
            const column = work.columns.items[index].items;
            desired.clearRetainingCapacity();
            for (column) |item_index| {
                var sum: f32 = 0;
                var seen: f32 = 0;
                for (work.links.items) |link| {
                    const other = if (rightward)
                        (if (link.right == item_index) link.left else continue)
                    else
                        (if (link.left == item_index) link.right else continue);
                    sum += work.anchorY(other);
                    seen += 1;
                }
                const anchor = if (seen > 0) sum / seen else work.anchorY(item_index);
                try desired.append(allocator, anchor - work.items.items[item_index].anchor);
            }
            try fitColumn(work, column, desired.items, metrics);
        }
    }
    // Onto the grid, top down, never closer than the gap.
    var lowest: f32 = std.math.inf(f32);
    for (work.columns.items) |column| {
        var floor: f32 = -std.math.inf(f32);
        for (column.items, 0..) |item_index, position| {
            const item = &work.items.items[item_index];
            if (position > 0) {
                const above = work.items.items[column.items[position - 1]];
                floor = above.top + above.height + gapBetween(above, item.*, metrics);
            }
            item.top = @max(near(item.top), floor);
            lowest = @min(lowest, item.top);
        }
    }
    if (lowest == std.math.inf(f32)) return;
    for (work.items.items) |*item| item.top -= lowest;
}

/// The tops nearest `desired` that keep `column`'s order and gaps: an
/// isotonic regression by pooling adjacent violators.
fn fitColumn(work: *LaneWork, column: []const u32, desired: []const f32, metrics: Metrics) Allocator.Error!void {
    const allocator = work.allocator;
    const offsets = try allocator.alloc(f32, column.len);
    defer allocator.free(offsets);
    var offset: f32 = 0;
    for (column, 0..) |item_index, position| {
        if (position > 0) {
            const above = work.items.items[column[position - 1]];
            offset += above.height + gapBetween(above, work.items.items[item_index], metrics);
        }
        offsets[position] = offset;
    }
    const Block = struct { sum: f32, count: f32, first: usize };
    var blocks: std.ArrayList(Block) = .empty;
    defer blocks.deinit(allocator);
    for (column, 0..) |_, position| {
        try blocks.append(allocator, .{ .sum = desired[position] - offsets[position], .count = 1, .first = position });
        while (blocks.items.len > 1) {
            const last = blocks.items[blocks.items.len - 1];
            const before = &blocks.items[blocks.items.len - 2];
            if (before.sum / before.count <= last.sum / last.count) break;
            before.sum += last.sum;
            before.count += last.count;
            _ = blocks.pop();
        }
    }
    for (blocks.items, 0..) |block, block_index| {
        const end = if (block_index + 1 < blocks.items.len) blocks.items[block_index + 1].first else column.len;
        const value = block.sum / block.count;
        for (block.first..end) |position| work.items.items[column[position]].top = value + offsets[position];
    }
}

/// Each edge's points, through its chain; each box side's arrows spread over
/// it in the order of where they go, so two never meet on it.
fn routeEdges(
    allocator: Allocator,
    work: *LaneWork,
    nodes: []Node,
    lane_edges: []Edge,
    first_edge: u16,
    column_x: []const f32,
    content_top: f32,
    metrics: Metrics,
) Allocator.Error!void {
    // Port heights: per link end on a box, spread along that side.
    const left_port = try allocator.alloc(f32, work.links.items.len);
    defer allocator.free(left_port);
    const right_port = try allocator.alloc(f32, work.links.items.len);
    defer allocator.free(right_port);
    for (work.links.items, 0..) |link, index| {
        left_port[index] = content_top + work.anchorY(link.left);
        right_port[index] = content_top + work.anchorY(link.right);
    }
    var side: std.ArrayList(u32) = .empty;
    defer side.deinit(allocator);
    const Context = struct {
        work: *LaneWork,
        on_left: bool,
        fn less(context: @This(), a: u32, b: u32) bool {
            const links = context.work.links.items;
            const other_a = if (context.on_left) links[a].left else links[a].right;
            const other_b = if (context.on_left) links[b].left else links[b].right;
            const ya = context.work.anchorY(other_a);
            const yb = context.work.anchorY(other_b);
            if (ya != yb) return ya < yb;
            return links[a].edge < links[b].edge;
        }
    };
    for (work.items.items, 0..) |item, item_index| {
        if (item.kind != .node) continue;
        const rect = nodes[item.node].rect;
        for ([_]bool{ true, false }) |on_left| {
            side.clearRetainingCapacity();
            for (work.links.items, 0..) |link, index| {
                if (on_left and link.right == item_index) try side.append(allocator, @intCast(index));
                if (!on_left and link.left == item_index) try side.append(allocator, @intCast(index));
            }
            std.mem.sort(u32, side.items, Context{ .work = work, .on_left = on_left }, Context.less);
            const slots: f32 = @floatFromInt(side.items.len + 1);
            for (side.items, 0..) |link_index, position| {
                const y = rect.y + rect.h * @as(f32, @floatFromInt(position + 1)) / slots;
                if (on_left) right_port[link_index] = y else left_port[link_index] = y;
            }
        }
    }

    // The chain of links of each edge, in travel order, gives its points.
    var points: std.ArrayList(Point) = .empty;
    defer points.deinit(allocator);
    for (lane_edges, 0..) |*edge, local| {
        if (edge.self_loop) continue;
        const edge_index: u16 = first_edge + @as(u16, @intCast(local));
        points.clearRetainingCapacity();
        const from_column = nodes[edge.from].column;
        const to_column = nodes[edge.to].column;
        const forward = to_column > from_column;
        var column = from_column;
        while (column != to_column) {
            const next = if (forward) column + 1 else column - 1;
            const low = @min(column, next);
            // The link of this edge between `low` and `low + 1`.
            const link_index = findLink(work, edge_index, low) orelse break;
            const link = work.links.items[link_index];
            const leaving_y = if (forward) left_port[link_index] else right_port[link_index];
            const arriving_y = if (forward) right_port[link_index] else left_port[link_index];
            const leaving_x = if (forward) column_x[column + 1] - metrics.gutter else column_x[column];
            const arriving_x = if (forward) column_x[next] else column_x[next + 1] - metrics.gutter;
            if (points.items.len == 0) try points.append(allocator, .{ .x = leaving_x, .y = leaving_y });
            try points.append(allocator, .{ .x = arriving_x, .y = arriving_y });
            const arrived = work.items.items[if (forward) link.right else link.left];
            if (arrived.kind != .node) {
                // Straight through the column, inside the slot.
                const through_x = if (forward) column_x[next + 1] - metrics.gutter else column_x[next];
                try points.append(allocator, .{ .x = through_x, .y = arriving_y });
            }
            column = next;
        }
        edge.points = try allocator.dupe(Point, points.items);
    }

    // Arcs over a box: from its top, round, back into its top.
    var loop_count: std.ArrayList(u16) = .empty;
    defer loop_count.deinit(allocator);
    for (lane_edges) |*edge| {
        if (!edge.self_loop) continue;
        const rect = nodes[edge.from].rect;
        var nth: u16 = 0;
        for (lane_edges) |*other| {
            if (other == edge) break;
            if (other.self_loop and other.from == edge.from) nth += 1;
        }
        const start: Point = .{ .x = rect.x + rect.w * 0.62, .y = rect.y };
        const end: Point = .{ .x = rect.x + rect.w * 0.38, .y = rect.y };
        const lift = metrics.loop_height / 0.75;
        const loop_points = try allocator.alloc(Point, 4);
        loop_points[0] = start;
        loop_points[1] = .{ .x = start.x + grid * 2, .y = rect.y - lift };
        loop_points[2] = .{ .x = end.x - grid * 2, .y = rect.y - lift };
        loop_points[3] = end;
        edge.points = loop_points;
        const above = rect.y - metrics.loop_height - metrics.item_gap;
        edge.label.x = rect.x + @floor((rect.w - edge.label.w) / 2 / grid) * grid;
        edge.label.y = above - @as(f32, @floatFromInt(nth + 1)) * metrics.label_height - @as(f32, @floatFromInt(nth)) * metrics.item_gap;
    }
}

fn findLink(work: *const LaneWork, edge: u16, low_column: u16) ?usize {
    for (work.links.items, 0..) |link, index| {
        if (link.edge == edge and work.items.items[link.left].column == low_column) return index;
    }
    return null;
}

/// Samples per curve when an arrow is flattened to a polyline.
pub const curve_samples: usize = 12;

/// **The arrow as the polyline that is drawn**: each bend sampled
/// `curve_samples` times, a straight run as its two ends. Appends to `out`.
pub fn flatten(allocator: Allocator, edge: *const Edge, out: *std.ArrayList(Point)) Allocator.Error!void {
    if (edge.points.len == 0) return;
    if (edge.self_loop) {
        for (0..curve_samples * 2 + 1) |step| {
            const t = @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(curve_samples * 2));
            try out.append(allocator, cubic(edge.points[0], edge.points[1], edge.points[2], edge.points[3], t));
        }
        return;
    }
    try out.append(allocator, edge.points[0]);
    for (edge.points[0 .. edge.points.len - 1], edge.points[1..]) |from, to| {
        if (from.y == to.y) {
            try out.append(allocator, to);
            continue;
        }
        const half = (to.x - from.x) / 2;
        const control_a: Point = .{ .x = from.x + half, .y = from.y };
        const control_b: Point = .{ .x = to.x - half, .y = to.y };
        for (1..curve_samples + 1) |step| {
            const t = @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(curve_samples));
            try out.append(allocator, cubic(from, control_a, control_b, to, t));
        }
    }
}

fn cubic(a: Point, b: Point, c: Point, d: Point, t: f32) Point {
    const u = 1 - t;
    const wa = u * u * u;
    const wb = 3 * u * u * t;
    const wc = 3 * u * t * t;
    const wd = t * t * t;
    return .{ .x = wa * a.x + wb * b.x + wc * c.x + wd * d.x, .y = wa * a.y + wb * b.y + wc * c.y + wd * d.y };
}

/// What `overlaps` found.
pub const Overlaps = struct {
    /// Pairs of boxes, pills and titles that share area.
    boxes: usize = 0,
    /// Arrows that pass through a box or a pill not their own.
    crossings: usize = 0,

    pub fn total(self: Overlaps) usize {
        return self.boxes + self.crossings;
    }
};

/// **Everything that overlaps**: what the layout promises is never there. An
/// arrow may cross another arrow; it never runs through a box or a pill other
/// than its own ends and its own pill, and no two boxes, pills or titles share
/// a pixel.
pub fn overlaps(allocator: Allocator, graph: *const Graph) Allocator.Error!Overlaps {
    var found: Overlaps = .{};
    var rects: std.ArrayList(Rect) = .empty;
    defer rects.deinit(allocator);
    for (graph.nodes) |node| try rects.append(allocator, node.rect);
    for (graph.edges) |edge| try rects.append(allocator, edge.label);
    for (graph.lanes) |lane| try rects.append(allocator, lane.title);
    for (rects.items, 0..) |one, index| {
        for (rects.items[index + 1 ..]) |other| {
            if (one.intersects(other)) found.boxes += 1;
        }
    }
    var line: std.ArrayList(Point) = .empty;
    defer line.deinit(allocator);
    for (graph.edges, 0..) |*edge, edge_index| {
        line.clearRetainingCapacity();
        try flatten(allocator, edge, &line);
        for (rects.items, 0..) |rect, rect_index| {
            const node_count = graph.nodes.len;
            if (rect_index == edge.from or rect_index == edge.to) continue;
            if (rect_index == node_count + edge_index) continue;
            if (polylineEnters(line.items, rect)) found.crossings += 1;
        }
    }
    return found;
}

fn polylineEnters(line: []const Point, rect: Rect) bool {
    if (line.len == 0) return false;
    const inset: f32 = 0.5;
    const inner: Rect = .{ .x = rect.x + inset, .y = rect.y + inset, .w = rect.w - 2 * inset, .h = rect.h - 2 * inset };
    if (inner.w <= 0 or inner.h <= 0) return false;
    for (line[0 .. line.len - 1], line[1..]) |from, to| {
        if (segmentEnters(from, to, inner)) return true;
    }
    return false;
}

/// Liang–Barsky: whether the segment has any part strictly inside `rect`.
fn segmentEnters(from: Point, to: Point, rect: Rect) bool {
    var low: f32 = 0;
    var high: f32 = 1;
    const dx = to.x - from.x;
    const dy = to.y - from.y;
    const tests = [_][2]f32{
        .{ -dx, from.x - rect.x },
        .{ dx, rect.right() - from.x },
        .{ -dy, from.y - rect.y },
        .{ dy, rect.bottom() - from.y },
    };
    for (tests) |pair| {
        const p = pair[0];
        const q = pair[1];
        if (p == 0) {
            if (q <= 0) return false;
            continue;
        }
        const r = q / p;
        if (p < 0) {
            if (r > high) return false;
            low = @max(low, r);
        } else {
            if (r < low) return false;
            high = @min(high, r);
        }
    }
    return high - low > 1e-4;
}

test {
    _ = @import("state_graph_layout_tests.zig");
}
