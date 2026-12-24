//! **The hand** (docs/UI.md -> "Drag and drop"): what a person took from one screen, on its
//! way to a slot of the same or another, with the pointer or with the focus of the keys and
//! a pad.
//!
//! A screen says what was taken from it (`View.taken`, `ui/interact.zig`), and what takes it
//! is asked of every screen's own slots (`ui/carry.zig`). Here is what is between them: the
//! place it is over now, the letting go, and who is told.
//!
//! It is this machine's alone: a rollback runs a frame again without it, and what a drop
//! does to a table is the screen's. A game that keeps its things elsewhere hears `drop`.
const std = @import("std");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const hands_ops = @import("hands_ops.zig");
const screen_ops = @import("screen_ops.zig");
const ui = @import("../ui/mod.zig");
const ui_bindings = @import("../scripting/ui_bindings.zig");
const ui_ops = @import("ui_ops.zig");
const Session = @import("ops.zig").Session;
const log = @import("../util/log.zig").scoped(.ops);

const Node = ui.layout.Node;
const Spot = ui.view.Spot;

/// How far from the corner of what has the focus a thing is held that a pad carries,
/// pixels at 1080p.
const held_beside: [2]f32 = .{ 14, -14 };

pub const State = struct {
    carried: ?ui.carry.Carried = null,
    /// The screen it is from, and its row's place there from 0.
    from: ?*ui.Instance = null,
    place: usize = 0,
    /// It goes with the focus and not with the pointer.
    by_keys: bool = false,
    /// Where the pointer has hold of it, pixels at 1080p from its corner.
    grip: [2]f32 = .{ 0, 0 },
    /// Where the pointer was last, for the frames in which it is outside the window.
    last: [2]f32 = .{ 0, 0 },
    /// It was let go in this frame: only its names are still there, for the rows that hear
    /// of it.
    is_done: bool = false,

    /// Nothing is in the hand of a new world.
    pub fn reset(self: *State) void {
        if (self.carried) |*carried| carried.deinit();
        self.* = .{};
    }
};

/// Whether a person has something in the hand.
pub fn isCarrying(self: *const Session) bool {
    const state = &self.screen_state.hand;
    return state.carried != null and !state.is_done;
}

/// `{drag.…}`: a value of what is in the hand as words, and nothing while nothing is.
pub fn wordsOf(self: *const Session, name: []const u8, buffer: []u8) []const u8 {
    const carried = if (self.screen_state.hand.carried) |*found| found else return "";
    var writer: std.Io.Writer = .fixed(buffer);
    carried.named().get(name).write(&writer) catch {};
    return ui.data.cutText(writer.buffered(), buffer.len);
}

/// `zigame.ui.carried()`: what a person drags now.
pub fn forScript(ctx: *anyopaque) ?ui_bindings.Dragged {
    const self: *Session = @ptrCast(@alignCast(ctx));
    return if (isCarrying(self)) forScripts(self) else null;
}

/// What is in the hand, or was let go in this frame, for `event.drag`.
pub fn forScripts(self: *const Session) ?ui_bindings.Dragged {
    const state = &self.screen_state.hand;
    const carried = if (state.carried) |*found| found else return null;
    // Its window may have been taken down in this very frame.
    const from = for (self.screens.shown()) |instance| {
        if (instance == state.from) break instance;
    } else return null;
    return .{
        .item = if (carried.table_len == 0) null else carried.row(),
        .place = state.place,
        .list = carried.table(),
        .value = carried.named().get("value"),
        .screen = from.name(),
        .widget = from.world.getName(carried.spot.entity) orelse "",
    };
}

// ─── A frame of it ───────────────────────────────────────────────────────────

/// **Before the screens have their hands**: where it is, and whether it is let go. The
/// presses that do that go no further.
pub fn tick(self: *Session, input: *ui.stack.Input) void {
    if (self.resimulating) return;
    const state = &self.screen_state.hand;
    if (state.is_done) letGo(self);
    const carried = if (state.carried) |*found| found else return;
    if (!isStillThere(self) or input.menu_click) {
        input.menu_click = false;
        return letGo(self);
    }
    const target = if (state.by_keys) placeOfFocus(self) else placeOfPointer(self, input);
    const released = if (state.by_keys) input.accept or input.grab else !input.held;
    const halves = state.by_keys and input.grab;
    input.accept = false;
    input.grab = false;
    input.click = false;
    input.held = false;
    input.menu = false;
    input.pin = false;
    input.pin_click = false;
    mark(self, carried, if (target.node) |node| ui.carry_layout.spotOf(node) else .{}, target.instance);
    if (!released) return;
    if (target.is_home) return if (halves) halve(self, carried) else letGo(self);
    const node = target.node orelse {
        // Beside every slot: on a window it is where it was, beside them all it is thrown
        // away, and a pad goes on with it.
        if (state.by_keys) return;
        return if (target.is_beside) discard(self) else letGo(self);
    };
    if (node.offer == .takes) return drop(self, carried, target.instance.?, node);
    tell(self, target.instance.?, .refuse, ui.carry_layout.spotOf(node));
    if (!state.by_keys) finish(self);
}

/// **After them**: what a screen says was taken from it is in the hand now.
pub fn settle(self: *Session) void {
    if (self.resimulating) return;
    for (self.screens.shown()) |instance| {
        const taken = instance.view.taken orelse continue;
        instance.view.taken = null;
        if (isCarrying(self)) continue;
        take(self, instance, taken) catch |err| log.warn("nothing was taken: {s}", .{@errorName(err)});
    }
}

/// Back puts it where it was, and does nothing else then.
pub fn putBack(self: *Session) bool {
    if (self.resimulating or !isCarrying(self)) return false;
    const instance = self.screens.keys() orelse self.screen_state.hand.from orelse return false;
    if (!screen_ops.isBackOn(self, instance)) return false;
    letGo(self);
    return true;
}

fn take(self: *Session, instance: *ui.Instance, taken: ui.view.Taken) error{OutOfMemory}!void {
    const world = &instance.world;
    const draggable = world.getComponent(taken.spot.entity, components.Draggable) orelse return;
    const state = &self.screen_state.hand;
    state.reset();
    var names = ui.names.Names{ .sources = ui_ops.sourcesOf(self, world, &instance.view) };
    names.own = names.sources.own;
    var place = ui.carry.Place{ .world = world, .spot = taken.spot, .outside = names.outside(), .strings = &self.strings };
    var table: []const u8 = "";
    if (ui.names.rowOf(names.sources.own.?, taken.spot.entity, taken.spot.row)) |found| {
        place.row = &found.set.rows.items[found.index];
        place.index = found.index;
        if (world.getComponent(taken.spot.entity, components.List)) |list| table = list.getItems();
    }
    var buffer: [ui.words.value_room]u8 = undefined;
    const scope = place.scope(null);
    var value = ui.words.into(&buffer, draggable.getValue(), &scope);
    if (value.len == 0) if (place.row) |row| {
        for ([_][]const u8{ ui.data.id_field, "name" }) |name| {
            var writer: std.Io.Writer = .fixed(&buffer);
            row.get(name).write(&writer) catch {};
            value = ui.data.cutText(writer.buffered(), buffer.len);
            if (value.len != 0) break;
        }
    };
    if (value.len == 0) value = world.getName(taken.spot.entity) orelse "";
    state.carried = try .of(self.allocator, &place, table, value);
    const carried = &state.carried.?;
    state.from = instance;
    state.place = place.index;
    state.by_keys = taken.by_keys;
    state.grip = taken.grip;
    state.last = self.screen_state.hands.pointer orelse .{ 0, 0 };
    carried.size = taken.size;
    if (taken.is_half) try carried.halve();
    tell(self, instance, .drag, taken.spot);
    const at = if (taken.by_keys) placeOfFocus(self) else Target{ .instance = instance };
    if (taken.by_keys) hold(self, at.corner) else hold(self, state.last);
    mark(self, carried, .{}, null);
}

fn halve(self: *Session, carried: *ui.carry.Carried) void {
    carried.halve() catch return letGo(self);
    if (self.screen_state.hand.from) |from| from.view.touch();
}

/// Whether the screen it is from is up and it is in its list as it was.
fn isStillThere(self: *Session) bool {
    const state = &self.screen_state.hand;
    const carried = &state.carried.?;
    const from = for (self.screens.shown()) |instance| {
        if (instance == state.from) break instance;
    } else return false;
    if (!from.world.hasComponent(carried.spot.entity, components.Draggable)) return false;
    if (carried.table_len == 0) return true;
    const set = self.screen_state.tables.find(carried.table()) orelse return false;
    return set.indexOf(carried.spot.row) != null;
}

// ─── Where it is ─────────────────────────────────────────────────────────────

const Target = struct {
    instance: ?*ui.Instance = null,
    /// The slot, when it is over another than its own place.
    node: ?*const Node = null,
    /// It is over the place it is from.
    is_home: bool = false,
    /// Nothing of the screen is there at all.
    is_beside: bool = false,
    /// Where what has the focus begins, window pixels.
    corner: ?[2]f32 = null,
};

fn placeOfPointer(self: *Session, input: *const ui.stack.Input) Target {
    const state = &self.screen_state.hand;
    if (input.pointer) |at| state.last = at;
    const at = state.last;
    hold(self, at);
    const instance = hands_ops.pointedAt(self, at) orelse return .{ .is_beside = true };
    const nodes = screen_ops.screenNodes(self, instance, self.ui_width, self.ui_height) catch return .{ .instance = instance };
    const index = ui.carry_layout.slotUnder(nodes, at);
    const is_home = if (index) |found| nodes[found].offer == .home else false;
    return .{
        .instance = instance,
        .node = if (index != null and !is_home) &nodes[index.?] else null,
        .is_home = is_home,
        .is_beside = index == null and !ui.interact.isOver(nodes, at),
    };
}

fn placeOfFocus(self: *Session) Target {
    const instance = self.screens.keys() orelse return .{ .instance = self.screen_state.hand.from };
    const nodes = screen_ops.screenNodes(self, instance, self.ui_width, self.ui_height) catch return .{ .instance = instance };
    const spot = Spot{ .entity = instance.focus, .row = instance.view.focus_row, .piece = instance.view.focus_piece };
    const index = ui.popup.nodeOf(nodes, spot) orelse return .{ .instance = instance };
    const corner = [2]f32{ nodes[index].rect.x, nodes[index].rect.y };
    hold(self, corner);
    const slot = ui.carry_layout.slotAround(nodes, index);
    const state = &self.screen_state.hand;
    // (A list that only gives is no slot, and what is taken from it goes back all the same.)
    const lifted = ui.carry_layout.liftAround(nodes, index);
    const is_home = instance == state.from and lifted != null and ui.carry_layout.spotOf(&nodes[lifted.?]).is(state.carried.?.spot);
    return .{
        .instance = instance,
        .node = if (slot != null and !is_home) &nodes[slot.?] else null,
        .is_home = is_home,
        .corner = corner,
    };
}

/// It is drawn there from now on: with the pointer where that has hold of it, beside what
/// has the focus otherwise.
fn hold(self: *Session, at: ?[2]f32) void {
    const state = &self.screen_state.hand;
    const carried = &state.carried.?;
    const from = state.from orelse return;
    const point = at orelse return;
    const scale = screen_ops.scaleOf(self, from);
    const now: [2]f32 = if (state.by_keys)
        .{ point[0] / scale + held_beside[0], point[1] / scale + held_beside[1] }
    else
        .{ point[0] / scale - state.grip[0], point[1] / scale - state.grip[1] };
    if (std.meta.eql(now, carried.at)) return;
    carried.at = now;
    from.view.touch();
}

/// Every slot of every screen says what it says to it, and one of them that it would go
/// there.
fn mark(self: *Session, carried: *const ui.carry.Carried, wanted: Spot, target: ?*const ui.Instance) void {
    for (self.screens.shown()) |instance| instance.view.setCarried(carried, if (instance == target) wanted else .{});
}

// ─── Letting go ──────────────────────────────────────────────────────────────

fn drop(self: *Session, carried: *ui.carry.Carried, instance: *ui.Instance, node: *const Node) void {
    const spot = ui.carry_layout.spotOf(node);
    var names = ui.names.Names{ .sources = ui_ops.sourcesOf(self, &instance.world, &instance.view) };
    names.own = names.sources.own;
    var place = ui.carry.Place{ .world = &instance.world, .spot = spot, .outside = names.outside(), .strings = &self.strings };
    if (ui.names.rowOf(names.sources.own.?, spot.entity, spot.row)) |found| {
        place.row = &found.set.rows.items[found.index];
        place.index = found.index;
    }
    const row = carried.put(&self.screen_state.tables, &place) catch |err| {
        log.warn("\"{s}\" is where it was: {s}", .{ instance.world.getName(carried.spot.entity) orelse "", @errorName(err) });
        return letGo(self);
    };
    const landed = Spot{ .entity = spot.entity, .row = row };
    tell(self, instance, .drop, landed);
    finish(self);
    if (row == 0 or spot.row == 0) return;
    // What was put somewhere is what a person goes on with.
    if (instance.takesKeys()) {
        instance.focus = spot.entity;
        instance.view.setFocusPlace(row, 0);
        instance.view.touch();
    }
}

/// It was let go beside every window.
fn discard(self: *Session) void {
    const state = &self.screen_state.hand;
    const carried = &state.carried.?;
    const from = state.from orelse return letGo(self);
    const draggable = from.world.getComponent(carried.spot.entity, components.Draggable) orelse return letGo(self);
    if (draggable.away == .clear) carried.clear(&self.screen_state.tables) catch |err| log.warn("nothing was cleared: {s}", .{@errorName(err)});
    tell(self, from, .discard, carried.spot);
    finish(self);
}

/// It is let go: nothing shows it any more, and its names go when the rows of this frame
/// have run.
fn finish(self: *Session) void {
    for (self.screens.shown()) |instance| instance.view.setCarried(null, .{});
    self.screen_state.hand.is_done = true;
}

/// Nothing is in the hand any more, and nobody is told.
pub fn letGo(self: *Session) void {
    finish(self);
    self.screen_state.hand.reset();
}

/// The rows and the scripts hear it in this frame.
fn tell(self: *Session, instance: *ui.Instance, kind: event_bus.Kind, spot: Spot) void {
    const carried = if (self.screen_state.hand.carried) |*found| found else return;
    var event = event_bus.Event{ .kind = kind, .source = spot.entity, .row = spot.row };
    var buffer: [ui.words.value_room]u8 = undefined;
    event.setName(carried.valueIn(&buffer));
    instance.bus.emitNextFrame(event);
}

test {
    _ = @import("carry_ops_tests.zig");
    _ = @import("corner_cases_tests.zig");
}
