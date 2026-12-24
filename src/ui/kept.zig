//! **A screen's rectangles, kept from one frame to the next** (docs/UI.md ->
//! "Lists"): a screen nobody touched is laid out once, and when one price of five
//! thousand changes, one row is laid out again.
//!
//! Three layers of it, each asked before the next one works:
//!
//! 1. nothing that is drawn changed: the nodes of the last frame are the nodes;
//! 2. something did: the screen's few widgets are walked again, and
//! 3. every row in sight whose own values, look and size are the same is moved,
//!    not made (`list_layout.zig`).
//!
//! A screen keeps this for two window sizes at once, since a picture may be taken
//! at another size than the player's.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const enlarge = @import("enlarge.zig");
const layout = @import("layout.zig");
const view_mod = @import("view.zig");
const data = @import("data.zig");

const World = world_mod.World;
const Entity = sparse_set.Entity;
const Node = layout.Node;

/// Everything a screen's nodes were made from.
const Key = struct {
    world: u64,
    view: u64,
    tables: u64,
    outside: u64,
    environment: u64,
    focus: Entity,
    is_design: bool,
    draws_templates: bool,
    is_stopped: bool,
};

/// One row, laid out at 0, 0: everything its nodes borrow is its own.
pub const Row = struct {
    arena: std.heap.ArenaAllocator,
    /// What it was made from (`list_layout.rowKey`).
    key: u64 = 0,
    nodes: []Node = &.{},
    height: f32 = 0,
    /// The pass that last drew it.
    pass: u64 = 0,
};

/// One list's rows for one window size.
pub const Shape = struct {
    allocator: std.mem.Allocator,
    rows: std.AutoHashMapUnmanaged(u32, *Row) = .empty,
    /// Rows that left the screen: their memory is the next ones'.
    spare: std.ArrayList(*Row) = .empty,
    /// Rows of different heights (a chat): each one's height and its top, in the
    /// list's order. A row nobody has seen yet has the height most rows have.
    heights: std.ArrayList(f32) = .empty,
    tops: std.ArrayList(f64) = .empty,
    /// The rows whose height is known, by identity.
    measured: std.AutoHashMapUnmanaged(u32, Measured) = .empty,
    /// What `heights` was made from, and what the measured rows look like.
    heights_key: u64 = 0,
    look: u64 = 0,

    pub const Measured = struct { revision: u32, height: f32 };

    pub fn deinit(self: *Shape) void {
        var live = self.rows.valueIterator();
        while (live.next()) |row| self.drop(row.*);
        for (self.spare.items) |row| self.drop(row);
        self.rows.deinit(self.allocator);
        self.spare.deinit(self.allocator);
        self.heights.deinit(self.allocator);
        self.tops.deinit(self.allocator);
        self.measured.deinit(self.allocator);
        self.* = undefined;
    }

    fn drop(self: *Shape, row: *Row) void {
        row.arena.deinit();
        self.allocator.destroy(row);
    }

    /// The place for a row, emptied: its own when it had one.
    pub fn open(self: *Shape, identity: u32) error{OutOfMemory}!*Row {
        const place = try self.rows.getOrPut(self.allocator, identity);
        if (!place.found_existing) {
            errdefer self.rows.removeByPtr(place.key_ptr);
            place.value_ptr.* = self.spare.pop() orelse blk: {
                const made = try self.allocator.create(Row);
                made.* = .{ .arena = .init(self.allocator) };
                break :blk made;
            };
        }
        const row = place.value_ptr.*;
        _ = row.arena.reset(.retain_capacity);
        row.nodes = &.{};
        row.key = 0;
        return row;
    }

    /// Let go of the rows this pass did not draw, once they are many more than
    /// the ones it did: scrolling a little back finds them still made.
    pub fn sweep(self: *Shape, pass: u64, drawn: usize) error{OutOfMemory}!void {
        if (self.rows.count() <= drawn * 3 + 16) return;
        try self.spare.ensureUnusedCapacity(self.allocator, self.rows.count());
        var gone: std.ArrayList(u32) = .empty;
        defer gone.deinit(self.allocator);
        var live = self.rows.iterator();
        while (live.next()) |entry| {
            if (entry.value_ptr.*.pass != pass) try gone.append(self.allocator, entry.key_ptr.*);
        }
        for (gone.items) |identity| {
            const row = self.rows.fetchRemove(identity).?.value;
            if (self.spare.items.len < drawn + 8) self.spare.appendAssumeCapacity(row) else self.drop(row);
        }
    }
};

pub const Kept = struct {
    allocator: std.mem.Allocator,
    width: u32 = 0,
    height: u32 = 0,
    key: ?Key = null,
    /// Moves with every pass, so the rows it drew are told from the others.
    pass: u64 = 0,
    /// This size is the player's own window: what it finds of the scrolling is
    /// what the input goes by.
    leads: bool = true,
    /// How much larger than it was made the screen is shown in this window.
    larger: enlarge.Found = .{},
    /// What the nodes borrow, and what only the pass itself needed: both kept, so
    /// a screen that moves every frame asks for no memory once it is warm.
    arena: std.heap.ArenaAllocator,
    working: std.heap.ArenaAllocator,
    nodes: std.ArrayList(Node) = .empty,
    /// The caret among them: it comes and goes with no layout for it.
    caret: ?Caret = null,
    shapes: std.AutoArrayHashMapUnmanaged(Entity, *Shape) = .empty,

    pub const Caret = struct { index: usize, color: layout.Color };

    pub fn init(allocator: std.mem.Allocator) Kept {
        return .{ .allocator = allocator, .arena = .init(allocator), .working = .init(allocator) };
    }

    pub fn deinit(self: *Kept) void {
        for (self.shapes.values()) |shape| {
            shape.deinit();
            self.allocator.destroy(shape);
        }
        self.shapes.deinit(self.allocator);
        self.nodes.deinit(self.allocator);
        self.arena.deinit();
        self.working.deinit();
        self.* = undefined;
    }

    pub fn shapeOf(self: *Kept, list: Entity) error{OutOfMemory}!*Shape {
        if (self.shapes.get(list)) |shape| return shape;
        const shape = try self.allocator.create(Shape);
        shape.* = .{ .allocator = self.allocator };
        self.shapes.put(self.allocator, list, shape) catch |err| {
            self.allocator.destroy(shape);
            return err;
        };
        return shape;
    }
};

/// **The nodes of a screen as it is now**, from the last frame when nothing that
/// is drawn changed. They stay as they are until this is called again for the
/// same window size.
///
/// `options.view` says what the player is doing and is where the nodes are kept;
/// `options.environment` moves when the theme, the strings or the fonts change.
/// `leads` is for the player's own window (`Kept.leads`).
pub fn nodes(
    allocator: std.mem.Allocator,
    world: *const World,
    options: layout.Options,
    leads: bool,
) error{OutOfMemory}![]const Node {
    const view = options.view.?;
    const kept = try keptFor(view, options.width, options.height);
    kept.leads = leads;
    var key = try keyOf(allocator, world, options);
    if (kept.key) |held| if (std.meta.eql(held, key)) {
        view.stats.unchanged += 1;
        return blinking(kept, view);
    };
    kept.key = null;
    kept.pass += 1;
    kept.caret = null;
    kept.nodes.clearRetainingCapacity();
    _ = kept.arena.reset(.retain_capacity);
    _ = kept.working.reset(.retain_capacity);
    var full = options;
    if (options.enlarge) |ask| {
        kept.larger = try ask.call(ask.ctx, &options, kept.larger);
        full.enlarged = kept.larger.larger;
        // Whoever was asked may have made the screen ready for that.
        key = try keyOf(allocator, world, options);
    }
    full.kept = kept;
    full.outside_hash = key.outside;
    full.arena = kept.arena.allocator();
    full.working = kept.working.allocator();
    try layout.layout(allocator, world, full, &kept.nodes);
    view.stats.passes += 1;
    // The pass itself may have moved the view (a chat followed its last line):
    // that is what these nodes show.
    key.view = view.revision;
    kept.key = key;
    return blinking(kept, view);
}

/// The nodes, with the caret there or not as this frame has it.
fn blinking(kept: *Kept, view: *const view_mod.View) []const Node {
    if (kept.caret) |caret| kept.nodes.items[caret.index].color = if (view.showsCaret()) caret.color else .{ 0, 0, 0, 0 };
    return kept.nodes.items;
}

/// The nodes kept for this size, taking the place of the other size's last used
/// when there is none.
fn keptFor(view: *view_mod.View, width: u32, height: u32) error{OutOfMemory}!*Kept {
    for (view.kept, 0..) |held, index| {
        const kept = held orelse continue;
        if (kept.width != width or kept.height != height) continue;
        // The last one used is first, so it is the other one that is given up.
        std.mem.swap(?*Kept, &view.kept[0], &view.kept[index]);
        return view.kept[0].?;
    }
    if (view.kept[1]) |old| {
        old.deinit();
        view.allocator.destroy(old);
        view.kept[1] = null;
    }
    const made = try view.allocator.create(Kept);
    made.* = .init(view.allocator);
    made.width = width;
    made.height = height;
    view.kept[1] = view.kept[0];
    view.kept[0] = made;
    return made;
}

fn keyOf(allocator: std.mem.Allocator, world: *const World, options: layout.Options) error{OutOfMemory}!Key {
    const view = options.view.?;
    return .{
        .world = world.write_revision,
        .view = view.revision,
        .tables = tablesHash(world, options.data),
        .outside = try view.outside.hash(allocator, .{
            .world = world,
            .outside = options.outside,
            .strings = options.strings,
            .environment = options.environment,
        }),
        .environment = options.environment,
        .focus = options.focus,
        .is_design = options.is_design,
        .draws_templates = options.draws_templates,
        .is_stopped = options.is_stopped,
    };
}

/// The state of every table a list of this screen shows, or a tooltip looks in.
fn tablesHash(world: *const World, store: ?*const data.Store) u64 {
    const tables = store orelse return 0;
    var hasher = std.hash.Wyhash.init(3);
    for (world.entitiesWith(layout.List)) |entity| {
        const list = world.getComponent(entity, layout.List) orelse continue;
        hashTable(&hasher, tables.find(list.getItems()));
    }
    for (world.entitiesWith(components.Tooltip)) |entity| {
        const tooltip = world.getComponent(entity, components.Tooltip) orelse continue;
        if (tooltip.items_len != 0) hashTable(&hasher, tables.find(tooltip.getItems()));
        if (tooltip.compare_len != 0) hashTable(&hasher, tables.find(tooltip.getCompare()));
    }
    return hasher.final();
}

pub fn hashTable(hasher: *std.hash.Wyhash, found: ?*const data.Set) void {
    const set = found orelse return hasher.update("-");
    hasher.update(std.mem.asBytes(&@intFromPtr(set)));
    hasher.update(std.mem.asBytes(&set.revision));
}

test {
    _ = @import("kept_tests.zig");
}
