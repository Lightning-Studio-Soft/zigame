//! **Hands that go by name** (docs/TESTING.md -> "Screens by name"): a play test says what
//! it presses, drags and reads. This finds it on the screens that are up, brings it into
//! sight and works it with the input a person's hands make (a pointer that goes there, a
//! button, the wheel, a d-pad), so a recording of the test plays again.
//!
//! What a player could not press is not pressed here either: it is refused, in words that
//! say what is in the way.
const std = @import("std");
const carry_ops = @import("carry_ops.zig");
const components = @import("../components/mod.zig");
const hands_ops = @import("hands_ops.zig");
const harness = @import("../harness/harness.zig");
const inject_mod = harness.input;
const run_tests_ops = @import("run_tests_ops.zig");
const screen_ops = @import("screen_ops.zig");
const shell_word = @import("../util/shell_word.zig");
const screen_tests = harness.screen_tests;
const sparse_set = @import("../ecs/sparse_set.zig");
const ui = @import("../ui/mod.zig");
const value_ops = @import("value_ops.zig");
const Session = @import("ops.zig").Session;

const Allocator = std.mem.Allocator;
const Answer = screen_tests.Answer;
const Entity = sparse_set.Entity;
const Node = ui.layout.Node;
const Rect = ui.layout.Rect;
const Target = screen_tests.Target;

/// Turns of the wheel something out of sight is looked for with.
const max_turns: u32 = 40;
/// Frames a page is given to come to rest.
const max_glide: u32 = 240;
/// Presses of a d-pad before a way is given up.
const max_presses: u32 = 2000;
/// Names a refusal gives of what is there.
const max_named: usize = 12;

/// The test host's `byName`.
pub fn hostByName(ctx: *anyopaque, arena: Allocator, request: screen_tests.Ask) anyerror!Answer {
    var hands = Named{ .session = @ptrCast(@alignCast(ctx)), .arena = arena };
    return hands.answer(request) catch |err| switch (err) {
        error.Refused => .{ .refused = hands.why },
        else => return err,
    };
}

/// A row of a list, by its place among those shown.
const ListRow = struct { list: Entity, position: usize, identity: u32 };

/// Something that is up, in the layout its screen has now.
const Found = struct {
    instance: *ui.Instance,
    nodes: []const Node,
    /// Its place among them; null for a row too far off to be laid out.
    index: ?usize,
    row: ?ListRow = null,

    fn node(self: *const Found) *const Node {
        return &self.nodes[self.index.?];
    }
};

const Named = struct {
    session: *Session,
    arena: Allocator,
    /// Why the last thing was refused.
    why: []const u8 = "",

    const Refusal = error{ Refused, OutOfMemory };

    fn refuse(self: *Named, comptime format: []const u8, args: anytype) Refusal {
        self.why = std.fmt.allocPrint(self.arena, format, args) catch return error.OutOfMemory;
        return error.Refused;
    }

    fn answer(self: *Named, request: screen_tests.Ask) anyerror!Answer {
        return switch (request) {
            .widget => |target| self.read(target),
            .click => |press| self.click(press.target, press.button, press.times),
            .drag => |way| self.drag(way.from, way.to),
            .hover => |rest| self.hover(rest.target, rest.frames),
            .type => |text| self.typeText(text),
            .scroll => |turn| self.scroll(turn.target, turn.notches),
            .pad_to => |target| self.padTo(target),
        };
    }

    // ─── What is up ──────────────────────────────────────────────────────────

    fn nodesOf(self: *Named, instance: *ui.Instance) error{OutOfMemory}![]const Node {
        return screen_ops.screenNodes(self.session, instance, self.session.ui_width, self.session.ui_height);
    }

    /// The front-most screen that has it, or null.
    fn find(self: *Named, target: Target) Refusal!?Found {
        if (target.screen.len != 0) {
            const instance = self.session.screens.find(target.screen) orelse
                return self.refuse("the screen \"{s}\" is not up; {s}", .{ target.screen, try self.nowUp() });
            return self.findOn(instance, target);
        }
        const shown = self.session.screens.shown();
        var index = shown.len;
        while (index > 0) {
            index -= 1;
            if (try self.findOn(shown[index], target)) |found| return found;
        }
        return null;
    }

    fn must(self: *Named, target: Target) Refusal!Found {
        return try self.find(target) orelse return self.missing(target);
    }

    fn findOn(self: *Named, instance: *ui.Instance, target: Target) Refusal!?Found {
        const nodes = try self.nodesOf(instance);
        var found = if (target.row != .none)
            try self.inRow(instance, nodes, target) orelse return null
        else
            Found{ .instance = instance, .nodes = nodes, .index = try self.among(instance, nodes, target.name, null) orelse return null };
        // Its own row, which for a thing in a list of a row is one of that list.
        if (found.index) |index| if (nodes[index].isInRow()) {
            found.row = .{ .list = nodes[index].list, .position = nodes[index].row_index, .identity = nodes[index].row };
        };
        if (target.part.len != 0) found.index = try self.pieceOf(&found, target);
        return found;
    }

    /// The one thing of that name, else the one that says it, in this row or on the whole
    /// screen.
    fn among(self: *Named, instance: *ui.Instance, nodes: []const Node, name: []const u8, row: ?ListRow) Refusal!?usize {
        var hits: std.ArrayList(usize) = .empty;
        for (nodes, 0..) |*node, index| {
            if (node.part != .none or !std.mem.eql(u8, node.name, name) or !isIn(nodes, index, row)) continue;
            try hits.append(self.arena, index);
        }
        if (hits.items.len == 0) {
            var can_press = false;
            for (nodes, 0..) |*node, index| {
                if (node.is_ghost or !std.mem.eql(u8, node.text, name) or !isIn(nodes, index, row)) continue;
                const presses = isPressed(node);
                // A tab or a button that says it comes before a line that does.
                if (presses and !can_press) hits.clearRetainingCapacity();
                if (can_press and !presses) continue;
                can_press = can_press or presses;
                // A link that goes on in the next line is one link.
                for (hits.items) |before| {
                    const other = &nodes[before];
                    if (other.entity == node.entity and other.row == node.row and (other.piece == node.piece or !presses)) break;
                } else try hits.append(self.arena, index);
            }
        }
        if (hits.items.len < 2) return if (hits.items.len == 0) null else hits.items[0];
        return self.several(instance, nodes, name, hits.items);
    }

    fn several(self: *Named, instance: *ui.Instance, nodes: []const Node, name: []const u8, hits: []const usize) Refusal {
        var out: std.Io.Writer.Allocating = .init(self.arena);
        if (rowAround(nodes, hits[0])) |first| {
            const list = instance.world.getName(first.list) orelse "";
            var last = first.position;
            out.writer.print("{d}", .{last + 1}) catch return error.OutOfMemory;
            for (hits[1..@min(hits.len, max_named)]) |index| {
                const row = rowAround(nodes, index) orelse continue;
                if (row.position == last) continue;
                last = row.position;
                out.writer.print(", {d}", .{last + 1}) catch return error.OutOfMemory;
            }
            if (last != first.position)
                return self.refuse("there are {d} of \"{s}\" on {s}, in the rows {s} of {s}: say which with row = {d}, or with row = \"…\" and something that row says", .{ hits.len, name, instance.name(), out.written(), list, first.position + 1 });
            const inner = instance.world.getName(nodes[hits[0]].list) orelse "";
            if (nodes[hits[0]].list != first.list)
                return self.refuse("there are {d} of \"{s}\" in row {d} of {s}, in the list {s} there: ask for one by what it says, or for all of them with t.widget{{ \"{s}\", row = {d} }}", .{ hits.len, name, first.position + 1, list, inner, inner, first.position + 1 });
            out.clearRetainingCapacity();
        }
        for (hits[0..@min(hits.len, max_named)], 0..) |index, count| {
            out.writer.print("{s}{s} in {s}", .{ if (count == 0) "" else ", ", nodes[index].name, aroundOf(nodes, index) }) catch return error.OutOfMemory;
        }
        return self.refuse("there are {d} of \"{s}\" on {s} ({s}): give the one that is meant a name of its own", .{ hits.len, name, instance.name(), out.written() });
    }

    /// The row a target says, or what is meant in it.
    fn inRow(self: *Named, instance: *ui.Instance, nodes: []const Node, target: Target) Refusal!?Found {
        const world = &instance.world;
        const named = ui.bindings.findByName(world, target.name);
        if (named) |entity| {
            const list = listAround(world, entity) orelse
                return self.refuse("\"{s}\" on {s} is in no list, so it has no row", .{ target.name, instance.name() });
            const row = try self.rowIn(instance, nodes, list, target.row) orelse return self.noRow(instance, list, target.row);
            if (entity == list) return .{ .instance = instance, .nodes = nodes, .index = boxOf(nodes, row), .row = row };
            return self.partOfRow(instance, nodes, row, target.name);
        }
        // Not a name: something that is said in that row of whichever list.
        for (world.entitiesWith(components.List)) |list| {
            const row = try self.rowIn(instance, nodes, list, target.row) orelse continue;
            if (try self.among(instance, nodes, target.name, row)) |index| return .{ .instance = instance, .nodes = nodes, .index = index, .row = row };
        }
        return null;
    }

    fn partOfRow(self: *Named, instance: *ui.Instance, nodes: []const Node, row: ListRow, name: []const u8) Refusal!?Found {
        const list = instance.world.getName(row.list) orelse "";
        var found = Found{ .instance = instance, .nodes = nodes, .index = null, .row = row };
        // Out of sight nothing of a row is laid out; once it is brought there it is.
        if (boxOf(nodes, row) == null) return found;
        found.index = try self.among(instance, nodes, name, row) orelse
            return self.refuse("\"{s}\" is not shown in row {d} of {s}: \"visible\": false, or a ShowWhen that says no there", .{ name, row.position + 1, list });
        return found;
    }

    /// The row of `list` a test means, or null when no row says that.
    fn rowIn(self: *Named, instance: *ui.Instance, nodes: []const Node, list: Entity, wanted: screen_tests.Row) Refusal!?ListRow {
        const shown = instance.world.getComponent(list, components.List) orelse return null;
        const set = self.session.screen_state.tables.find(shown.getItems()) orelse return null;
        const held = instance.view.lists.get(list) orelse return null;
        const text = switch (wanted) {
            .none => return null,
            .number => |number| {
                const row = held.rowAt(set, number - 1) orelse return null;
                return .{ .list = list, .position = number - 1, .identity = row.identity };
            },
            .text => |text| text,
        };
        var found: ?ListRow = null;
        var also: std.Io.Writer.Allocating = .init(self.arena);
        for (0..held.order.items.len) |position| {
            const row = held.rowAt(set, position) orelse continue;
            if (!self.rowSays(row, text) and !isSaidIn(nodes, list, row.identity, text)) continue;
            if (found == null) {
                found = .{ .list = list, .position = position, .identity = row.identity };
            } else also.writer.print(", {d}", .{position + 1}) catch return error.OutOfMemory;
        }
        if (also.written().len == 0) return found;
        return self.refuse("the rows {d}{s} of {s} all say \"{s}\": say which with row = {d}", .{ found.?.position + 1, also.written(), instance.world.getName(list) orelse "", text, found.?.position + 1 });
    }

    /// Whether one of a row's own values reads so, a line of `strings.json` by its words.
    fn rowSays(self: *Named, row: *const ui.data.Row, text: []const u8) bool {
        for (row.fields()) |*field| switch (field.value) {
            .text => |line| if (std.mem.eql(u8, line, text) or std.mem.eql(u8, ui.strings.spoken(&self.session.strings, line), text)) return true,
            .number, .boolean => {
                var buffer: [64]u8 = undefined;
                var writer: std.Io.Writer = .fixed(&buffer);
                field.value.write(&writer) catch continue;
                if (std.mem.eql(u8, writer.buffered(), text)) return true;
            },
            .none => {},
        };
        return false;
    }

    /// A piece of a player's window.
    fn pieceOf(self: *Named, found: *const Found, target: Target) Refusal!?usize {
        const pieces = ui.window_layout;
        const Wanted = struct { part: ui.layout.Part, piece: ?u32 = null };
        const wanted: Wanted = if (std.mem.eql(u8, target.part, "title"))
            .{ .part = .title_bar }
        else if (std.mem.eql(u8, target.part, "lock"))
            .{ .part = .window_button, .piece = pieces.lock_piece }
        else if (std.mem.eql(u8, target.part, "close"))
            .{ .part = .window_button, .piece = pieces.close_piece }
        else if (std.mem.eql(u8, target.part, "corner"))
            .{ .part = .window_grip }
        else
            return self.refuse("a part is title, lock, close or corner, of a widget with a Window; \"{s}\" is none", .{target.part});
        const entity = if (found.index) |index| found.nodes[index].entity else sparse_set.null_entity;
        for (found.nodes, 0..) |*node, index| {
            if (node.entity != entity or node.part != wanted.part) continue;
            if (wanted.piece == null or wanted.piece.? == node.piece) return index;
        }
        return self.refuse("\"{s}\" has no {s}: its Window says which it has (\"title\", \"locks\", \"closes\", \"resizes\")", .{ target.name, target.part });
    }

    // ─── What is not ─────────────────────────────────────────────────────────

    /// Words for something that is on no screen that is up.
    fn missing(self: *Named, target: Target) Refusal {
        for (self.session.screens.shown()) |instance| {
            if (target.screen.len != 0 and !std.mem.eql(u8, target.screen, instance.name())) continue;
            if (ui.bindings.findByName(&instance.world, target.name) == null) continue;
            return self.refuse("\"{s}\" is on {s} and not shown now: it or something it is in has \"visible\": false or a ShowWhen that says no", .{ target.name, instance.name() });
        }
        return self.refuse("nothing that is up is called \"{s}\" or says it; {s}", .{ target.name, try self.nowUp() });
    }

    fn noRow(self: *Named, instance: *ui.Instance, list: Entity, wanted: screen_tests.Row) Refusal {
        const name = instance.world.getName(list) orelse "";
        const items = instance.world.getComponent(list, components.List).?.getItems();
        const set = self.session.screen_state.tables.find(items) orelse
            return self.refuse("{s} shows the table \"{s}\", and there is none yet: zigame.ui.set_items(\"{s}\", …) or data/{s}.json gives it rows", .{ name, items, items, items });
        const count = if (instance.view.lists.get(list)) |held| held.order.items.len else {
            for (try self.nodesOf(instance)) |*node| if (node.entity == list and node.part == .none)
                return self.refuse("{s} stands in a tooltip, where nobody asks for one row: t.widget(\"{s}\") says how many it shows and what is in them", .{ name, name });
            return self.refuse("{s} is not shown now, so it has no rows", .{name});
        };
        return switch (wanted) {
            .text => |text| self.refuse("no row of {s} says \"{s}\"; it shows {d} of the {d} rows of \"{s}\"", .{ name, text, count, set.count(), items }),
            .number => |number| self.refuse("{s} has no row {d}: it shows {d} of the {d} rows of \"{s}\"", .{ name, number, count, set.count(), items }),
            .none => self.refuse("{s} has no rows", .{name}),
        };
    }

    /// Every screen that is up and what can be pressed on it.
    fn nowUp(self: *Named) error{OutOfMemory}![]const u8 {
        const shown = self.session.screens.shown();
        if (shown.len == 0) return "no screen is up (t.start_game() brings up what the game begins with)";
        var out: std.Io.Writer.Allocating = .init(self.arena);
        out.writer.writeAll("up are") catch return error.OutOfMemory;
        for (shown, 0..) |instance, place| {
            out.writer.print("{s} {s}", .{ if (place == 0) "" else ",", instance.name() }) catch return error.OutOfMemory;
            var count: usize = 0;
            const nodes = try self.nodesOf(instance);
            for (nodes) |*node| {
                if (node.name.len == 0 or node.isInRow() or (node.kind != .list and !(node.part == .none and node.focusable))) continue;
                if (count == max_named) break;
                out.writer.print("{s}{s}", .{ if (count == 0) " (" else ", ", node.name }) catch return error.OutOfMemory;
                count += 1;
            }
            if (count != 0) out.writer.writeAll(")") catch return error.OutOfMemory;
        }
        return out.written();
    }

    // ─── The input ───────────────────────────────────────────────────────────

    fn inject(self: *Named, request: inject_mod.Request) anyerror!void {
        return run_tests_ops.inject(self.session, request);
    }

    fn step(self: *Named, frames: u32) anyerror!void {
        return self.session.ops().step(frames);
    }

    fn point(self: *Named, at: [2]f32) anyerror!void {
        try self.inject(.{ .kind = .mouse_move, .x = at[0], .y = at[1] });
        try self.step(1);
    }

    /// One press of a pad's button, as short as a thumb's.
    fn tapPad(self: *Named, button: []const u8) anyerror!void {
        try self.inject(.{ .kind = .gamepad_button, .name = button, .phase = .press, .frames = 1 });
        try self.step(2);
    }

    // ─── Into sight ──────────────────────────────────────────────────────────

    /// The target where it can be pressed: what scrolls around it is turned with the wheel
    /// until it is there.
    fn inSight(self: *Named, target: Target) anyerror!Found {
        for (0..max_turns) |_| {
            const found = try self.must(target);
            const turn = try self.turnTo(&found) orelse return found;
            if (!try self.turnWheel(found.instance, turn)) break;
        }
        return self.refuse("\"{s}\" is out of sight and no turn of the wheel brings it there", .{target.name});
    }

    /// The wheel, turned at a place.
    const Turn = struct { at: [2]f32, notches: f32, sideways: bool = false };

    /// How to turn it to bring something nearer; null when it is in sight.
    fn turnTo(self: *Named, found: *const Found) Refusal!?Turn {
        const nodes = found.nodes;
        const scale = screen_ops.scaleOf(self.session, found.instance);
        const index = found.index orelse {
            // Only the list knows where a row would be.
            const row = found.row.?;
            const held = found.instance.view.lists.get(row.list).?;
            const list = for (nodes, 0..) |*node, index| {
                if (node.entity == row.list and node.part == .none) break index;
            } else return self.refuse("the list with row {d} is not shown", .{row.position + 1});
            const middle = (@as(f64, @floatFromInt(held.geometry.lineOf(row.position))) + 0.5) * held.geometry.pitch;
            return .{ .at = try self.wheelPlace(found.instance, nodes, list), .notches = notchesFor(middle - held.scroll.room / 2 - held.scroll.target) };
        };
        const node = &nodes[index];
        const clip = node.clip orelse return null;
        const seen = node.rect.meet(clip);
        const is_there = seen.w * 2 >= @min(node.rect.w, clip.w) and seen.h * 2 >= @min(node.rect.h, clip.h) and seen.w > 0 and seen.h > 0;
        if (is_there) return null;
        // The innermost page it is past the edge of.
        var at = node.parent;
        while (at) |place| : (at = nodes[place].parent) {
            const around = &nodes[place];
            if (around.kind != .list and around.scroll == .none) continue;
            const room = around.content;
            const x, const y = ui.navigation.middle(node);
            const down = y - (room.y + room.h / 2);
            const right = x - (room.x + room.w / 2);
            const is_past_y = node.rect.y < room.y or node.rect.bottom() > room.bottom();
            const is_past_x = node.rect.x < room.x or node.rect.right() > room.right();
            if (is_past_y and (around.kind == .list or around.scroll.isVertical()))
                return .{ .at = try self.wheelPlace(found.instance, nodes, place), .notches = notchesFor(down / scale) };
            if (is_past_x and around.scroll.isHorizontal())
                return .{ .at = try self.wheelPlace(found.instance, nodes, place), .notches = notchesFor(right / scale), .sideways = around.scroll.isVertical() };
        }
        return self.refuse("\"{s}\" is past the edge of what it is in, and that does not scroll", .{nameOf(nodes, index)});
    }

    /// Somewhere on a page where the wheel turns that page and not one in it.
    fn wheelPlace(self: *Named, instance: *ui.Instance, nodes: []const Node, page: usize) Refusal![2]f32 {
        const node = &nodes[page];
        for (places) |place| {
            const at = pointIn(self.seenOf(node), place);
            if (ui.interact.scrollsAt(instance, nodes, at) == page and try self.coverOver(instance, at) == null) return at;
        }
        return self.refuse("{s} has to be scrolled, and the pointer comes to no place of it where the wheel would do that", .{nameOf(nodes, page)});
    }

    /// Turn the wheel and wait until the page has come to rest. False when nothing moved.
    fn turnWheel(self: *Named, instance: *ui.Instance, turn: Turn) anyerror!bool {
        try self.point(turn.at);
        const page = ui.interact.scrollsAt(instance, try self.nodesOf(instance), turn.at) orelse return false;
        const entity = (try self.nodesOf(instance))[page].entity;
        const before = placeOf(instance, entity);
        if (turn.sideways) try self.inject(.{ .kind = .key, .name = "Left Shift", .phase = .hold });
        // Away from the person is up, and more than 0.
        try self.inject(.{ .kind = .gamepad_axis, .name = "MouseWheel", .value = -turn.notches });
        try self.step(1);
        try self.inject(.{ .kind = .gamepad_axis, .name = "MouseWheel", .value = 0 });
        if (turn.sideways) try self.inject(.{ .kind = .key, .name = "Left Shift", .phase = .release });
        for (0..max_glide) |_| {
            try self.step(1);
            if (!isMoving(instance, entity)) break;
        }
        return !std.meta.eql(before, placeOf(instance, entity));
    }

    // ─── Where to press ──────────────────────────────────────────────────────

    const Use = enum {
        /// The button goes down there, so nothing else may take it.
        press,
        /// The pointer only has to be there, and on nothing over it.
        point,
        /// What is carried is let go there, so no other place may be under it.
        drop,
    };

    /// A place of it where the pointer is on it and on nothing over it: its middle, if it can.
    fn placeOn(self: *Named, found: *const Found, target: Target, use: Use) Refusal![2]f32 {
        const instance = found.instance;
        if (self.session.screens.popupIn()) |open| if (!found.node().over) {
            return self.refuse("a list or a menu is open over {s}, and the next press is for that: choose a line of it by what it says, or t.press(\"ui_back\")", .{open.name()});
        };
        if (!instance.takesPointer() and !instance.asks) return self.refuse("the screen {s} takes no pointer (\"interactive\": \"none\"), so nothing on it can be pressed", .{instance.name()});
        if (target.along) |share| return self.alongOf(found, target, share);
        for (places) |place| {
            const at = pointIn(self.seenOf(found.node()), place);
            if (try self.inTheWay(found, at, use) == null) return at;
        }
        const middle = pointIn(self.seenOf(found.node()), places[0]);
        return self.refuse("{s}", .{(try self.inTheWay(found, middle, use)).?});
    }

    /// What keeps the pointer from it at `at`, in words; null when nothing does.
    fn inTheWay(self: *Named, found: *const Found, at: [2]f32, use: Use) Refusal!?[]const u8 {
        const nodes = found.nodes;
        const name = nameOf(nodes, found.index.?);
        const wide: f32 = @floatFromInt(self.session.ui_width);
        const tall: f32 = @floatFromInt(self.session.ui_height);
        if (at[0] < 0 or at[1] < 0 or at[0] >= wide or at[1] >= tall) {
            return try std.fmt.allocPrint(self.arena, "\"{s}\" is outside the window, which is {d}x{d}", .{ name, self.session.ui_width, self.session.ui_height });
        }
        if (try self.coverOver(found.instance, at)) |over| {
            return try std.fmt.allocPrint(self.arena, "\"{s}\" is behind the screen {s}, which takes the press at {d:.0}, {d:.0}", .{ name, over.name(), at[0], at[1] });
        }
        // A corner is no stop of the focus: the window it is of takes the press.
        if (found.node().part == .window_grip) return null;
        const index = found.index.?;
        const taker = switch (use) {
            .drop => slotOver(nodes, index, at) orelse return null,
            .press, .point => ui.interact.takesAt(found.instance, nodes, at) orelse {
                if (use == .point) return null;
                return try std.fmt.allocPrint(self.arena, "a press on \"{s}\" does nothing: it is a {s}{s}, and neither it nor what it is in can be pressed", .{ name, found.node().kind.componentName(), if (found.node().kind == .model) " that is not turnable" else "" });
            },
        };
        if (use != .drop and (isWithin(nodes, index, taker) or buttonUnder(nodes, index) == taker)) return null;
        // Over a button in a panel the pointer is over the panel.
        if (use == .point and isWithin(nodes, taker, index)) return null;
        const does = if (use == .drop) "is what a thing let go there comes to" else "takes the press";
        return try std.fmt.allocPrint(self.arena, "\"{s}\" is under \"{s}\", which {s} at {d:.0}, {d:.0}", .{ name, nameOf(nodes, taker), does, at[0], at[1] });
    }

    /// The screen that has the pointer there instead of `instance`.
    fn coverOver(self: *Named, instance: *ui.Instance, at: [2]f32) error{OutOfMemory}!?*ui.Instance {
        const shown = self.session.screens.shown();
        var index = shown.len;
        while (index > 0) {
            index -= 1;
            const other = shown[index];
            if (other == instance) return null;
            if (other.captures_input and other.keyboard == null) return other;
            if (other.takesPointer() and ui.interact.isOver(try self.nodesOf(other), at)) return other;
        }
        return null;
    }

    /// So far along a slider: where its knob is then.
    fn alongOf(self: *Named, found: *const Found, target: Target, share: f32) Refusal![2]f32 {
        const slider = found.instance.world.getComponent(found.node().entity, components.Slider) orelse
            return self.refuse("along is for a slider, and \"{s}\" is a {s}", .{ target.name, found.node().kind.componentName() });
        const track = for (found.nodes) |*node| {
            if (node.entity == found.node().entity and node.row == found.node().row and node.kind == .slider) break node.fill_rect;
        } else return self.refuse("the slider \"{s}\" has no track to press", .{target.name});
        return switch (slider.direction) {
            .left_to_right => .{ track.x + share * track.w, track.y + track.h / 2 },
            .right_to_left => .{ track.right() - share * track.w, track.y + track.h / 2 },
            .top_to_bottom => .{ track.x + track.w / 2, track.y + share * track.h },
            .bottom_to_top => .{ track.x + track.w / 2, track.bottom() - share * track.h },
        };
    }

    /// What of it can be seen in the window.
    fn seenOf(self: *Named, node: *const Node) Rect {
        const window = Rect{ .w = @floatFromInt(self.session.ui_width), .h = @floatFromInt(self.session.ui_height) };
        const seen = if (node.clip) |clip| node.rect.meet(clip) else node.rect;
        const inside = seen.meet(window);
        return if (inside.w > 0 and inside.h > 0) inside else seen;
    }

    /// Whether a player has it before them: in the window, not scrolled away, and not under
    /// a box that nobody sees through, of its own screen or of one that lies over it.
    fn isSeen(self: *Named, found: *const Found, index: usize) error{OutOfMemory}!bool {
        const node = &found.nodes[index];
        const seen = self.seenOf(node);
        const window = Rect{ .w = @floatFromInt(self.session.ui_width), .h = @floatFromInt(self.session.ui_height) };
        const room = if (node.clip) |clip| clip.meet(window) else window;
        const inside = seen.meet(room);
        if (inside.w <= 0 or inside.h <= 0) return false;
        if (inside.w * 2 < @min(node.rect.w, room.w) or inside.h * 2 < @min(node.rect.h, room.h)) return false;
        var above: std.ArrayList([]const Node) = .empty;
        var after = index + 1;
        while (after < found.nodes.len and found.nodes[after].depth > node.depth) after += 1;
        try above.append(self.arena, found.nodes[after..]);
        const shown = self.session.screens.shown();
        const own = std.mem.indexOfScalar(*ui.Instance, shown, found.instance) orelse return false;
        for (shown[own + 1 ..]) |other| try above.append(self.arena, try self.nodesOf(other));
        var hidden: usize = 0;
        for (places) |place| {
            const at = pointIn(inside, place);
            for (above.items) |nodes| if (hidesAt(nodes, at)) {
                hidden += 1;
                break;
            };
        }
        return hidden * 2 < places.len;
    }

    // ─── What is done with it ────────────────────────────────────────────────

    fn click(self: *Named, target: Target, button: []const u8, times: u32) anyerror!Answer {
        const at = target.at orelse at: {
            const found = try self.inSight(target);
            const is_main = std.mem.eql(u8, button, "left");
            if (is_main and !found.node().enabled) return self.refuse("\"{s}\" is disabled, so a press on it does nothing", .{target.name});
            break :at try self.placeOn(&found, target, if (is_main) .press else .point);
        };
        try self.point(at);
        for (0..times) |_| {
            try self.inject(.{ .kind = .mouse_button, .name = button, .phase = .press, .frames = 1, .x = at[0], .y = at[1] });
            try self.step(2);
        }
        // What the press said is heard, and what it opened is up.
        try self.step(1);
        return .done;
    }

    fn hover(self: *Named, target: Target, frames: u32) anyerror!Answer {
        const at = target.at orelse at: {
            const found = try self.inSight(target);
            break :at try self.placeOn(&found, target, .point);
        };
        try self.point(at);
        if (frames > 1) try self.step(frames - 1);
        return .done;
    }

    fn drag(self: *Named, from: Target, to: Target) anyerror!Answer {
        // Nothing is lifted before it is known that there is somewhere to go.
        if (to.at == null) _ = try self.must(to);
        const start = from.at orelse start: {
            const found = try self.inSight(from);
            break :start try self.placeOn(&found, from, .press);
        };
        try self.point(start);
        try self.inject(.{ .kind = .mouse_button, .name = "left", .phase = .hold, .x = start[0], .y = start[1] });
        try self.step(1);
        const taken = self.carryTo(from, to, start);
        const end = self.session.injected.mouse orelse start;
        try self.inject(.{ .kind = .mouse_button, .name = "left", .phase = .release, .x = end[0], .y = end[1] });
        try self.step(2);
        return if (try taken) |was_taken| .{ .taken = was_taken } else .done;
    }

    /// With the button down at `start`: off and over to the other place. Whether what is
    /// there takes it; null for what is not carried: a window, a slider's knob, a model.
    fn carryTo(self: *Named, from: Target, to: Target, start: [2]f32) anyerror!?bool {
        const under = hands_ops.pointedAt(self.session, start) orelse self.session.screens.top();
        const far = 2 * ui.interact.drag_distance * (if (under) |instance| screen_ops.scaleOf(self.session, instance) else 1);
        const wide: f32 = @floatFromInt(self.session.ui_width);
        try self.point(.{ if (start[0] + far < wide) start[0] + far else start[0] - far, start[1] });
        const carries = carry_ops.isCarrying(self.session);
        if (!carries and !self.holdsPiece()) {
            return self.refuse("\"{s}\" does not go with the pointer: it has no Draggable, or that says no to this one", .{from.name});
        }
        const goal = to.at orelse goal: {
            const found = try self.inSight(to);
            break :goal try self.placeOn(&found, to, if (carries) .drop else .point);
        };
        try self.point(goal);
        // One frame more: the slot under the pointer has said yes or no by then.
        try self.step(1);
        if (!carries) return null;
        for (self.session.screens.shown()) |instance| {
            for (try self.nodesOf(instance)) |*node| if (node.is_wanted) return node.offer == .takes;
        }
        return false;
    }

    /// Whether the button holds a window, a knob, a model or a bar.
    fn holdsPiece(self: *Named) bool {
        for (self.session.screens.shown()) |instance| switch (instance.view.hold.kind) {
            .knob, .turn, .window, .thumb => return true,
            .none, .press, .page, .letters => {},
        };
        return false;
    }

    fn typeText(self: *Named, text: []const u8) anyerror!Answer {
        if (self.session.screens.typingIn() == null) {
            return self.refuse("no field is typed in; a click on one puts the caret there: {s}", .{try self.nowUp()});
        }
        if (text.len == 0) return .done;
        self.inject(.{ .kind = .text, .name = text }) catch return self.refuse("nothing of that can be typed", .{});
        try self.step(2);
        return .done;
    }

    fn scroll(self: *Named, target: Target, notches: ?f32) anyerror!Answer {
        const found = try self.inSight(target);
        const turned = notches orelse return .done;
        if (turned == 0) return .done;
        const instance = found.instance;
        const at = for (places) |place| {
            const at = pointIn(self.seenOf(found.node()), place);
            if (ui.interact.scrollsAt(instance, found.nodes, at) != null and try self.coverOver(instance, at) == null) break at;
        } else return self.refuse("nothing scrolls at \"{s}\": all there is of it is in sight, or it is behind another screen", .{target.name});
        _ = try self.turnWheel(instance, .{ .at = at, .notches = turned });
        return .done;
    }

    // ─── With a pad ──────────────────────────────────────────────────────────

    fn padTo(self: *Named, target: Target) anyerror!Answer {
        var presses: u32 = 0;
        var found = try self.must(target);
        // Another open window may have the keys: the left stick pressed goes on to the next.
        while (self.session.screens.keys() != found.instance) : (presses += 1) {
            if (presses >= 8 or !self.session.screens.canTurn()) {
                const other = if (self.session.screens.keys()) |instance| instance.name() else "the game";
                return self.refuse("a pad works {s} now and does not come to {s}: \"interactive\": \"focus\" in a window's Screen, or \"captures_input\": true in a menu's", .{ other, found.instance.name() });
            }
            try self.tapPad("leftstick");
            found = try self.must(target);
        }
        var still: u32 = 0;
        while (presses < max_presses) : (presses += 1) {
            const before = focusOf(found.instance);
            const button = switch (try self.nextPress(&found, target)) {
                .there => return .{ .presses = presses },
                .press => |way| switch (way) {
                    .up => "dpup",
                    .down => "dpdown",
                    .left => "dpleft",
                    .right => "dpright",
                },
                .none => return self.refuse("no press of the d-pad leads from \"{s}\" to \"{s}\"; zigame screen <dir> check {f} says how to put that right", .{ self.focusName(found.instance), target.name, shell_word.ofProject(found.instance.name(), "<screen>") }),
            };
            try self.tapPad(button);
            found = try self.must(target);
            still = if (std.meta.eql(before, focusOf(found.instance))) still + 1 else 0;
            if (still == 4) return self.refuse("the d-pad gets no further than \"{s}\" on the way to \"{s}\"", .{ self.focusName(found.instance), target.name });
        }
        return self.refuse("\"{s}\" is more than {d} presses of the d-pad away", .{ target.name, max_presses });
    }

    fn nextPress(self: *Named, found: *const Found, target: Target) anyerror!ui.way.Next {
        const instance = found.instance;
        const nodes = found.nodes;
        const goal: ui.way.Goal = if (found.index) |index| goal: {
            const node = &nodes[index];
            if (node.over and node.part == .option) {
                // The lines of an open list are gone through one by one.
                const lit = if (instance.view.popup) |*popup| popup.lit else null;
                if (lit != null and lit.? + 1 == node.piece) return .there;
                return .{ .press = if (lit != null and lit.? + 1 > node.piece) .up else .down };
            }
            break :goal .{ .node = stopOf(nodes, index) orelse
                return self.refuse("a pad does not stop at \"{s}\": it is a {s}, and neither it nor what it is in can be pressed", .{ target.name, node.kind.componentName() }) };
        } else .{ .row = .{ .list = found.row.?.list, .position = found.row.?.position } };
        const input = ui.interact.Input{
            .is_pad = true,
            .wraps = instance.keyboard != null,
            .tables = &self.session.screen_state.tables,
            .fonts = &self.session.screen_state.fonts,
            .scale = screen_ops.scaleOf(self.session, instance),
            .room = .{ @floatFromInt(self.session.ui_width), @floatFromInt(self.session.ui_height) },
        };
        return ui.way.next(self.arena, instance, nodes, &input, goal);
    }

    fn focusName(self: *Named, instance: *ui.Instance) []const u8 {
        _ = self;
        return instance.world.getName(instance.focus) orelse "nothing";
    }

    // ─── What it says ────────────────────────────────────────────────────────

    fn read(self: *Named, target: Target) anyerror!Answer {
        const found = try self.find(target) orelse return .nothing;
        const instance = found.instance;
        var out: std.Io.Writer.Allocating = .init(self.arena);
        var json: std.json.Stringify = .{ .writer = &out.writer };
        try json.beginObject();
        try json.objectField("screen");
        try json.write(instance.name());
        if (found.row) |row| {
            try json.objectField("row");
            try json.write(row.position + 1);
            try self.writeRow(&json, instance, row);
        }
        if (found.index) |index| try self.writeNode(&json, &found, index) else {
            try json.objectField("name");
            try json.write(instance.world.getName(found.row.?.list) orelse "");
        }
        try json.objectField("seen");
        try json.write(if (found.index) |index| try self.isSeen(&found, index) else false);
        try json.endObject();
        return .{ .widget = out.written() };
    }

    fn writeNode(self: *Named, json: *std.json.Stringify, found: *const Found, index: usize) anyerror!void {
        const node = &found.nodes[index];
        const instance = found.instance;
        try json.objectField("name");
        try json.write(node.name);
        try json.objectField("kind");
        try json.write(node.kind.componentName());
        if (node.part != .none) {
            try json.objectField("part");
            try json.write(@tagName(node.part));
        }
        try json.objectField("text");
        try json.write(if (node.text.len != 0) node.text else try self.wordsIn(found.nodes, index));
        if (isReadable(instance, node)) {
            var buffer: [ui.words.value_room]u8 = undefined;
            if (value_ops.read(self.session, instance, node.entity, if (node.isInRow()) node.row else 0, &buffer)) |value| {
                try json.objectField("value");
                try writeValue(json, value);
            }
        }
        if (node.kind == .bar) {
            try json.objectField("fill");
            try json.write(node.fill);
        }
        if (node.model) |look| {
            try json.objectField("model");
            try json.write(look.name());
        }
        inline for (.{ "x", "y", "w", "h" }) |side| {
            try json.objectField(side);
            try json.write(@field(node.rect, side));
        }
        inline for (.{ "focused", "enabled", "selected" }) |state| {
            try json.objectField(state);
            try json.write(@field(node, state));
        }
        if (node.kind == .list) {
            const list = screen_ops.listOf(self.session, instance, node, found.nodes);
            inline for (.{ "rows", "shown", "first", "last", "chosen" }) |count| {
                try json.objectField(count);
                try json.write(@field(list, count));
            }
        }
    }

    /// The row's own values, by their names.
    fn writeRow(self: *Named, json: *std.json.Stringify, instance: *ui.Instance, row: ListRow) anyerror!void {
        const list = instance.world.getComponent(row.list, components.List) orelse return;
        const set = self.session.screen_state.tables.find(list.getItems()) orelse return;
        const at = set.indexOf(row.identity) orelse return;
        try json.objectField("item");
        try json.beginObject();
        for (set.rows.items[at].fields()) |*field| {
            try json.objectField(field.name);
            try writeValue(json, field.value);
        }
        try json.endObject();
    }

    /// All the words in a box, a line each.
    fn wordsIn(self: *Named, nodes: []const Node, index: usize) error{OutOfMemory}![]const u8 {
        var out: std.Io.Writer.Allocating = .init(self.arena);
        for (nodes[index + 1 ..]) |*node| {
            if (node.depth <= nodes[index].depth) break;
            if (node.text.len == 0 or node.is_ghost or node.part == .link or node.part == .words) continue;
            if (out.written().len != 0) out.writer.writeAll("\n") catch return error.OutOfMemory;
            out.writer.writeAll(node.text) catch return error.OutOfMemory;
        }
        return out.written();
    }
};

/// Where on a box the pointer is tried, in shares of it: the middle first.
const places = [_][2]f32{ .{ 0.5, 0.5 }, .{ 0.25, 0.5 }, .{ 0.75, 0.5 }, .{ 0.5, 0.25 }, .{ 0.5, 0.75 }, .{ 0.1, 0.5 }, .{ 0.9, 0.5 }, .{ 0.05, 0.1 }, .{ 0.95, 0.1 }, .{ 0.05, 0.9 }, .{ 0.95, 0.9 } };

fn pointIn(rect: Rect, share: [2]f32) [2]f32 {
    return .{ rect.x + rect.w * share[0], rect.y + rect.h * share[1] };
}

/// Notches for so many pixels at 1080p: one at least, whole ones.
fn notchesFor(distance: f64) f32 {
    const turned = @round(distance / ui.scroll.wheel_step);
    const least: f64 = if (distance < 0) -1 else 1;
    return @floatCast(if (@abs(turned) < 1) least else turned);
}

/// Whether it stands in that row, or in a list that does.
fn isIn(nodes: []const Node, index: usize, row: ?ListRow) bool {
    const wanted = row orelse return true;
    const around = rowAround(nodes, index) orelse return false;
    return around.list == wanted.list and around.identity == wanted.identity;
}

/// The row a test names for it. What is in a list of a row (docs/UI.md -> "A list in a row")
/// is asked for by that row, the outer list's.
fn rowAround(nodes: []const Node, index: usize) ?ListRow {
    var found: ?ListRow = null;
    var at: ?usize = index;
    while (at) |place| : (at = nodes[place].parent) {
        const node = &nodes[place];
        if (node.isInRow()) found = .{ .list = node.list, .position = node.row_index, .identity = node.row };
    }
    return found;
}

/// Whether it holds something a test can ask for. A password stays where it was typed.
fn isReadable(instance: *const ui.Instance, node: *const Node) bool {
    if (node.part != .none) return false;
    if (instance.world.getComponent(node.entity, components.TextField)) |field| return !field.password;
    return ui.value_layout.isOne(node.kind) or node.kind == .model;
}

fn isPressed(node: *const Node) bool {
    return node.focusable or node.part == .link or node.part == .option;
}

/// The box of a row, when it is laid out.
fn boxOf(nodes: []const Node, row: ListRow) ?usize {
    for (nodes, 0..) |*node, index| {
        if (node.part == .row and node.entity == row.list and node.row == row.identity) return index;
    }
    return null;
}

fn isSaidIn(nodes: []const Node, list: Entity, identity: u32, text: []const u8) bool {
    const row = ListRow{ .list = list, .position = 0, .identity = identity };
    for (nodes, 0..) |*node, index| if (std.mem.eql(u8, node.text, text) and isIn(nodes, index, row)) return true;
    return false;
}

/// The list whose rows it is in, or it: the outermost, as in `rowAround`.
fn listAround(world: anytype, entity: Entity) ?Entity {
    var found: ?Entity = null;
    var at = entity;
    for (0..ui.layout.max_depth) |_| {
        if (world.getComponent(at, components.List) != null) found = at;
        at = world.getParent(at) orelse break;
    }
    return found;
}

/// Whether a press that `taker` takes is one on the thing at `index`: itself, or what it
/// stands in.
fn isWithin(nodes: []const Node, index: usize, taker: usize) bool {
    var at: ?usize = index;
    while (at) |place| : (at = nodes[place].parent) if (place == taker) return true;
    // Another piece of the same widget: a tick box's box, a slider's knob.
    return nodes[taker].entity == nodes[index].entity and nodes[taker].row == nodes[index].row and nodes[index].part == .none;
}

/// The button that something lies on without being in it: the words of a conversation's
/// answer, in a box of their own over it. Both are in one box of the screen, and all of
/// it is over the button.
fn buttonUnder(nodes: []const Node, index: usize) ?usize {
    const words = nodes[index].rect;
    var inside = index;
    while (nodes[inside].parent) |box| : (inside = box) {
        // What fills the screen itself is a backdrop, not a button with words.
        if (nodes[box].parent == null) return null;
        var place = inside;
        while (place > box + 1) {
            place -= 1;
            const node = &nodes[place];
            if (!node.focusable or node.parent != box) continue;
            const under = node.rect;
            if (words.x >= under.x - 1 and words.y >= under.y - 1 and words.right() <= under.right() + 1 and words.bottom() <= under.bottom() + 1) return place;
        }
    }
    return null;
}

/// What has the focus when a pad has come to it: itself, what it stands in, or the button
/// it lies on.
fn stopOf(nodes: []const Node, index: usize) ?usize {
    var at: ?usize = index;
    while (at) |place| : (at = nodes[place].parent) if (nodes[place].focusable) return place;
    if (buttonUnder(nodes, index)) |place| return place;
    // The first thing in a box that is no stop itself.
    for (nodes[index + 1 ..], index + 1..) |*node, place| {
        if (node.depth <= nodes[index].depth) return null;
        if (node.focusable) return place;
    }
    return null;
}

fn nameOf(nodes: []const Node, index: usize) []const u8 {
    const node = &nodes[index];
    return if (node.text.len != 0 and node.part != .none) node.text else if (node.name.len != 0) node.name else node.text;
}

/// The nearest box around it that has a name.
fn aroundOf(nodes: []const Node, index: usize) []const u8 {
    var at = nodes[index].parent;
    while (at) |place| : (at = nodes[place].parent) if (nodes[place].name.len != 0) return nodes[place].name;
    return "the screen";
}

/// Whether one of them is a box at `at` that nobody sees through.
fn hidesAt(nodes: []const Node, at: [2]f32) bool {
    for (nodes) |*node| {
        if (node.is_ghost or node.leaves or !node.isUnder(at[0], at[1])) continue;
        // A picture may have holes, and a ring has one.
        if (node.kind == .image or node.shape != .bar) continue;
        if (node.color[3] * node.drawn.seen >= opaque_from) return true;
    }
    return false;
}

/// How much of a box's own colour hides what is behind it.
const opaque_from: f32 = 0.9;

/// What a thing let go at `at` comes to instead of the place at `index`: another slot, or a
/// box over it that takes nothing. Null when it comes to that place, or when there is none.
fn slotOver(nodes: []const Node, index: usize, at: [2]f32) ?usize {
    if (ui.carry_layout.slotUnder(nodes, at)) |slot| {
        if (isWithin(nodes, index, slot)) return null;
        // A list is any row of it, for a test that names none.
        const is_any_row = nodes[index].part != .row and nodes[slot].part == .row and nodes[slot].entity == nodes[index].entity;
        return if (is_any_row) null else slot;
    }
    if (ui.carry_layout.slotAround(nodes, index) == null) return null;
    const over = ui.carry_layout.coverAt(nodes, at) orelse return null;
    return if (isWithin(nodes, index, over) or isWithin(nodes, over, index)) null else over;
}

fn focusOf(instance: *const ui.Instance) struct { Entity, u32, u32, ?usize } {
    return .{ instance.focus, instance.view.focus_row, instance.view.focus_piece, if (instance.view.popup) |popup| popup.lit else null };
}

/// How far a panel or a list is scrolled, across and down.
fn placeOf(instance: *ui.Instance, entity: Entity) [2]f64 {
    if (instance.view.lists.get(entity)) |held| return .{ 0, held.scroll.offset };
    if (instance.view.areas.get(entity)) |area| return .{ area.x.offset, area.y.offset };
    return .{ 0, 0 };
}

fn isMoving(instance: *ui.Instance, entity: Entity) bool {
    if (instance.view.lists.get(entity)) |held| return held.scroll.isMoving();
    if (instance.view.areas.get(entity)) |area| return area.x.isMoving() or area.y.isMoving();
    return false;
}

fn writeValue(json: *std.json.Stringify, value: ui.data.Value) anyerror!void {
    switch (value) {
        .none => try json.write(null),
        .boolean => |flag| try json.write(flag),
        .number => |number| try json.write(number),
        .text => |text| try json.write(text),
    }
}

test {
    _ = @import("named_hands_tests.zig");
    _ = @import("play_hands_tests.zig");
}
