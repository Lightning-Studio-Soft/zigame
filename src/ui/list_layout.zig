//! **A list's rows as rectangles** (docs/UI.md -> "Lists"): only the ones in
//! sight, each its template with its own values, and each made again only when
//! something it shows has changed.
//!
//! Rows of one height are where their place says: the first in sight is a
//! division away in a list of any length. Rows as tall as their words (a chat,
//! whose template's height is `fit`) are measured when they are first seen, and
//! until then are taken to be as tall as most; the row at the top of what is seen
//! stays where it is while the ones above it turn out taller or shorter.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const ui_common = @import("../components/ui_common.zig");
const theme_mod = @import("theme.zig");
const layout = @import("layout.zig");
const look_mod = @import("look.zig");
const view_mod = @import("view.zig");
const kept_mod = @import("kept.zig");
const motions_mod = @import("motions.zig");
const data = @import("data.zig");
const words = @import("words.zig");
const strings_mod = @import("strings.zig");
const tips = @import("tips.zig");
const carry = @import("carry.zig");
const carry_layout = @import("carry_layout.zig");

const Entity = sparse_set.Entity;
const Node = layout.Node;
const Pass = layout.Pass;
const Rect = layout.Rect;
const List = components.List;
const Error = Pass.Error;

/// How much the look of a chosen row, and of one under the pointer, shows of the
/// theme's accent and of its words' colour when no style says.
const selected_share: f32 = 0.35;
const hover_share: f32 = 0.08;
/// The air on both sides of a table's cell, pixels at 1080p.
const cell_air: f32 = 8;
/// How tall a line of a table's header is, in sizes of its words.
const header_line: f32 = 1.3;
/// The most rows a list shows that is in a row itself: it is there once for every row.
const max_inner_rows: usize = 100;

/// The rows' room, and what goes where in it.
const Plan = struct {
    area: Rect,
    list: *const List,
    /// Cells side by side, how big one is, and what is between two; whole pixels.
    across: usize = 1,
    cell: [2]f32 = .{ 0, 0 },
    gap: f32 = 0,
    /// The first cell's left, from the area's.
    left: f32 = 0,
    /// Every row is as tall as what is in it.
    is_varying: bool = false,
    /// A row's height and the gap before they were whole pixels.
    exact: [2]f32 = .{ 0, 0 },

    /// Rows that fill their room exactly do so at any window size: what rounding put on
    /// top of each is taken off again, or the last one would need a scroll bar.
    fn settle(self: *Plan, count: usize) void {
        if (self.is_varying or count == 0 or self.total(count) <= self.area.h) return;
        const many: f32 = @floatFromInt(self.lines(count));
        if (many * (self.exact[0] + self.exact[1]) - self.exact[1] > self.area.h + 1) return;
        self.cell[1] = @max(@floor((self.area.h - self.gap * (many - 1)) / many), 1);
    }

    fn pitch(self: *const Plan) f64 {
        return @max(self.cell[1] + self.gap, 1);
    }

    fn lines(self: *const Plan, count: usize) usize {
        return (count + self.across - 1) / self.across;
    }

    /// How tall `count` rows of one height are.
    fn total(self: *const Plan, count: usize) f64 {
        const many: f64 = @floatFromInt(self.lines(count));
        return if (count == 0) 0 else many * self.pitch() - self.gap;
    }

    fn cellLeft(self: *const Plan, position: usize) f32 {
        const column: f32 = @floatFromInt(position % self.across);
        return self.area.x + self.left + column * (self.cell[0] + self.gap);
    }
};

/// The rows and the header of the list whose node is `index`.
///
/// **A list in a list's row, or in a tooltip, is only looked at.** It is there once for
/// every row, so nothing is kept for it between two frames: how far it is scrolled, which
/// row is chosen and which has the focus are of the list it stands in. As much of it shows
/// as its box has room for, and one level of it, or a file of a few lines would ask for
/// millions of rows.
pub fn layoutList(pass: *Pass, entity: Entity, index: usize, depth: u16) Error!void {
    if (depth + 1 >= layout.max_depth or pass.within > 1) return;
    const is_inner = pass.within != 0;
    const list = pass.world.getComponent(entity, List) orelse return;
    const options = pass.options;
    const template = templateOf(pass, entity);
    const set: ?*const data.Set = if (options.data) |store| store.find(list.getItems()) else null;
    const content = pass.out.items[index].content;
    const head = headerHeight(pass, list);
    var area = content;
    area.y += head;
    area.h = @max(area.h - head, 0);

    const view = options.view orelse return drawDesign(pass, entity, list, template, index, depth, content, area);
    const kept = options.kept orelse return drawDesign(pass, entity, list, template, index, depth, content, area);
    if (set == null and options.draws_templates) return drawDesign(pass, entity, list, template, index, depth, content, area);

    // The room of a list that takes rows between its own.
    const room: carry.Answer = if (is_inner) .none else carry_layout.answerOf(pass, entity, null, 0);
    if (room != .none) carry_layout.mark(pass, &pass.out.items[index], room, list.getStyle(), view.wanted.is(.{ .entity = entity }));

    const held = try heldOf(pass, view, entity, list, set, template);
    const motions = try movesOf(pass, entity, held, set);
    const count = held.order.items.len;
    const shape = try shapeOf(pass, kept, entity);

    const bar = barRoom(pass);
    var plan = planRows(pass, list, template, area);
    plan.settle(count);
    var tall = try totalHeight(pass, &plan, held, shape, set);
    if (tall > area.h + 0.5 and !plan.is_varying) {
        plan = planFor(pass, list, template, narrower(area, bar));
        tall = plan.total(count);
    }
    area = plan.area;
    if (head > 0) try addHeader(pass, entity, list, held, index, depth, .{ .x = area.x, .y = content.y, .w = area.w, .h = head });
    if (count == 0) return addEmpty(pass, entity, list, index, depth, area);

    var run = Rows{
        .pass = pass,
        .entity = entity,
        .list = list,
        .template = template,
        .view = view,
        .held = held,
        .shape = shape,
        .set = set.?,
        .motions = motions,
        .plan = &plan,
        .key = rowKeyBase(pass, entity, list, held, &plan),
        .stamp = kept.pass,
    };
    const offset = try run.settle(tall, kept.leads and !is_inner);
    try run.draw(index, depth, offset);
    if (is_inner) return;
    try shape.sweep(kept.pass, run.drawn);
    if (plan.is_varying) tall = run.measuredHeight();
    if (tall > area.h + 0.5) {
        try pass.addBar(entity, index, depth, .{ .x = area.right(), .y = area.y, .w = bar, .h = area.h }, &held.scroll, true);
    }
}

/// What is known of a list, its rows in order: the screen's own, or for one that is only
/// looked at another each time.
fn heldOf(pass: *Pass, view: *view_mod.View, entity: Entity, list: *const List, set: ?*const data.Set, template: ?Entity) Error!*view_mod.ListView {
    const is_inner = pass.within != 0;
    const held = if (is_inner) try pass.working.create(view_mod.ListView) else try view.listOf(entity);
    if (is_inner) held.* = .{ .allocator = pass.working };
    if (try held.sync(set, list, &pass.scope)) view.stats.orders += 1;
    const all = held.order.items;
    if (is_inner and all.len > max_inner_rows) {
        if (list.follow) std.mem.copyForwards(u32, all[0..max_inner_rows], all[all.len - max_inner_rows ..]);
        held.order.shrinkRetainingCapacity(max_inner_rows);
    }
    rememberTemplate(pass, list, held, template);
    return held;
}

/// A list's rows as they were made: kept with the screen, or with the row they are in, whose
/// nodes borrow from them.
fn shapeOf(pass: *Pass, kept: *kept_mod.Kept, entity: Entity) Error!*kept_mod.Shape {
    if (pass.within == 0) return kept.shapeOf(entity);
    const shape = try pass.arena.create(kept_mod.Shape);
    shape.* = .{ .allocator = pass.arena };
    return shape;
}

/// What a scroll bar takes from the rows. A list that is only looked at has none.
fn barRoom(pass: *Pass) f32 {
    return if (pass.within == 0) pass.barRoom() else 0;
}

/// The screen's movements, for a list with something in its rows that moves: only there are
/// rows told from new ones.
fn movesOf(pass: *Pass, entity: Entity, held: *const view_mod.ListView, set: ?*const data.Set) Error!?*motions_mod.Motions {
    if (!held.moves or set == null or pass.within != 0) return null;
    const motions = pass.moves orelse return null;
    try motions.meetList(pass.options.view.?.allocator, entity, set.?.next_identity);
    return motions;
}

/// The list `entity` is in the row of, if it is in one.
pub fn listAround(world: *const layout.World, entity: Entity) ?Entity {
    var at = world.getParent(entity) orelse return null;
    for (0..layout.max_depth) |_| {
        if (world.hasComponent(at, List)) return at;
        at = world.getParent(at) orelse return null;
    }
    return null;
}

/// The widget drawn for every row: the first one under the list.
fn templateOf(pass: *Pass, entity: Entity) ?Entity {
    for (pass.world.getChildren(entity) orelse return null) |child| {
        if (layout.kindOf(pass.world, child) != null) return child;
    }
    return null;
}

/// Hash the template again when the screen's world was written to.
fn rememberTemplate(pass: *Pass, list: *const List, held: *view_mod.ListView, template: ?Entity) void {
    const entity = template orelse sparse_set.null_entity;
    const seen = view_mod.TemplateSeen{ .world = pass.world.write_revision, .environment = pass.options.environment };
    if (held.template == entity) if (held.template_seen) |known| {
        if (std.meta.eql(known, seen)) return;
    };
    var hasher = std.hash.Wyhash.init(4);
    if (template) |found| view_mod.hashTree(pass.world, found, &hasher, 0);
    held.template = entity;
    held.template_hash = hasher.final();
    held.template_seen = seen;
    var places = Places{ .strings = pass.options.strings };
    if (template) |found| places.look(pass.world, found, 0);
    for (list.getColumns()) |*column| places.note(column.getValue());
    held.uses_index = places.found;
    held.moves = places.moves;
    held.has_inner = places.has_list;
}

/// Whether anything in a template shows its row's place, whether anything moves, and
/// whether there is a list in it.
const Places = struct {
    strings: ?*const strings_mod.Table,
    found: bool = false,
    moves: bool = false,
    has_list: bool = false,

    fn look(self: *Places, world: *const layout.World, entity: Entity, depth: usize) void {
        if (depth > layout.max_depth) return;
        if (world.hasComponent(entity, components.Motion)) self.moves = true;
        if (world.hasComponent(entity, List)) self.has_list = true;
        view_mod.forEachLine(world, entity, self, note);
        for (world.getChildren(entity) orelse &.{}) |child| self.look(world, child, depth + 1);
    }

    fn note(self: *Places, line: []const u8) void {
        if (std.mem.indexOf(u8, strings_mod.spoken(self.strings, line), "index") != null) self.found = true;
    }
};

/// Whether the keys and a pad come to a row with nothing in it to press: nobody chooses a
/// row of this list, and every one says something of itself or has a menu.
fn isTold(pass: *const Pass, entity: Entity, list: *const List) bool {
    const is_carrying = if (pass.options.view) |view| view.carried != null else false;
    return list.select == .none and tips.isTeller(pass.world, entity, is_carrying);
}

/// What every row of the list is made from; a row adds its own (`Rows.keyOf`).
fn rowKeyBase(pass: *Pass, entity: Entity, list: *const List, held: *const view_mod.ListView, plan: *const Plan) u64 {
    var hasher = std.hash.Wyhash.init(5);
    const options = pass.options;
    // What a tick box or a slider of a row holds is with the screen (`values.zig`).
    const values_revision = if (options.view) |view| view.values.rows_revision else 0;
    const numbers = [_]u64{ held.template_hash, options.environment, options.outside_hash, @as(u32, @bitCast(pass.scale)), values_revision };
    hasher.update(std.mem.asBytes(&numbers));
    hasher.update(std.mem.asBytes(&plan.cell));
    hasher.update(list.getRowStyle());
    hasher.update(&.{ @intFromBool(list.takesPress()), @backingInt(list.layout), @intFromBool(plan.is_varying), @intFromBool(isTold(pass, entity, list)) });
    for (list.getColumns()) |*column| hasher.update(std.mem.asBytes(column));
    if (held.has_inner) if (options.data) |tables| hashInner(pass.world, tables, held.template, &hasher, 0);
    return hasher.final();
}

/// What the tables hold that the lists in a template show.
fn hashInner(world: *const layout.World, tables: *const data.Store, entity: Entity, hasher: *std.hash.Wyhash, depth: usize) void {
    if (depth > layout.max_depth) return;
    if (world.getComponent(entity, List)) |list| kept_mod.hashTable(hasher, tables.find(list.getItems()));
    for (world.getChildren(entity) orelse &.{}) |child| hashInner(world, tables, child, hasher, depth + 1);
}

/// The rows' room while nobody knows whether they all fit. Rows as tall as their
/// words leave the scroll bar its room from the start: the words would break
/// somewhere else the moment it came, and every row be another height.
fn planRows(pass: *Pass, list: *const List, template: ?Entity, area: Rect) Plan {
    const plan = planFor(pass, list, template, area);
    return if (plan.is_varying) planFor(pass, list, template, narrower(area, barRoom(pass))) else plan;
}

fn narrower(area: Rect, bar: f32) Rect {
    return .{ .x = area.x, .y = area.y, .w = @max(area.w - bar, 0), .h = area.h };
}

/// How the rows go in `area`.
fn planFor(pass: *Pass, list: *const List, template: ?Entity, area: Rect) Plan {
    const scale = pass.scale;
    var plan = Plan{ .area = area, .list = list, .gap = @round(@max(list.gap, 0) * scale) };
    const box = if (template) |entity| layout.boxOf(pass.world, entity).? else layout.Box{ .size = .{ 100, 0 }, .width_mode = .percent };
    const authored = if (box.size[1] > 0) box.size[1] else pass.options.theme.button_height;
    var tall = if (list.row_height > 0) list.row_height * scale else switch (box.height_mode) {
        .pixels, .fit, .fill => authored * scale,
        .percent => area.h * box.size[1] / 100,
    };
    plan.is_varying = list.row_height <= 0 and box.height_mode == .fit and list.layout == .list;
    if (!std.math.isFinite(tall)) tall = 0;
    plan.cell = .{ area.w, std.math.clamp(@round(tall), 1, layout.max_coordinate) };
    const gap = @max(list.gap, 0) * scale;
    plan.exact = .{ tall, gap };
    if (list.layout != .grid) return plan;

    const exact_wide = switch (box.width_mode) {
        .pixels, .fit, .fill => (if (box.size[0] > 0) box.size[0] else authored) * scale,
        .percent => area.w * box.size[0] / 100,
    };
    var wide = @round(exact_wide);
    // As many as fit side by side at 1080p do at any window size: whole pixels take up to
    // one from the room, and put up to a half on every cell.
    plan.across = if (list.across > 0) @intCast(@min(list.across, layout.max_across)) else layout.fitting(area.w + 1, exact_wide, gap, @intCast(layout.max_across));
    const beside: f32 = @floatFromInt(plan.across);
    const share = @floor((area.w - plan.gap * (beside - 1)) / beside);
    const is_shared = list.across > 0 and (box.width_mode == .percent or box.width_mode == .fill);
    if (is_shared or (list.across <= 0 and plan.across > 1 and wide > share)) wide = share;
    plan.cell[0] = std.math.clamp(wide, 1, layout.max_coordinate);
    const many: f32 = @floatFromInt(plan.across);
    plan.left = @round(@max(area.w - many * plan.cell[0] - (many - 1) * plan.gap, 0) / 2);
    return plan;
}

/// How tall the rows are together.
fn totalHeight(pass: *Pass, plan: *const Plan, held: *view_mod.ListView, shape: *kept_mod.Shape, set: ?*const data.Set) Error!f64 {
    const count = held.order.items.len;
    if (!plan.is_varying) return plan.total(count);
    try syncHeights(pass, plan, held, shape, set);
    return if (count == 0) 0 else shape.tops.items[count] - plan.gap;
}

/// The heights of rows that are as tall as their words, in the list's order: the
/// measured ones, and a guess for the rest.
fn syncHeights(pass: *Pass, plan: *const Plan, held: *const view_mod.ListView, shape: *kept_mod.Shape, set: ?*const data.Set) Error!void {
    const count = held.order.items.len;
    var hasher = std.hash.Wyhash.init(6);
    const base = [_]u64{ held.template_hash, pass.options.environment, pass.options.outside_hash, @as(u32, @bitCast(pass.scale)), @as(u32, @bitCast(plan.cell[0])) };
    hasher.update(std.mem.asBytes(&base));
    const look = hasher.final();
    if (shape.look != look) {
        // Another width or another font breaks every line somewhere else.
        shape.measured.clearRetainingCapacity();
        shape.look = look;
        shape.heights_key = 0;
    }
    const order = [_]u64{ look, held.order_revision, held.order_key };
    const key = @max(std.hash.Wyhash.hash(7, std.mem.asBytes(&order)), 1);
    if (shape.heights_key == key) return;
    try shape.heights.resize(shape.allocator, count);
    try shape.tops.resize(shape.allocator, count + 1);
    var sum: f64 = 0;
    var many: f64 = 0;
    var known = shape.measured.valueIterator();
    while (known.next()) |row| {
        sum += row.height;
        many += 1;
    }
    const guess: f32 = if (many > 0) @floatCast(@round(sum / many)) else plan.cell[1];
    for (held.order.items, shape.heights.items) |place, *height| {
        const row = &set.?.rows.items[place];
        const measured = shape.measured.get(row.identity);
        height.* = if (measured != null and measured.?.revision == row.revision) measured.?.height else guess;
    }
    sumTops(shape, plan.gap, 0);
    shape.heights_key = key;
}

/// Every row's top from the heights before it, from `first` on.
fn sumTops(shape: *kept_mod.Shape, gap: f32, first: usize) void {
    var top: f64 = if (first == 0) 0 else shape.tops.items[first];
    for (shape.heights.items[first..], first..) |height, position| {
        shape.tops.items[position] = top;
        top += @as(f64, height) + gap;
    }
    shape.tops.items[shape.heights.items.len] = top;
}

/// The rows of one list being laid out.
const Rows = struct {
    pass: *Pass,
    entity: Entity,
    list: *const List,
    template: ?Entity,
    view: *view_mod.View,
    held: *view_mod.ListView,
    shape: *kept_mod.Shape,
    set: *const data.Set,
    /// While something in a row moves.
    motions: ?*motions_mod.Motions,
    plan: *const Plan,
    key: u64,
    stamp: u64,
    drawn: usize = 0,

    fn count(self: *const Rows) usize {
        return self.held.order.items.len;
    }

    fn rowAt(self: *const Rows, position: usize) *const data.Row {
        return &self.set.rows.items[self.held.order.items[position]];
    }

    /// A row's top, from the first one's.
    fn topOf(self: *const Rows, position: usize) f64 {
        if (self.plan.is_varying) return self.shape.tops.items[position];
        const line: f64 = @floatFromInt(position / self.plan.across);
        return line * self.plan.pitch();
    }

    fn heightOf(self: *const Rows, position: usize) f32 {
        return if (self.plan.is_varying) self.shape.heights.items[position] else self.plan.cell[1];
    }

    /// How tall rows as tall as their words are together, as far as is known.
    fn measuredHeight(self: *const Rows) f64 {
        return self.shape.tops.items[self.count()] - self.plan.gap;
    }

    /// The first row of the line that is `offset` down.
    fn firstAt(self: *const Rows, offset: f64) usize {
        const many = self.count();
        if (!(offset > 0) or many == 0) return 0;
        if (!self.plan.is_varying) {
            const line: usize = @intFromFloat(@min(@floor((offset + self.plan.gap) / self.plan.pitch()), 1e9));
            return @min(line * self.plan.across, (many - 1) / self.plan.across * self.plan.across);
        }
        // The last row whose top is not past it.
        var low: usize = 0;
        var high: usize = many;
        while (low + 1 < high) {
            const middle = low + (high - low) / 2;
            if (self.shape.tops.items[middle] <= offset) low = middle else high = middle;
        }
        return low;
    }

    /// **How far the list is scrolled**, in this window's pixels: after rows came
    /// or went the row at the top of what is seen is still there, a list that
    /// follows its end is at it, and rows seen for the first time have been
    /// measured.
    fn settle(self: *Rows, given_height: f64, leads: bool) Error!f64 {
        const scale: f64 = self.pass.scale;
        const held = self.held;
        const before = held.scroll;
        var scroll = before;
        const room: f64 = self.plan.area.h;
        const follows = self.list.follow and held.follows;
        scroll.measure(given_height / scale, room / scale);
        if (follows) {
            if (before.room == 0) scroll.jump(scroll.limit()) else if (leads) scroll.to(scroll.limit());
        } else if ((held.is_adrift or !leads) and held.anchor != 0 and before.offset > 0) {
            if (held.positionOf(self.set, held.anchor)) |position| {
                scroll.place(self.topOf(position) / scale + held.anchor_by, before.target - before.offset);
            }
        }

        if (leads and held.wanted != 0) {
            // Until it is there: a row nobody measured yet may turn out elsewhere.
            if (held.positionOf(self.set, held.wanted)) |position| {
                const top = self.topOf(position) / scale;
                scroll.reveal(top, top + self.heightOf(position) / scale, self.plan.cell[1] / scale / 2);
            } else held.wanted = 0;
        }

        if (self.plan.is_varying) {
            // Measuring what is in sight can bring other rows into sight; each
            // turn measures at least one more, and a screen holds only so many.
            for (0..64) |_| {
                const offset = scroll.offset * scale;
                const first = self.firstAt(offset);
                const still = self.firstKnown(first, offset + room);
                const by = offset - self.topOf(still);
                if (!try self.measureFrom(first, offset + room)) break;
                const still_going = scroll.target - scroll.offset;
                scroll.measure(self.measuredHeight() / scale, room / scale);
                if (follows and still_going == 0) {
                    scroll.jump(scroll.limit());
                } else {
                    scroll.place((self.topOf(still) + by) / scale, still_going);
                    if (follows) scroll.to(scroll.limit());
                }
            }
        }

        const offset = scroll.offset * scale;
        if (!leads) return offset;
        held.scroll = scroll;
        held.is_adrift = false;
        if (!scroll.isMoving()) held.wanted = 0;
        const first = self.firstAt(offset);
        held.anchor = self.rowAt(first).identity;
        held.anchor_by = (offset - self.topOf(first)) / scale;
        held.geometry = .{
            .count = self.count(),
            .across = self.plan.across,
            .pitch = self.plan.pitch() / scale,
            .line_height = self.plan.cell[1] / self.pass.scale,
        };
        if (scroll.offset != before.offset or scroll.target != before.target) self.view.touch();
        return offset;
    }

    /// The row in sight that must not move while others are measured: the first
    /// one whose height is known, so a row that comes in from above grows upwards.
    fn firstKnown(self: *const Rows, first: usize, bottom: f64) usize {
        var position = first;
        while (position < self.count() and self.topOf(position) < bottom) : (position += 1) {
            const row = self.rowAt(position);
            const measured = self.shape.measured.get(row.identity) orelse continue;
            if (measured.revision == row.revision) return position;
        }
        return first;
    }

    /// Lay out the rows from `first` down to `bottom` and take their heights.
    /// True when one was not what it was taken to be.
    fn measureFrom(self: *Rows, first: usize, bottom: f64) Error!bool {
        var position = first;
        var changed: ?usize = null;
        var top = self.topOf(first);
        while (position < self.count() and top < bottom) : (position += 1) {
            const row = self.rowAt(position);
            const made = try self.make(position);
            try self.shape.measured.put(self.shape.allocator, row.identity, .{ .revision = row.revision, .height = made.height });
            const height = &self.shape.heights.items[position];
            if (height.* != made.height) {
                height.* = made.height;
                if (changed == null) changed = position;
            }
            top += @as(f64, height.*) + self.plan.gap;
        }
        const from = changed orelse return false;
        sumTops(self.shape, self.plan.gap, from);
        return true;
    }

    /// Put the rows in sight into the pass's nodes.
    fn draw(self: *Rows, list_index: usize, depth: u16, offset: f64) Error!void {
        const pass = self.pass;
        const area = self.plan.area;
        // The ring of a row at the very edge is not cut in half.
        const spill = @round(pass.options.theme.focus_ring * pass.scale);
        const clip = layout.seenThrough(pass.clip, area.inset(-spill, -spill).meet(pass.out.items[list_index].rect));
        const bottom = offset + area.h;
        var position = self.firstAt(offset);
        while (position < self.count()) : (position += 1) {
            const top = self.topOf(position);
            if (top >= bottom) break;
            const row = try self.make(position);
            const base = pass.out.items.len;
            const dx = self.plan.cellLeft(position);
            const dy: f32 = @floatCast(@as(f64, area.y) + @round(top - offset));
            try pass.out.ensureUnusedCapacity(pass.allocator, row.nodes.len);
            for (row.nodes) |*node| {
                var placed = node.moved(dx, dy);
                placed.parent = if (node.parent) |parent| base + parent else list_index;
                placed.depth += depth;
                placed.clip = if (placed.clip) |inner| clip.meet(inner) else clip;
                // (What is in a list in the row has its place there.)
                if (placed.list == self.entity) placed.row_index = @intCast(position);
                pass.out.appendAssumeCapacity(placed);
            }
            self.drawn += 1;
        }
    }

    /// What the row at `position` is doing as a whole.
    fn statesOf(self: *const Rows, row: *const data.Row, answer: carry.Answer) theme_mod.States {
        var states: theme_mod.States = .empty;
        if (self.pass.within != 0) return states;
        const identity = row.identity;
        const spot = view_mod.Spot{ .entity = self.entity, .row = identity };
        if (carry_layout.stateOf(answer)) |state| states.insert(state);
        if (self.held.isSelected(identity)) states.insert(.selected);
        if (self.view.hover_row.is(spot)) states.insert(.hover);
        if (self.view.pressed.is(spot)) states.insert(.pressed);
        if (self.pass.options.focus == self.entity and self.view.focus_row == identity) states.insert(.focus);
        return states;
    }

    fn keyOf(self: *const Rows, row: *const data.Row, position: usize, states: theme_mod.States, answer: carry.Answer) u64 {
        const view = self.view;
        var hasher = std.hash.Wyhash.init(self.key);
        const numbers = [_]u32{
            row.revision,
            if (self.held.uses_index) @intCast(position) else 0,
            states.bits.mask,
            // A widget of this row that is pointed at, held or has the focus.
            if (view.hover.row == row.identity) view.hover.entity else sparse_set.null_entity,
            if (view.pressed.row == row.identity) view.pressed.entity else sparse_set.null_entity,
            if (view.focus_row == row.identity) self.pass.options.focus else sparse_set.null_entity,
            if (view.hover.row == row.identity) view.hover.piece else 0,
            if (view.pressed.row == row.identity) view.pressed.piece else 0,
            if (view.focus_row == row.identity) view.focus_piece else 0,
            // The list one of its drop-downs has open.
            if (view.popup) |*open| (if (open.owner.row == row.identity) open.owner.entity else sparse_set.null_entity) else sparse_set.null_entity,
            @backingInt(answer),
            @intFromBool(view.wanted.is(.{ .entity = self.entity, .row = row.identity })),
            if (self.motions) |motions| motions.rowStamp(self.entity, row.identity) else 0,
        };
        hasher.update(std.mem.asBytes(&numbers));
        return @max(hasher.final(), 1);
    }

    /// The row at `position`, laid out: the one kept when it is still right.
    fn make(self: *Rows, position: usize) Error!*kept_mod.Row {
        const row = self.rowAt(position);
        const answer: carry.Answer = if (self.pass.within != 0) .none else carry_layout.answerOf(self.pass, self.entity, row, position);
        const states = self.statesOf(row, answer);
        const key = self.keyOf(row, position, states, answer);
        if (self.shape.rows.get(row.identity)) |held| {
            if (held.key == key) {
                if (held.pass != self.stamp) self.view.stats.rows_kept += 1;
                held.pass = self.stamp;
                if (self.motions) |motions| try motions.meetRow(self.view.allocator, self.entity, row.identity, false);
                return held;
            }
        }
        const made = try self.shape.open(row.identity);
        try self.lay(made, row, position, states, answer);
        made.key = key;
        if (self.motions) |motions| {
            try motions.meetRow(self.view.allocator, self.entity, row.identity, true);
            // It is right for what is known of its movements from now on.
            made.key = self.keyOf(row, position, states, answer);
        }
        made.pass = self.stamp;
        self.view.stats.rows_laid += 1;
        return made;
    }

    /// One row from its template, at 0, 0.
    fn lay(self: *Rows, made: *kept_mod.Row, row: *const data.Row, position: usize, states: theme_mod.States, answer: carry.Answer) Error!void {
        const arena = made.arena.allocator();
        const outer = self.pass;
        var out: std.ArrayList(Node) = .empty;
        var fits: layout.Fits = .empty;
        var pass = Pass{
            .allocator = arena,
            .arena = arena,
            .working = outer.working,
            .world = outer.world,
            .options = outer.options,
            .scale = outer.scale,
            .out = &out,
            .fits = &fits,
            .scope = .{ .row = row, .index = position, .outside = outer.scope.outside, .strings = outer.scope.strings },
            .row = .{ .list = self.entity, .identity = row.identity, .index = @intCast(position), .states = states },
            .within = outer.within + 1,
            .moves = self.motions,
        };
        var box = Rect{ .w = self.plan.cell[0], .h = self.plan.cell[1] };
        if (self.plan.is_varying) {
            const natural = try pass.sizeOf(self.template.?, .{ .box = .{ .w = box.w, .h = self.plan.area.h }, .open = .{ false, true } });
            box.h = std.math.clamp(@round(natural[1]), 1, layout.max_coordinate);
        }
        made.height = box.h;

        const theme = outer.options.theme;
        const style = self.list.getRowStyle();
        const look = try pass.lookOf(style, states);
        var node = Node{
            .entity = self.entity,
            .kind = .part,
            .part = .row,
            .name = try arena.dupe(u8, outer.world.getName(self.entity) orelse ""),
            .list = self.entity,
            .row = row.identity,
            .rect = box,
            .content = box,
            .focusable = self.list.takesPress(),
            .focused = states.contains(.focus),
            .hovered = states.contains(.hover),
            .selected = states.contains(.selected),
        };
        look_mod.applyBox(&node, theme, pass.scale, .{}, look, "none");
        // Looks no style gives: chosen, and under the pointer.
        if (states.contains(.selected) and theme.styleIn(style, .selected) == null) {
            node.color = look_mod.faded(theme.accent, selected_share);
        } else if (states.contains(.hover) and node.focusable and theme.styleIn(style, .hover) == null and node.color[3] == 0) {
            node.color = look_mod.faded(theme.text, hover_share);
        }
        node.lifts = carry_layout.canTake(&pass, self.entity, &pass.scope);
        carry_layout.mark(outer, &node, answer, style, self.view.wanted.is(.{ .entity = self.entity, .row = row.identity }));
        try out.append(arena, node);
        if (self.template) |template| {
            if (pass.isShown(template)) try pass.emit(template, 0, box, 1);
        } else {
            try self.addCells(&pass, look, box);
        }
        if (isTold(outer, self.entity, self.list) and !hasFocusable(out.items)) {
            out.items[0].focusable = true;
            out.items[0].tells = true;
        }
        if (node.focused and theme.styleIn(style, .focus) == null) {
            var ring = node;
            ring.part = .row_ring;
            ring.focusable = false;
            ring.color = .{ 0, 0, 0, 0 };
            ring.texture = "";
            ring.glow = 0;
            ring.border = @round(theme.focus_ring * pass.scale);
            ring.border_color = theme.focus;
            ring.parent = 0;
            try out.append(arena, ring);
        }
        // What is pressed, chosen or dragged is the row this list stands in.
        if (outer.within != 0) for (out.items) |*seen| {
            seen.focusable = false;
            seen.tells = false;
            seen.lifts = false;
            seen.offer = .none;
        };
        made.nodes = out.items;
    }

    /// A table's row with no template: one line for every column.
    fn addCells(self: *Rows, pass: *Pass, look: ?*const theme_mod.Style, box: Rect) Error!void {
        const columns = self.list.getColumns();
        var edges: [components.ui_list_mod.max_columns + 1]f32 = undefined;
        columnEdges(self.list, box.w, pass.scale, &edges);
        const air = @round(cell_air * pass.scale);
        for (columns, 0..) |*column, index| {
            const value = column.getValue();
            var line_buffer: [components.ui_list_mod.max_value_len + 16]u8 = undefined;
            const line = if (std.mem.indexOfScalar(u8, value, '{') != null) value else std.fmt.bufPrint(&line_buffer, "{{item.{s}}}", .{value}) catch value;
            var node = Node{
                .entity = self.entity,
                .parent = 0,
                .depth = 1,
                .kind = .part,
                .part = .cell,
                .name = column.getTitle(),
                .list = self.entity,
                .row = pass.row.identity,
                .rect = (Rect{ .x = edges[index], .y = 0, .w = edges[index + 1] - edges[index], .h = box.h }).inset(air, 0),
                .text = if (value.len == 0) "" else try pass.line(line),
                .wrap = false,
            };
            node.name = try pass.arena.dupe(u8, node.name);
            node.content = node.rect;
            look_mod.applyWords(&node, pass.options.theme, pass.scale, .{}, look, "text");
            node.align_x = alignOf(column.text_align);
            try pass.setRuns(&node, node.rect, .dots);
            try pass.out.append(pass.allocator, node);
        }
    }
};

fn hasFocusable(nodes: []const Node) bool {
    for (nodes) |*node| if (node.focusable) return true;
    return false;
}

fn alignOf(text_align: ui_common.TextAlign) f32 {
    return switch (text_align) {
        .left => 0,
        .center => 0.5,
        .right => 1,
    };
}

/// Where a table's columns begin, from the row's left, on whole pixels; the last
/// edge is the row's right. A width of 0 shares what the others leave.
fn columnEdges(list: *const List, wide: f32, scale: f32, edges: []f32) void {
    const columns = list.getColumns();
    var taken: f32 = 0;
    var sharing: f32 = 0;
    for (columns) |*column| {
        if (column.width > 0) taken += column.width * scale else sharing += 1;
    }
    const share = if (sharing > 0) @max(wide - taken, 0) / sharing else 0;
    // More columns than fit are made narrower together, never cut off.
    const squeeze = if (taken > wide and taken > 0) wide / taken else 1;
    var at: f32 = 0;
    for (columns, 0..) |*column, index| {
        edges[index] = @round(at);
        at += if (column.width > 0) column.width * scale * squeeze else share;
    }
    edges[columns.len] = @round(@min(@max(at, 0), wide));
}

/// How tall a table's header is; other lists have none.
fn headerHeight(pass: *Pass, list: *const List) f32 {
    if (list.layout != .table or list.column_count == 0) return 0;
    const style = pass.options.theme.style("list_header");
    const theme = pass.options.theme;
    const words_size = theme.textSizeOf(if (style) |found| found.size else 0);
    const tall = @round((words_size * header_line + 2 * cell_air) * pass.scale);
    if (pass.within != 0) return tall;
    for (list.getColumns()) |*column| if (column.sort) return @max(tall, layout.leastPressed(pass.scale));
    return tall;
}

/// Words of the scene itself, for a node that may be kept longer than they are: a row's
/// nodes are, from frame to frame.
fn said(pass: *Pass, line: []const u8) Error![]const u8 {
    return if (pass.within == 0) line else pass.arena.dupe(u8, line);
}

fn addHeader(pass: *Pass, entity: Entity, list: *const List, held: ?*const view_mod.ListView, index: usize, depth: u16, box: Rect) Error!void {
    const theme = pass.options.theme;
    const look = theme.style("list_header");
    var node = Node{
        .entity = entity,
        .parent = index,
        .depth = depth,
        .kind = .part,
        .part = .header,
        .name = try said(pass, pass.world.getName(entity) orelse ""),
        .rect = box,
        .content = box,
        .clip = pass.clip,
    };
    look_mod.applyBox(&node, theme, pass.scale, .{}, look, "none");
    try pass.out.append(pass.allocator, node);
    const parent = pass.out.items.len - 1;
    var edges: [components.ui_list_mod.max_columns + 1]f32 = undefined;
    columnEdges(list, box.w, pass.scale, &edges);
    const air = @round(cell_air * pass.scale);
    const sort = if (held) |found| found.sortNow() else list.getSort();
    for (list.getColumns(), 0..) |*column, column_index| {
        const row = view_mod.header_row + @as(u32, @intCast(column_index));
        const spot = view_mod.Spot{ .entity = entity, .row = row };
        var cell = Node{
            .entity = entity,
            .parent = parent,
            .depth = depth + 1,
            .kind = .part,
            .part = .header_cell,
            .name = try said(pass, column.getTitle()),
            .list = entity,
            .row = row,
            .row_index = @intCast(column_index),
            .rect = .{ .x = box.x + edges[column_index], .y = box.y, .w = edges[column_index + 1] - edges[column_index], .h = box.h },
            .clip = pass.clip,
            .text = try said(pass, try titleOf(pass, column)),
            .wrap = false,
            .focusable = column.sort and pass.options.view != null and pass.within == 0,
        };
        cell.content = cell.rect;
        look_mod.applyWords(&cell, theme, pass.scale, .{}, look, "muted");
        if (pass.options.view) |view| {
            if (view.hover.is(spot)) {
                cell.hovered = true;
                cell.text_color = theme.text;
            }
            if (pass.options.focus == entity and view.focus_row == row) {
                cell.focused = true;
                cell.border = @round(theme.focus_ring * pass.scale);
                cell.border_color = theme.focus;
            }
        }
        cell.align_x = alignOf(column.text_align);
        const field = fieldOf(column.getValue());
        const turned = sortOf(sort, field);
        var inner = cell.rect.inset(air, 0);
        if (turned != .none) {
            // The mark goes where the words do not: after them, or before them
            // when they are at the right.
            cell.mark = turned;
            const size = @round(cell.text_size * 0.5);
            inner.w = @max(inner.w - size - air / 2, 0);
            if (column.text_align == .right) inner.x += size + air / 2;
        }
        if (pass.options.arena != null) {
            try pass.setRuns(&cell, inner, .dots);
            if (turned != .none) {
                const size = @round(cell.text_size * 0.5);
                const words_box = if (cell.runs.len != 0) cell.runs[0] else layout.Run{ .text = "", .x = inner.x - cell.rect.x, .y = 0, .w = 0 };
                const at = if (column.text_align == .right) words_box.x - size - air / 2 else words_box.x + words_box.w + air / 2;
                cell.mark_rect = .{ .x = @round(cell.rect.x + at), .y = @round(cell.rect.y + (cell.rect.h - size) / 2), .w = size, .h = size };
            }
        }
        try pass.out.append(pass.allocator, cell);
    }
}

/// A column's title, looked up when it is a key.
fn titleOf(pass: *Pass, column: *const components.ui_list_mod.Column) Error![]const u8 {
    const title = column.getTitle();
    const table = pass.options.strings orelse return title;
    if (pass.options.arena == null) return title;
    return table.resolve(title);
}

/// The value a column sorts by: the one its line shows first.
pub fn fieldOf(value: []const u8) []const u8 {
    const open = std.mem.indexOfScalar(u8, value, '{') orelse return value;
    const close = std.mem.indexOfScalarPos(u8, value, open, '}') orelse return value;
    const name = words.Name.of(value[open + 1 .. close]).name;
    if (std.mem.startsWith(u8, name, "item.")) return name["item.".len..];
    return if (std.mem.eql(u8, name, "item")) "value" else name;
}

/// Which way a sort goes when a column's value is what it goes by.
fn sortOf(sort: []const u8, field: []const u8) layout.Mark {
    if (field.len == 0) return .none;
    const end = std.mem.indexOfScalar(u8, sort, ',') orelse sort.len;
    const first = std.mem.trim(u8, sort[0..end], " \t");
    if (std.mem.eql(u8, first, field)) return .up;
    if (first.len == field.len + 1 and first[0] == '-' and std.mem.eql(u8, first[1..], field)) return .down;
    return .none;
}

/// What a list says with no row to show.
fn addEmpty(pass: *Pass, entity: Entity, list: *const List, index: usize, depth: u16, area: Rect) Error!void {
    if (list.getEmptyText().len == 0) return;
    var source = list.getEmptyText();
    if (pass.options.strings) |table| source = table.resolve(source);
    var buffer: [512]u8 = undefined;
    var node = Node{
        .entity = entity,
        .parent = index,
        .depth = depth,
        .kind = .part,
        .part = .empty,
        .name = try said(pass, pass.world.getName(entity) orelse ""),
        .rect = area,
        .content = area,
        .clip = pass.clip,
        .text = try pass.arena.dupe(u8, words.into(&buffer, source, &pass.scope)),
    };
    look_mod.applyWords(&node, pass.options.theme, pass.scale, .{}, pass.options.theme.style("hint"), "muted");
    try pass.setRuns(&node, area, .show);
    try pass.out.append(pass.allocator, node);
}

/// A screen's file being looked at: the header, and the template once, as it is
/// written, where the first row goes.
fn drawDesign(pass: *Pass, entity: Entity, list: *const List, template: ?Entity, index: usize, depth: u16, content: Rect, area: Rect) Error!void {
    if (area.y > content.y) try addHeader(pass, entity, list, null, index, depth, .{ .x = content.x, .y = content.y, .w = content.w, .h = area.y - content.y });
    const found = template orelse return;
    if (!pass.isShown(found)) return;
    const plan = planFor(pass, list, template, area);
    var box = Rect{ .x = area.x + plan.left, .y = area.y, .w = plan.cell[0], .h = plan.cell[1] };
    if (plan.is_varying) box.h = (try pass.sizeOf(found, .{ .box = .{ .w = box.w, .h = area.h }, .open = .{ false, true } }))[1];
    const outer = pass.clip;
    pass.clip = layout.seenThrough(outer, pass.out.items[index].rect);
    try pass.emit(found, index, box, depth);
    pass.clip = outer;
}

/// A list as big as its rows: as wide as its room, and as tall as they are
/// together while that fits.
pub fn naturalSize(pass: *Pass, entity: Entity, room: [2]f32) Error![2]f32 {
    const list = pass.world.getComponent(entity, List) orelse return .{ 0, 0 };
    if (pass.within > 1) return .{ 0, 0 };
    const padding = @round(@max(list.padding, 0) * pass.scale);
    const head = headerHeight(pass, list);
    const inner = Rect{ .w = @max(room[0] - padding * 2, 0), .h = @max(room[1] - padding * 2 - head, 0) };
    const template = templateOf(pass, entity);
    const plan = planRows(pass, list, template, inner);
    const set: ?*const data.Set = if (pass.options.data) |store| store.find(list.getItems()) else null;
    var tall: f64 = plan.cell[1];
    if (pass.options.view) |view| {
        const held = try heldOf(pass, view, entity, list, set, template);
        tall = plan.total(held.order.items.len);
        if (pass.options.kept) |kept| if (plan.is_varying and held.order.items.len != 0) {
            const shape = try shapeOf(pass, kept, entity);
            _ = try totalHeight(pass, &plan, held, shape, set);
            var run = Rows{
                .pass = pass,
                .entity = entity,
                .list = list,
                .template = template,
                .view = view,
                .held = held,
                .shape = shape,
                .set = set.?,
                .motions = try movesOf(pass, entity, held, set),
                .plan = &plan,
                .key = rowKeyBase(pass, entity, list, held, &plan),
                .stamp = kept.pass,
            };
            // Rows past the room do not matter: the list is no taller than that.
            _ = try run.measureFrom(0, inner.h);
            tall = run.measuredHeight();
        };
    }
    const cells = @as(f32, @floatFromInt(plan.across)) * (plan.cell[0] + plan.gap) - plan.gap;
    const wide = if (plan.is_varying) cells + barRoom(pass) else cells;
    return .{
        @min(wide + padding * 2, room[0]),
        @min(@as(f32, @floatCast(@min(tall, layout.max_coordinate))) + head + padding * 2, room[1]),
    };
}

test {
    _ = @import("list_layout_tests.zig");
}
