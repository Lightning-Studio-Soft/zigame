//! **What a person's hands do to a screen in one frame** (docs/UI.md ->
//! "Navigation", "Scrolling", "Lists"): the pointer, the wheel, the sticks and the
//! keys, on the rectangles the painter drew. It moves the focus, scrolls, chooses
//! rows, and puts what was pressed on the screen's bus; what a press then does is
//! the reaction rows' business (`stack.zig`).
//!
//! A row of a list is walked by its place, not by where it is drawn: only the rows
//! in sight are laid out, and the next one down has to be reachable all the same.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");
const model_view = @import("../components/model_view.zig");
const event_bus = @import("../components/event_bus.zig");
const layout = @import("layout.zig");
const list_layout = @import("list_layout.zig");
const bindings = @import("bindings.zig");
const navigation = @import("navigation.zig");
const scroll_mod = @import("scroll.zig");
const view_mod = @import("view.zig");
const data = @import("data.zig");
const fonts_mod = @import("fonts.zig");
const font_metrics = @import("font_metrics.zig");
const stack = @import("stack.zig");
const typing_mod = @import("typing.zig");
const options_mod = @import("options.zig");
const menus = @import("menus.zig");
const motion_layout = @import("motion_layout.zig");
const carry_layout = @import("carry_layout.zig");
const popup_mod = @import("popup.zig");
const tip_input = @import("tip_input.zig");
const value_layout = @import("value_layout.zig");
const values = @import("values.zig");
const walk_mod = @import("walk.zig");
const window_input = @import("window_input.zig");
const windows_mod = @import("windows.zig");
const words = @import("words.zig");

const Entity = sparse_set.Entity;
const null_entity = sparse_set.null_entity;
const Node = layout.Node;
const List = components.List;
const ListView = view_mod.ListView;
const Scroll = scroll_mod.Scroll;
const Spot = view_mod.Spot;
const Direction = navigation.Direction;

/// How far the pointer goes, in pixels at 1080p, before what it holds is dragged
/// and no longer pressed.
pub const drag_distance: f32 = 8;
/// How many degrees a model turns for each pixel at 1080p it is dragged, and in a frame
/// for a stick that is pushed all the way.
const drag_turn: f64 = 0.5;
const stick_turn: f64 = 3;
/// Two presses on one thing within this many frames are a double one.
pub const double_press_frames: u32 = 24;

/// The input one screen's frame reads. Everything is "this frame": a press,
/// not a hold, because a menu that scrolls at 60 items a second is unusable.
pub const Input = struct {
    up: bool = false,
    down: bool = false,
    left: bool = false,
    right: bool = false,
    accept: bool = false,
    back: bool = false,
    /// Where the pointer is, in the window's pixels, or null.
    pointer: ?[2]f32 = null,
    /// The pointer MOVED since the last frame (or has just appeared). Only a
    /// moving pointer takes the focus: one resting over a button must not pin
    /// it there against the keyboard and the pad (docs/UI.md -> "Navigation").
    pointer_moved: bool = false,
    /// The pointer's main button went down this frame.
    click: bool = false,
    /// …and is down.
    held: bool = false,
    /// Notches the wheel turned: more than 0 is away from the person.
    wheel: f32 = 0,
    /// A stick that scrolls, −1…1: right and down are more than 0.
    stick: [2]f32 = .{ 0, 0 },
    /// The other one, which moves a window that is held.
    lean: [2]f32 = .{ 0, 0 },
    /// Page Down (1) and Page Up (−1).
    page: i8 = 0,
    /// End (1) and Home (−1).
    edge: i8 = 0,
    /// The next page of the screen's tabs (1) and the one before (−1): a pad's shoulder
    /// buttons, Ctrl+Tab.
    tab: i8 = 0,
    /// The tooltip that is up stays: the pointer's middle button, and a pad's right stick
    /// pressed. (Shift+Enter is accept with `shift`.)
    pin_click: bool = false,
    /// What can be done with a thing: the pointer's right button, and the menu key,
    /// Shift+F10 or a pad's north.
    menu_click: bool = false,
    menu: bool = false,
    pin: bool = false,
    /// The thing with the focus goes into the hand: a pad's west, Ctrl+X.
    grab: bool = false,
    shift: bool = false,
    /// The keys and the pads work this screen, so something in it always has the
    /// focus. Off for a window only the pointer works: what is pressed gets it.
    walks: bool = true,
    /// The keyboard as the field that is typed in reads it. Then the arrows and
    /// Enter above are a pad's alone.
    typed: ?*const typing_mod.Keys = null,
    /// The walk came from keys that type nothing (the arrows): a field it comes to
    /// is typed in. W, A, S, D and a pad only put the focus on it.
    is_arrows: bool = false,
    /// A pad was used last: what is typed needs a keyboard on the screen.
    is_pad: bool = false,
    /// A walk off one side comes in at the other: the keys of a keyboard on the
    /// screen are far apart for a pad.
    wraps: bool = false,
    /// The tables the lists show, and the faces words are measured with.
    tables: ?*const data.Store = null,
    fonts: ?*fonts_mod.Fonts = null,
    /// Physical pixels for one pixel at 1080p.
    scale: f32 = 1,
    /// How big the screen is, physical pixels, and where the windows of the others are, in
    /// pixels at 1080p: what is dragged comes to stand at them.
    room: [2]f32 = .{ 0, 0 },
    others: []const windows_mod.Box = &.{},
    /// Who writes what a widget changes outside its screen: a variable, an option.
    writer: ?values.Writer = null,
    /// A rollback runs a frame of a match again: what the screen keeps itself has been
    /// changed already.
    is_rerun: bool = false,

    /// What the keys and the pads pressed in this frame was for something else.
    pub fn dropPresses(self: *Input) void {
        self.up = false;
        self.down = false;
        self.left = false;
        self.right = false;
        self.accept = false;
        self.back = false;
        self.page = 0;
        self.edge = 0;
        self.tab = 0;
        self.pin = false;
        self.menu = false;
        self.grab = false;
    }

    /// The keys and the pads are another screen's.
    pub fn dropKeys(self: *Input) void {
        const given = self.*;
        self.* = .{
            .pointer = given.pointer,
            .pointer_moved = given.pointer_moved,
            .click = given.click,
            .pin_click = given.pin_click,
            .menu_click = given.menu_click,
            .held = given.held,
            .wheel = given.wheel,
            .shift = given.shift,
            .walks = false,
            .is_pad = given.is_pad,
            .tables = given.tables,
            .fonts = given.fonts,
            .scale = given.scale,
            .room = given.room,
            .others = given.others,
            .writer = given.writer,
            .is_rerun = given.is_rerun,
        };
    }

    /// Whatever is pressed, turned or moved is somebody else's: the pointer is where it is,
    /// and that is all.
    pub fn dropAll(self: *Input) void {
        const given = self.*;
        self.* = .{
            .pointer = given.pointer,
            .walks = given.walks,
            .is_pad = given.is_pad,
            .tables = given.tables,
            .fonts = given.fonts,
            .scale = given.scale,
            .room = given.room,
            .others = given.others,
            .writer = given.writer,
        };
    }

    /// The pointer is on another screen.
    pub fn dropPointer(self: *Input) void {
        self.pointer = null;
        self.pointer_moved = false;
        self.click = false;
        self.pin_click = false;
        self.menu_click = false;
        self.held = false;
        self.wheel = 0;
    }
};

/// **Whether a press at `at` is this screen's**: on something that answers, or on
/// a box it draws. Words, pictures and bars alone let it through to the game.
pub fn isOver(nodes: []const Node, at: [2]f32) bool {
    for (nodes) |*node| {
        if (node.is_ghost or !node.isUnder(at[0], at[1])) continue;
        switch (node.kind) {
            .button, .list, .field, .part => return true,
            .panel, .tabs => if (isBox(node)) return true,
            else => if (node.focusable) return true,
        }
    }
    return false;
}

/// The same of what it draws over every screen: a tooltip that is pinned.
pub fn isOverAll(nodes: []const Node, at: [2]f32) bool {
    var index = nodes.len;
    while (index > 0 and nodes[index - 1].over) index -= 1;
    return isOver(nodes[index..], at);
}

pub fn isBox(node: *const Node) bool {
    return node.color[3] > 0 or (node.border > 0 and node.border_color[3] > 0) or node.texture.len != 0;
}

/// One frame of `input` on a screen laid out as `nodes`: the same list the painter
/// draws, so what a person presses and what they see never disagree.
pub fn apply(instance: *stack.Instance, nodes: []const Node, input: Input) void {
    var hands = Hands{ .instance = instance, .view = &instance.view, .nodes = nodes, .input = &input };
    hands.view.clock +%= 1;
    hands.view.taken = null;
    hands.view.copied.clearRetainingCapacity();
    if (hands.view.popup != null) return hands.workPopup();
    if (hands.desk().work()) return hands.dropTip();
    hands.settleTabs();
    hands.point();
    hands.settleFocus();
    hands.typeKeys() catch {};
    // A slider with the focus takes the two ways it goes itself, a model that turns the
    // two it is turned.
    if (input.up and !hands.nudge(.up)) hands.walk(.up);
    if (input.down and !hands.nudge(.down)) hands.walk(.down);
    if (input.left and !hands.nudge(.left)) hands.walk(.left);
    if (input.right and !hands.nudge(.right)) hands.walk(.right);
    if (input.page != 0) hands.turnPage(input.page);
    if (input.edge != 0) hands.toEdge(input.edge);
    if (input.tab != 0) hands.turnTabs(input.tab);
    hands.wheel();
    hands.stick();
    // Two ways to press: accept presses whatever has the focus, the pointer what
    // is UNDER it. They are `or`, never one overriding the other — a click
    // somewhere empty must not swallow a keyboard press in the same frame.
    const pins = input.accept and input.shift and hands.view.tips.is_up;
    if (!hands.hold() and input.accept and !pins) hands.accept();
    if (input.grab and !input.is_rerun) if (hands.focusIndex()) |index| hands.lift(index);
    hands.settleMenu();
    hands.settleTips(pins) catch {};
}

/// Where one press of an arrow, or of a pad's d-pad, leads the focus.
pub const Way = union(enum) {
    /// There is nothing that way, or the press is for something else.
    nowhere,
    /// Something drawn: its place among the nodes.
    node: usize,
    /// Another row of the list the step began in, drawn or not: the same widget in it, or
    /// the nearest that is there.
    row: Row,

    pub const Row = struct {
        /// The list, the row's place among those shown, and its identity in the table.
        list: Entity,
        position: usize,
        identity: u32,
    };
};

/// **Where the focus would go from `spot`**, with nothing moved by asking: for whoever
/// looks for a way through a screen before it is walked (`way.zig`).
pub fn whereTo(instance: *stack.Instance, nodes: []const Node, input: *const Input, spot: Spot, direction: Direction) Way {
    const hands = Hands{ .instance = instance, .view = &instance.view, .nodes = nodes, .input = input };
    const index = indexOf(nodes, spot);
    // A slider takes the two ways it goes itself, a model that turns the two it is turned.
    if (index) |at| if (hands.stepOn(&nodes[at], direction) != null) return .nowhere;
    return switch (hands.wayFrom(spot, hands.listAt(spot), direction)) {
        .node => |found| .{ .node = hands.landing(spot, found) },
        else => |way| way,
    };
}

/// What takes a press of the pointer at `at`, of what a screen draws.
pub fn takesAt(instance: *stack.Instance, nodes: []const Node, at: [2]f32) ?usize {
    const input = Input{ .pointer = at };
    const hands = Hands{ .instance = instance, .view = &instance.view, .nodes = nodes, .input = &input };
    return hands.under();
}

/// The page that turns when the wheel is turned at `at`: a panel's or a list's place among
/// the nodes.
pub fn scrollsAt(instance: *stack.Instance, nodes: []const Node, at: [2]f32) ?usize {
    const input = Input{ .pointer = at };
    const hands = Hands{ .instance = instance, .view = &instance.view, .nodes = nodes, .input = &input };
    var around = hands.areaAround(hands.drawnUnder());
    while (around) |area| : (around = hands.areaOutside(area)) if (area.canScroll()) return area.index;
    return null;
}

/// Something that scrolls: a panel, or a list.
const Area = struct {
    entity: Entity,
    index: usize,
    x: ?*Scroll = null,
    y: ?*Scroll = null,
    list: ?*ListView = null,

    fn canScroll(self: *const Area) bool {
        if (self.x) |scroll| if (scroll.canScroll()) return true;
        if (self.y) |scroll| if (scroll.canScroll()) return true;
        return false;
    }
};

/// The list the focus is in, and where in it.
const InList = struct {
    entity: Entity,
    list: *const List,
    held: *ListView,
    set: *const data.Set,
    position: usize,

    fn identityAt(self: *const InList, position: usize) u32 {
        return if (self.held.rowAt(self.set, position)) |row| row.identity else 0;
    }

    fn across(self: *const InList) usize {
        return @max(self.held.geometry.across, 1);
    }

    fn wayTo(self: *const InList, position: usize) Way {
        return .{ .row = .{ .list = self.entity, .position = position, .identity = self.identityAt(position) } };
    }
};

/// **What a button types** (`type_text`, `type_key`) into the field `entity`, whether
/// or not somebody types in it. What it comes to is said in the next frame: this is
/// called while this one is being told.
pub fn typeInto(instance: *stack.Instance, nodes: []const Node, entity: Entity, input: Input) typing_mod.Said {
    var hands = Hands{ .instance = instance, .view = &instance.view, .nodes = nodes, .input = &input, .says_later = true };
    const index = indexOf(nodes, .{ .entity = entity }) orelse return .{};
    if (!nodes[index].enabled) return .{};
    return hands.typeIn(index, input.typed orelse return .{}) catch .{};
}

const Hands = struct {
    instance: *stack.Instance,
    view: *view_mod.View,
    nodes: []const Node,
    input: *const Input,
    says_later: bool = false,

    // ─── The pointer over things ─────────────────────────────────────────────

    /// What is under the pointer lights up, and MOVING onto something focuses it,
    /// which is what makes a mouse and a gamepad feel like one thing. A pointer at
    /// rest does nothing: left over a button it would pin the focus there, and
    /// neither the d-pad nor the arrow keys could move it.
    fn point(self: *Hands) void {
        const target = self.under();
        const holds = self.view.hold.kind;
        const seen = if (holds == .page) null else target;
        var spot = Spot{};
        var row = Spot{};
        if (seen) |index| {
            const node = &self.nodes[index];
            spot = spotOf(node);
            if (node.list != null_entity and node.part != .header_cell) row = .{ .entity = node.list, .row = node.row };
        }
        if (holds == .thumb) spot = self.view.hold.spot;
        self.view.setHover(spot, row);
        self.lightButtons(if (spot.row == 0) spot.entity else null_entity);
        if (self.hasWindows()) self.desk().point(self.drawnUnder(), target);
        if (!self.view.motions.isEmpty()) motion_layout.point(&self.view.motions, self.nodes, self.drawnUnder());
        const index = target orelse return;
        // The bar of a window is only passed on the way to what is in it.
        if (self.nodes[index].part == .title_bar or self.nodes[index].part == .window_button) return;
        // Nor does it take the focus from a field somebody types in.
        if (self.view.typing != null_entity) return;
        if (self.input.walks and self.input.pointer_moved and holds == .none and self.nodes[index].focusable) self.focusOn(spot, .pointer);
    }

    /// The windows of the screen in the same hands (`window_input.zig`).
    fn desk(self: *const Hands) window_input.Desk {
        return .{ .view = self.view, .world = &self.instance.world, .nodes = self.nodes, .input = self.input };
    }

    fn hasWindows(self: *const Hands) bool {
        return self.instance.world.entitiesWith(components.Window).len != 0;
    }

    fn dropTip(self: *Hands) void {
        if (self.view.tips.drop(self.view.allocator)) self.view.touch();
    }

    /// `Button.hovered`, for whoever reads the component: written only when it
    /// changes, or every frame would count as a change to the screen.
    fn lightButtons(self: *Hands, hovered: Entity) void {
        const world = &self.instance.world;
        for (world.entitiesWith(components.Button)) |entity| {
            const button = world.getComponent(entity, components.Button) orelse continue;
            if (button.hovered == (entity == hovered)) continue;
            if (world.getComponentMut(entity, components.Button)) |changed| changed.hovered = entity == hovered;
        }
    }

    /// The thing under the pointer that takes a press: what is drawn last is on top.
    fn under(self: *const Hands) ?usize {
        const at = self.input.pointer orelse return null;
        var index = self.nodes.len;
        while (index > 0) {
            index -= 1;
            const node = &self.nodes[index];
            if (!self.isReachable(node) or !node.isUnder(at[0], at[1])) continue;
            // A link that goes on in the next line is one link: the walk stops at its
            // first piece, the pointer at any.
            if (node.focusable or isBar(node) or node.part == .link) return index;
            // What stands over the screen hides what is under it.
            if (node.over and isBox(node)) return null;
            // Nor does a press go through a window to the one behind it.
            if (node.kind == .panel and self.instance.world.getComponent(node.entity, components.Window) != null) return null;
        }
        return null;
    }

    /// While a list is open over the screen nothing else on it is there to be pressed;
    /// what is only looked at never is.
    fn isReachable(self: *const Hands, node: *const Node) bool {
        return !node.is_ghost and (node.over or self.view.popup == null);
    }

    /// Whatever is drawn under the pointer, pressable or not: where a wheel's turn
    /// and a page's drag begin.
    fn drawnUnder(self: *const Hands) ?usize {
        const at = self.input.pointer orelse return null;
        var index = self.nodes.len;
        while (index > 0) {
            index -= 1;
            const node = &self.nodes[index];
            if (!self.isReachable(node)) continue;
            if (node.kind != .screen and node.isUnder(at[0], at[1])) return index;
        }
        return null;
    }

    // ─── What scrolls ────────────────────────────────────────────────────────

    fn areaAt(self: *const Hands, index: usize) ?Area {
        const node = &self.nodes[index];
        switch (node.kind) {
            .list => {
                const held = self.view.lists.get(node.entity) orelse return null;
                return .{ .entity = node.entity, .index = index, .y = &held.scroll, .list = held };
            },
            .panel => {
                const panel = self.instance.world.getComponent(node.entity, components.Panel) orelse return null;
                if (panel.scroll == .none) return null;
                const area = self.view.areas.get(node.entity) orelse return null;
                return .{
                    .entity = node.entity,
                    .index = index,
                    .x = if (panel.scroll.isHorizontal()) &area.x else null,
                    .y = if (panel.scroll.isVertical()) &area.y else null,
                };
            },
            .field => {
                if (node.scroll == .none) return null;
                const area = self.view.areas.get(node.entity) orelse return null;
                return .{ .entity = node.entity, .index = index, .y = &area.y };
            },
            .part => {
                if (node.part != .popup) return null;
                const list = if (self.view.popup) |*held| held else return null;
                return .{ .entity = node.entity, .index = index, .y = &list.scroll };
            },
            else => return null,
        }
    }

    /// The area a node is in or is, then the one around that, and so on out.
    fn areaAround(self: *const Hands, start: ?usize) ?Area {
        var at = start;
        while (at) |index| : (at = self.nodes[index].parent) {
            if (self.areaAt(index)) |area| return area;
        }
        return null;
    }

    fn areaOutside(self: *const Hands, area: Area) ?Area {
        return self.areaAround(self.nodes[area.index].parent);
    }

    fn areaNamed(self: *const Hands, entity: Entity) ?Area {
        for (self.nodes, 0..) |*node, index| {
            if (node.entity == entity and (node.kind == .list or node.kind == .panel or node.kind == .field or node.part == .popup)) return self.areaAt(index);
        }
        return null;
    }

    /// Where a stick or a page key scrolls: around the focus, else the biggest
    /// page on the screen.
    fn areaForKeys(self: *const Hands) ?Area {
        if (self.view.popup) |*list| return self.areaNamed(list.owner.entity);
        var around = self.areaAround(self.focusIndex());
        while (around) |area| : (around = self.areaOutside(area)) {
            if (area.canScroll()) return area;
        }
        var best: ?Area = null;
        var most: f32 = 0;
        for (self.nodes, 0..) |*node, index| {
            const area = self.areaAt(index) orelse continue;
            if (!area.canScroll() or !node.isSeen()) continue;
            const size = node.rect.w * node.rect.h;
            if (size <= most) continue;
            most = size;
            best = area;
        }
        return best;
    }

    /// A page somebody took hold of goes where they take it, not to the row that
    /// was to come into sight.
    fn letGo(area: Area) void {
        if (area.list) |held| held.wanted = 0;
    }

    /// A wheel turns the innermost page under the pointer that still goes that
    /// way; with Shift, and over a page that only goes sideways, it goes sideways.
    fn wheel(self: *Hands) void {
        const turned = self.input.wheel;
        if (turned == 0 or !std.math.isFinite(turned)) return;
        const distance = -@as(f64, turned) * scroll_mod.wheel_step;
        var around = self.areaAround(self.drawnUnder());
        while (around) |area| : (around = self.areaOutside(area)) {
            const scroll = if (self.input.shift) area.x orelse area.y else area.y orelse area.x;
            const page = scroll orelse continue;
            if (!page.by(distance)) continue;
            letGo(area);
            self.scrolled(area);
            return;
        }
    }

    fn stick(self: *Hands) void {
        var push = self.input.stick;
        if (self.turnWithStick(push[0])) push[0] = 0;
        if (push[0] == 0 and push[1] == 0) return;
        const area = self.areaForKeys() orelse return;
        var moved = false;
        if (area.y) |scroll| moved = scroll.push(push[1] * scroll_mod.stick_step) or moved;
        if (area.x) |scroll| moved = scroll.push(push[0] * scroll_mod.stick_step) or moved;
        if (!moved) return;
        letGo(area);
        self.scrolled(area);
    }

    /// A model with the focus turns with a stick pushed to a side, and is said to have been
    /// turned once that is let go, as it is when it leaves a hand.
    fn turnWithStick(self: *Hands, push: f32) bool {
        const view = self.view;
        if (push == 0) {
            if (view.stick_turns.entity != null_entity) self.say(.submit, view.stick_turns);
            view.stick_turns = .{};
            return false;
        }
        const index = self.focusIndex() orelse return false;
        const node = &self.nodes[index];
        if (node.kind != .model) return false;
        view.stick_turns = spotOf(node);
        self.turnTo(view.stick_turns, node.value + push * stick_turn);
        return true;
    }

    /// A page moved by hand: a chat that was left at its end follows it again.
    fn scrolled(self: *Hands, area: Area) void {
        if (area.list) |held| held.follows = held.scroll.isAtEnd();
        self.view.touch();
    }

    // ─── The pointer's button ────────────────────────────────────────────────

    /// What the button holds, from the frame it goes down to the one it comes up.
    /// True when that pressed something: accept in the same frame is then the same
    /// press.
    ///
    /// Outside a page a press counts as it goes down, as it always did. In one it
    /// counts as it comes up, because until then it may be the page that is meant.
    fn hold(self: *Hands) bool {
        const view = self.view;
        if (self.input.click) {
            view.hold = .{};
            view.setPressed(.{});
            const target = self.under();
            // A press anywhere else is the end of typing.
            if (target == null or self.nodes[target.?].entity != view.typing) self.endTyping();
            return self.takeHold();
        }
        if (view.hold.kind == .none) return false;
        const at = self.input.pointer;
        if (self.input.held and at != null) {
            self.drag(at.?);
            return false;
        }
        const held = view.hold;
        view.hold = .{};
        view.setPressed(.{});
        switch (held.kind) {
            .press => {
                const index = self.under() orelse return false;
                if (at == null or !spotOf(&self.nodes[index]).is(held.spot)) return false;
                self.press(index);
                return true;
            },
            .page => if (self.areaNamed(held.area)) |area| {
                if (area.x) |scroll| scroll.fling(held.speed[0]);
                if (area.y) |scroll| scroll.fling(held.speed[1]);
            },
            // Let go: the number is the one that is meant.
            .knob, .turn => self.say(.submit, held.spot),
            .window => self.desk().release(),
            .thumb, .letters, .none => {},
        }
        return false;
    }

    /// The button went down: on a bar, on something in a page, or on something
    /// that is pressed at once.
    fn takeHold(self: *Hands) bool {
        const at = self.input.pointer orelse return false;
        const view = self.view;
        const target = self.under();
        if (self.hasWindows()) {
            if (self.desk().take(at, self.drawnUnder(), target)) {
                view.hold = .{ .kind = .window, .at = at, .last = at };
                return false;
            }
            if (target) |index| if (self.nodes[index].part == .title_bar) return false;
        }
        if (target) |index| if (isBar(&self.nodes[index])) {
            self.takeBar(index, at);
            return false;
        };
        if (target) |index| if (self.nodes[index].kind == .field) {
            self.takeLetters(index, at) catch {};
            return true;
        };
        if (target) |index| if (self.nodes[index].kind == .slider) {
            view.hold = .{ .kind = .knob, .spot = spotOf(&self.nodes[index]), .at = at, .last = at };
            view.setPressed(view.hold.spot);
            self.focusOn(view.hold.spot, .pointer);
            self.dragKnob(at);
            return true;
        };
        if (target) |index| if (self.nodes[index].kind == .model and self.nodes[index].focusable) {
            const node = &self.nodes[index];
            view.hold = .{ .kind = .turn, .spot = spotOf(node), .at = at, .last = at, .within = node.value };
            view.setPressed(view.hold.spot);
            self.focusOn(view.hold.spot, .pointer);
            return true;
        };
        var around = self.areaAround(self.drawnUnder());
        while (around) |area| : (around = self.areaOutside(area)) {
            if (area.canScroll()) break;
        }
        // Without a hold to follow the press is the whole of it.
        const page = if (self.input.held) around else null;
        // What can be dragged is pressed when the button comes up: until then it may be
        // that it is taken.
        const lifts = if (self.input.held and !self.input.is_rerun) self.liftAt(at) else null;
        if (lifts) |lifted| {
            if (page) |area| letGo(area);
            view.hold = .{ .kind = .press, .at = at, .last = at, .lifts = lifted };
            const index = target orelse return false;
            view.hold.spot = spotOf(&self.nodes[index]);
            view.setPressed(view.hold.spot);
            self.focusOn(view.hold.spot, .pointer);
            return false;
        }
        if (page) |area| {
            const was_moving = isFlung(area);
            view.hold = .{
                .kind = .press,
                .at = at,
                .last = at,
                .area = area.entity,
                .from = .{ if (area.x) |scroll| scroll.offset else 0, if (area.y) |scroll| scroll.offset else 0 },
            };
            letGo(area);
            if (was_moving) {
                // A finger on a page that still goes stops it, and presses nothing.
                if (area.x) |scroll| scroll.jump(scroll.offset);
                if (area.y) |scroll| scroll.jump(scroll.offset);
                view.hold.kind = .page;
                return false;
            }
            const index = target orelse {
                view.hold.spot = .{};
                return false;
            };
            view.hold.spot = spotOf(&self.nodes[index]);
            view.setPressed(view.hold.spot);
            self.focusOn(view.hold.spot, .pointer);
            return false;
        }
        const index = target orelse return false;
        self.press(index);
        return true;
    }

    /// The bar's thumb, or its track: the thumb comes to the pointer.
    fn takeBar(self: *Hands, index: usize, at: [2]f32) void {
        const node = &self.nodes[index];
        const upright = node.row == view_mod.vertical_bar;
        const area = self.areaNamed(node.entity) orelse return;
        const scroll = (if (upright) area.y else area.x) orelse return;
        const track = self.trackOf(node.entity, node.row) orelse return;
        const pointed = along(track, at, upright, self.input.scale);
        const thumb = scroll.thumb(pointed.length);
        const on_thumb = node.part == .scroll_thumb;
        self.view.hold = .{
            .kind = .thumb,
            .spot = .{ .entity = node.entity, .row = node.row },
            .at = at,
            .last = at,
            .area = node.entity,
            .within = if (on_thumb) pointed.at - thumb.start else thumb.length / 2,
            .is_upright = upright,
        };
        self.view.setPressed(self.view.hold.spot);
        if (!on_thumb) self.drag(at);
    }

    fn trackOf(self: *const Hands, entity: Entity, row: u32) ?layout.Rect {
        for (self.nodes) |*node| {
            if (node.part == .scroll_track and node.entity == entity and node.row == row) return node.rect;
        }
        return null;
    }

    /// The button is still down.
    fn drag(self: *Hands, at: [2]f32) void {
        const view = self.view;
        const hand = &view.hold;
        const scale = self.input.scale;
        if (hand.kind == .letters) return self.dragLetters(at) catch {};
        if (hand.kind == .knob) return self.dragKnob(at);
        // What is nearest goes with the pointer: from where it was, so that nothing adds up.
        if (hand.kind == .turn) return self.turnTo(hand.spot, hand.within + (at[0] - hand.at[0]) / scale * drag_turn);
        if (hand.kind == .window) return self.desk().drag(at);
        if (hand.lifts) |lifted| {
            if (@max(@abs(at[0] - hand.at[0]), @abs(at[1] - hand.at[1])) <= drag_distance * scale) return;
            hand.* = .{};
            view.setPressed(.{});
            view.taken = lifted;
            return;
        }
        const area = self.areaNamed(hand.area) orelse {
            hand.* = .{};
            return;
        };
        switch (hand.kind) {
            .none, .letters, .knob, .turn, .window => return,
            .press => {
                const far = drag_distance * scale;
                const across = area.x != null and @abs(at[0] - hand.at[0]) > far;
                const down = area.y != null and @abs(at[1] - hand.at[1]) > far;
                if (!across and !down) return;
                // From here on, so the page does not jump by what it took to tell.
                hand.kind = .page;
                hand.at = at;
                hand.last = at;
                view.setPressed(.{});
                return;
            },
            .page => {
                const moved = [2]f64{ (at[0] - hand.at[0]) / scale, (at[1] - hand.at[1]) / scale };
                const step = [2]f64{ (hand.last[0] - at[0]) / scale, (hand.last[1] - at[1]) / scale };
                // A finger slows before it lifts: the last few frames say how fast.
                hand.speed = .{ hand.speed[0] * 0.5 + step[0] * 0.5, hand.speed[1] * 0.5 + step[1] * 0.5 };
                hand.last = at;
                if (area.x) |scroll| scroll.jump(hand.from[0] - moved[0]);
                if (area.y) |scroll| scroll.jump(hand.from[1] - moved[1]);
            },
            .thumb => {
                const scroll = (if (hand.is_upright) area.y else area.x) orelse return;
                const row = if (hand.is_upright) view_mod.vertical_bar else view_mod.horizontal_bar;
                const track = self.trackOf(hand.area, row) orelse return;
                const pointed = along(track, at, hand.is_upright, scale);
                scroll.jump(scroll.offsetAt(pointed.at - hand.within, pointed.length));
                letGo(area);
            },
        }
        self.scrolled(area);
    }

    // ─── Pressing ────────────────────────────────────────────────────────────

    /// Accept: what has the focus. When that is out of sight it comes into sight
    /// first: nobody presses what they cannot see.
    fn accept(self: *Hands) void {
        const index = self.focusIndex() orelse {
            if (self.focusList()) |in| self.bring(in);
            return;
        };
        if (!self.nodes[index].isSeen() and self.comes(index)) return;
        if (self.nodes[index].focusable) self.press(index);
    }

    /// Bring what is out of sight into it. False when nothing can: it is past the
    /// edge of something that does not scroll that way.
    fn comes(self: *Hands, index: usize) bool {
        if (self.focusList()) |in| {
            const row = indexOf(self.nodes, .{ .entity = in.entity, .row = self.view.focus_row });
            if (row == null or !self.nodes[row.?].isSeen()) {
                self.bring(in);
                return true;
            }
        }
        self.revealIn(index);
        var around = self.areaAround(self.nodes[index].parent);
        while (around) |area| : (around = self.areaOutside(area)) {
            if (area.x) |scroll| if (scroll.isMoving()) return true;
            if (area.y) |scroll| if (scroll.isMoving()) return true;
        }
        return false;
    }

    fn press(self: *Hands, index: usize) void {
        const node = &self.nodes[index];
        const spot = spotOf(node);
        const view = self.view;
        // Accept on a field: the keys are its own from here on.
        if (node.kind == .field) return self.beginTyping(index, .pressed);
        if (self.desk().press(index)) return;
        if (node.part == .option) return self.take(node.piece - 1);
        if (node.tells) {
            self.focusOn(spot, .pointer);
            const whose = if (node.part == .row) node.list else node.entity;
            if (self.instance.world.hasComponent(whose, components.Tooltip)) return self.watch().explain(index) catch {};
            // It has nothing to say, only a menu, or can only be dragged.
            const menu = menus.around(&self.instance.world, self.nodes, index) orelse return if (self.input.accept) self.lift(index);
            return self.openMenu(menu, spot, if (self.input.accept) null else self.input.pointer);
        }
        const twice = view.pressed_last.is(spot) and view.clock -% view.pressed_at <= double_press_frames;
        view.pressed_last = if (twice) .{} else spot;
        view.pressed_at = view.clock;
        self.focusOn(spot, .pointer);
        switch (node.part) {
            .row => self.pressRow(node.list, node.row, twice),
            .header_cell => self.sortBy(node),
            .link => {
                if (node.list != null_entity) self.chooseAround(node.list, node.row);
                self.follow(node);
            },
            else => {
                // The button of a row is about that row: it is the chosen one too.
                if (node.list != null_entity) self.chooseAround(node.list, node.row);
                self.say(.click, spot);
                self.pressValue(node);
            },
        }
    }

    // ─── What is taken into the hand ─────────────────────────────────────────

    /// What the pointer would take at `at`, and where it has hold of it.
    fn liftAt(self: *const Hands, at: [2]f32) ?view_mod.Taken {
        const index = carry_layout.liftAround(self.nodes, self.drawnUnder() orelse return null) orelse return null;
        const node = &self.nodes[index];
        const scale = self.input.scale;
        return .{
            .spot = carry_layout.spotOf(node),
            .grip = .{ (at[0] - node.rect.x) / scale, (at[1] - node.rect.y) / scale },
            .size = .{ node.rect.w / scale, node.rect.h / scale },
            .is_half = self.input.shift,
        };
    }

    /// The thing at `from`, or what it is in, goes with the focus from here on.
    fn lift(self: *Hands, from: usize) void {
        const index = carry_layout.liftAround(self.nodes, from) orelse return;
        const node = &self.nodes[index];
        const scale = self.input.scale;
        self.view.taken = .{
            .spot = carry_layout.spotOf(node),
            .size = .{ node.rect.w / scale, node.rect.h / scale },
            .by_keys = true,
            .is_half = self.input.shift,
        };
    }

    /// A press on a link: what it stands for is the event's name.
    fn follow(self: *Hands, node: *const Node) void {
        self.tellOf(.link, .{ .entity = node.entity, .row = node.row }, node.leads_to);
    }

    // ─── What things say of themselves ───────────────────────────────────────

    fn watch(self: *const Hands) tip_input.Watch {
        return .{ .view = self.view, .world = &self.instance.world, .nodes = self.nodes, .input = self.input, .focus = self.focusIndex() };
    }

    /// The tooltips, after everything else: the focus is where it will be.
    fn settleTips(self: *Hands, pins: bool) error{OutOfMemory}!void {
        if (self.input.is_rerun or self.instance.world.entitiesWith(components.Tooltip).len == 0) return;
        var input = self.input.*;
        input.pin = input.pin or pins;
        var asked = self.watch();
        asked.input = &input;
        if (try asked.step()) |spot| self.focusOn(spot, .keys);
    }

    // ─── What holds a value ──────────────────────────────────────────────────

    /// A press on a tick box, a tab, a drop-down.
    fn pressValue(self: *Hands, node: *const Node) void {
        const world = &self.instance.world;
        const spot = spotOf(node);
        switch (node.kind) {
            .toggle => {
                const toggle = world.getComponent(node.entity, components.Toggle) orelse return;
                if (toggle.kind != .radio) return self.change(spot, .{ .boolean = !node.selected });
                if (!node.selected) self.change(spot, .{ .text = toggle.getValue() });
            },
            .dropdown => self.open(node),
            .part => if (node.part == .tab and !node.selected) self.toTab(node),
            else => {},
        }
    }

    /// Another value for a widget, wherever it is kept.
    fn change(self: *Hands, spot: Spot, value: data.Value) void {
        const world = &self.instance.world;
        const view = self.view;
        const holder = values.Holder.of(world, spot.entity) orelse return;
        switch (holder.place) {
            .own, .shared => {
                if (self.input.is_rerun) return;
                if (holder.place == .shared)
                    view.values.putShared(view.allocator, holder.place.shared, value) catch return
                else
                    view.values.putOwn(view.allocator, .{ .entity = holder.keeper, .row = spot.row }, value) catch return;
            },
            .row, .outside => {
                const writer = self.input.writer orelse return;
                if (!writer.call(writer.ctx, world, &.{ .entity = spot.entity, .row = spot.row, .place = holder.place, .value = value })) return;
            },
        }
        view.touch();
        self.say(.change, .{ .entity = spot.entity, .row = spot.row });
    }

    /// The knob comes to the pointer.
    fn dragKnob(self: *Hands, at: [2]f32) void {
        const spot = self.view.hold.spot;
        const index = indexOf(self.nodes, spot) orelse {
            self.view.hold = .{};
            return;
        };
        const node = &self.nodes[index];
        const slider = self.instance.world.getComponent(node.entity, components.Slider) orelse return;
        const number = slider.numberAt(value_layout.shareAt(slider.direction, node.fill_rect, at));
        if (number != node.value) self.change(spot, .{ .number = number });
    }

    /// A model is turned so far, in degrees.
    fn turnTo(self: *Hands, spot: Spot, degrees: f64) void {
        const index = indexOf(self.nodes, spot) orelse {
            self.view.hold = .{};
            return;
        };
        const turn = model_view.wrapped(degrees);
        if (turn != self.nodes[index].value) self.change(spot, .{ .number = turn });
    }

    /// One press of an arrow on a slider, or on a model that turns, with the focus. False
    /// when it is not one, or goes the other way.
    fn nudge(self: *Hands, direction: Direction) bool {
        const index = self.focusIndex() orelse return false;
        const node = &self.nodes[index];
        const step = self.stepOn(node, direction) orelse return false;
        if (node.kind == .model) {
            self.turnTo(spotOf(node), node.value + model_view.turn_step * @as(f64, @floatFromInt(step)));
            self.say(.submit, spotOf(node));
            return true;
        }
        const slider = self.instance.world.getComponent(node.entity, components.Slider).?;
        const number = next: {
            if (self.input.writer) |writer| {
                if (writer.slider_step) |move| {
                    if (move(writer.ctx, slider, node.value, step)) |value| break :next value;
                }
            }
            break :next slider.stepped(node.value, step);
        };
        if (number == node.value) return true;
        self.change(spotOf(node), .{ .number = number });
        self.say(.submit, spotOf(node));
        return true;
    }

    /// Which way an arrow moves a slider's knob, or turns a model: 1 is more. Null when it
    /// moves the focus.
    fn stepOn(self: *const Hands, node: *const Node, direction: Direction) ?i8 {
        if (node.kind == .model and node.focusable) return switch (direction) {
            .right => 1,
            .left => -1,
            .up, .down => null,
        };
        if (node.kind != .slider or !node.enabled) return null;
        const slider = self.instance.world.getComponent(node.entity, components.Slider) orelse return null;
        const more: Direction, const less: Direction = switch (slider.direction) {
            .left_to_right => .{ .right, .left },
            .right_to_left => .{ .left, .right },
            .bottom_to_top => .{ .up, .down },
            .top_to_bottom => .{ .down, .up },
        };
        return if (direction == more) 1 else if (direction == less) -1 else null;
    }

    fn toTab(self: *Hands, node: *const Node) void {
        const tabs = self.instance.world.getComponent(node.entity, components.Tabs) orelse return;
        const all = tabs.getTabs();
        if (node.piece == 0 or node.piece > all.len) return;
        self.change(.{ .entity = node.entity, .row = node.row }, .{ .text = all[node.piece - 1].getValue() });
    }

    /// The tab a widget of them is on, among those that are there.
    fn tabOf(self: *const Hands, entity: Entity, row: u32, step: i8) ?usize {
        var first: ?usize = null;
        var last: ?usize = null;
        var before: ?usize = null;
        var chosen: ?usize = null;
        var after: ?usize = null;
        for (self.nodes, 0..) |*node, index| {
            if (node.part != .tab or node.entity != entity or node.row != row) continue;
            if (first == null) first = index;
            if (chosen != null and after == null) after = index;
            if (node.selected) chosen = index;
            if (chosen == null) before = index;
            last = index;
        }
        if (step == 0) return chosen orelse first;
        if (chosen == null) return first;
        return if (step > 0) after orelse first else before orelse last;
    }

    /// The next page, from wherever the focus is: of the first tabs on the screen that
    /// say so.
    fn turnTabs(self: *Hands, way: i8) void {
        const strip = for (self.nodes) |*node| {
            if (node.kind != .tabs) continue;
            const tabs = self.instance.world.getComponent(node.entity, components.Tabs) orelse continue;
            if (tabs.shoulders and self.tabOf(node.entity, node.row, 0) != null) break node;
        } else return;
        const index = self.tabOf(strip.entity, strip.row, way).?;
        const node = &self.nodes[index];
        if (node.selected) return;
        const was_here = self.instance.focus == node.entity;
        self.toTab(node);
        // On the tabs the focus goes along; in a page that goes it finds the next one.
        if (was_here) self.focusOn(spotOf(node), .keys) else self.view.turned = true;
    }

    /// The page that is open went with its tab: the first one that is there is open now.
    fn settleTabs(self: *Hands) void {
        for (self.nodes) |*node| {
            if (node.kind != .tabs) continue;
            const holder = values.Holder.of(&self.instance.world, node.entity) orelse continue;
            if (holder.place != .own and holder.place != .shared) continue;
            const index = self.tabOf(node.entity, node.row, 0) orelse continue;
            if (!self.nodes[index].selected) self.toTab(&self.nodes[index]);
        }
    }

    // ─── The list that is open ───────────────────────────────────────────────

    /// What a drop-down has to choose from, over everything else.
    fn open(self: *Hands, node: *const Node) void {
        if (self.input.is_rerun) return;
        const dropdown = self.instance.world.getComponent(node.entity, components.Dropdown) orelse return;
        if (options_mod.Options.of(dropdown, self.input.tables).count() == 0) return;
        self.view.popup = .{ .owner = spotOf(node), .lit = if (node.value >= 0) @intFromFloat(node.value) else 0 };
        self.view.touch();
    }

    /// One frame of the list that is open: the keys and the pointer are its own, and a
    /// press beside it only closes it.
    fn workPopup(self: *Hands) void {
        const view = self.view;
        if (view.tips.drop(view.allocator)) view.touch();
        const is_menu = view.popup.?.kind == .menu;
        const is_drawn = for (self.nodes) |*node| {
            if (node.part == .popup) break true;
        } else false;
        const works = is_menu or if (popup_mod.ownerIn(self.nodes, view.popup.?.owner)) |owner| self.nodes[owner].enabled else false;
        const input = self.input;
        if (!works or !is_drawn or input.back) return view.closePopup();
        self.point();
        const over = self.under();
        const pointed: ?usize = if (over) |index| if (self.nodes[index].part == .option) self.nodes[index].piece - 1 else null else null;
        if (input.pointer_moved and (is_menu or pointed != null)) self.light(pointed);
        const is_beside = self.drawnUnder() == null;
        if (input.click and is_beside) return view.closePopup();
        if (input.menu) return view.closePopup();
        if (input.menu_click) {
            // On a line it takes it, as it does in a menu everywhere; beside them it asks
            // for the menu of what is there.
            if (pointed) |index| return self.take(index);
            if (!is_beside) return;
            view.closePopup();
            return if (is_menu) self.settleMenu();
        }
        const held = &view.popup.?;
        const page: isize = @intFromFloat(@max(@floor(held.scroll.room / @max(held.line, 1)) - 1, 1));
        if (input.up) self.light(held.further(-1));
        if (input.down) self.light(held.further(1));
        if (input.page != 0) self.light(held.further(page * input.page));
        if (input.edge != 0) self.light(held.further(@as(isize, input.edge) * components.context_menu_mod.max_options * 1000));
        self.wheel();
        self.stick();
        if (self.hold()) return;
        if (input.accept) if (view.popup) |now| if (now.lit) |lit| self.take(lit);
    }

    fn light(self: *Hands, line: ?usize) void {
        const held = &self.view.popup.?;
        if (std.meta.eql(held.lit, line)) return;
        if (line) |index| held.light(index) else held.lit = null;
        self.view.touch();
    }

    /// The line at `index` is the one that is meant.
    fn take(self: *Hands, index: usize) void {
        const held = self.view.popup orelse return;
        if (held.kind == .menu) return self.takeOption(&held, index);
        self.view.closePopup();
        const dropdown = self.instance.world.getComponent(held.owner.entity, components.Dropdown) orelse return;
        const options = options_mod.Options.of(dropdown, self.input.tables);
        if (index >= options.count()) return;
        const owner = popup_mod.ownerIn(self.nodes, held.owner) orelse return;
        if (self.nodes[owner].value == @as(f64, @floatFromInt(index))) return;
        var buffer: [words.value_room]u8 = undefined;
        self.change(held.owner, .{ .text = options.valueAt(index, &.{}, &buffer) });
    }

    // ─── What can be done with a thing ───────────────────────────────────────

    /// The menu of what the pointer is on, or of what has the focus.
    fn settleMenu(self: *Hands) void {
        const input = self.input;
        if (input.is_rerun or !(input.menu_click or input.menu)) return;
        const world = &self.instance.world;
        if (world.entitiesWith(components.ContextMenu).len == 0) return;
        if (input.menu_click) if (self.menuUnder()) |menu| {
            // What it is of has the focus, as after a press on it.
            if (self.under()) |index| self.focusOn(spotOf(&self.nodes[index]), .pointer);
            return self.openMenu(menu, menu, input.pointer);
        };
        if (!input.menu) return;
        const index = self.focusIndex() orelse return;
        const menu = menus.around(world, self.nodes, index) orelse return;
        self.openMenu(menu, spotOf(&self.nodes[index]), null);
    }

    /// `pointer` is where it is asked for; null stands it below `beside`.
    fn openMenu(self: *Hands, menu: Spot, beside: Spot, pointer: ?[2]f32) void {
        const view = self.view;
        const scale = self.input.scale;
        _ = view.tips.drop(view.allocator);
        view.popup = .{ .kind = .menu, .owner = beside, .menu = menu, .at = if (pointer) |at| .{ at[0] / scale, at[1] / scale } else null, .lit = null };
        view.touch();
    }

    /// Whose menu the pointer asks for: that of the topmost thing under it that is of one.
    /// A box or a button hides what is behind it, also when it has none itself.
    fn menuUnder(self: *const Hands) ?Spot {
        const at = self.input.pointer orelse return null;
        var index = self.nodes.len;
        while (index > 0) {
            index -= 1;
            const node = &self.nodes[index];
            if (node.is_ghost or !node.isUnder(at[0], at[1])) continue;
            if (menus.around(&self.instance.world, self.nodes, index)) |menu| return menu;
            if (node.focusable or isBox(node)) return null;
        }
        return null;
    }

    /// A line of a menu: its option's value is the event's name, and whole in the view.
    fn takeOption(self: *Hands, held: *const popup_mod.Popup, index: usize) void {
        if (!held.takes(index)) return;
        // (One that is out of sight comes into it first.)
        const node = for (self.nodes) |*node| {
            if (node.part == .option and node.piece == index + 1) break node;
        } else return;
        const menu = held.menu;
        self.view.closePopup();
        self.tellOf(.menu, menu, node.leads_to);
    }

    /// An event about a line of words: they are its name, and whole in `View.followed`.
    fn tellOf(self: *Hands, kind: event_bus.Kind, spot: Spot, line: []const u8) void {
        const view = self.view;
        view.followed.clearRetainingCapacity();
        view.followed.appendSlice(view.allocator, line) catch return;
        var event = event_bus.Event{ .kind = kind, .source = spot.entity, .row = spot.row };
        event.setName(line);
        self.tell(event);
    }

    fn pressRow(self: *Hands, entity: Entity, row: u32, twice: bool) void {
        const list = self.instance.world.getComponent(entity, List) orelse return;
        const held = self.view.lists.get(entity) orelse return;
        const spot = Spot{ .entity = entity, .row = row };
        self.say(.click, spot);
        switch (list.select) {
            // There is nothing to choose first.
            .none => self.say(.activate, spot),
            .one, .focused => {
                const was_chosen = held.isSelected(row);
                self.choose(spot, held);
                // A mouse asks twice; a key or a pad has said which one already.
                if (was_chosen and (twice or self.input.accept)) self.say(.activate, spot);
            },
            .many => {
                self.chooseMore(entity, held, row);
                self.say(.select, spot);
                if (twice) self.say(.activate, spot);
            },
        }
    }

    /// Make a row the one that is chosen.
    fn choose(self: *Hands, spot: Spot, held: *ListView) void {
        held.pressed_row = spot.row;
        if (held.selected.count() == 1 and held.isSelected(spot.row)) return;
        held.selected.clearRetainingCapacity();
        held.selected.put(held.allocator, spot.row, {}) catch return;
        self.view.touch();
        self.say(.select, spot);
    }

    fn chooseAround(self: *Hands, entity: Entity, row: u32) void {
        const list = self.instance.world.getComponent(entity, List) orelse return;
        const held = self.view.lists.get(entity) orelse return;
        if (list.select == .one or list.select == .focused) self.choose(.{ .entity = entity, .row = row }, held);
    }

    /// One row more or less; with Shift, every row from the last one pressed.
    fn chooseMore(self: *Hands, entity: Entity, held: *ListView, row: u32) void {
        self.view.touch();
        const last = held.pressed_row;
        held.pressed_row = row;
        if (self.input.shift) if (self.setOf(entity)) |set| {
            const from = held.positionOf(set, last);
            const to = held.positionOf(set, row);
            if (from != null and to != null) {
                for (@min(from.?, to.?)..@max(from.?, to.?) + 1) |position| {
                    const one = held.rowAt(set, position) orelse continue;
                    held.selected.put(held.allocator, one.identity, {}) catch return;
                }
                return;
            }
        };
        if (held.selected.orderedRemove(row)) return;
        held.selected.put(held.allocator, row, {}) catch return;
    }

    /// A header's column: the rows go by it, and the other way at the next press.
    fn sortBy(self: *Hands, node: *const Node) void {
        const list = self.instance.world.getComponent(node.list, List) orelse return;
        const held = self.view.lists.get(node.list) orelse return;
        const columns = list.getColumns();
        const column = node.row -% view_mod.header_row;
        if (column >= columns.len) return;
        held.sortFrom(list_layout.fieldOf(columns[column].getValue()));
        self.view.touch();
        self.say(.click, .{ .entity = node.list, .row = node.row });
    }

    fn say(self: *Hands, kind: event_bus.Kind, spot: Spot) void {
        self.tell(.{ .kind = kind, .source = spot.entity, .row = spot.row });
    }

    fn tell(self: *Hands, event: event_bus.Event) void {
        if (self.says_later) self.instance.bus.emitNextFrame(event) else self.instance.bus.emit(event);
    }

    // ─── Typing ──────────────────────────────────────────────────────────────

    /// The field at `index`, with what it takes to find a letter in it.
    fn pageOf(self: *Hands, index: usize, arena: std.mem.Allocator) error{OutOfMemory}!?typing_mod.Page {
        const node = &self.nodes[index];
        const field = self.instance.world.getComponent(node.entity, components.TextField) orelse return null;
        // Laid out, it has its text; one in a list's row has none.
        const held = self.view.fields.get(node.entity) orelse return null;
        return .{
            .field = field,
            .edit = &held.edit,
            .node = node,
            .metrics = if (self.input.fonts) |fonts| fonts.find(node.font, node.bold) else font_metrics.builtin(std.mem.eql(u8, node.font, "mono"), node.bold),
            .scale = self.input.scale,
            .arena = arena,
        };
    }

    const Began = enum {
        /// Pressed with a key or a pad, or a script asked for it.
        pressed,
        /// The walk came to it: a letter typed takes the place of what is there.
        walked,
    };

    /// The keys are this field's from here on.
    fn beginTyping(self: *Hands, index: usize, by: Began) void {
        const node = &self.nodes[index];
        const held = self.view.fields.get(node.entity) orelse return;
        if (self.view.typing != node.entity) {
            self.view.startTyping(node.entity);
            const end = held.edit.getText().len;
            if (by == .walked) held.edit.chooseAll() else held.edit.moveTo(.{ .index = end, .lean = .before }, false);
        }
        self.focusOn(spotOf(node), .pointer);
    }

    /// The keys go back to the screen, or to the game that plays on behind it.
    fn endTyping(self: *Hands) void {
        self.instance.stopTyping();
    }

    /// One frame of the keyboard in the field that is typed in.
    fn typeKeys(self: *Hands) error{OutOfMemory}!void {
        const view = self.view;
        if (view.typing == null_entity) return;
        const spot = Spot{ .entity = view.typing };
        // Hidden, switched off or gone: nobody types there.
        const index = indexOf(self.nodes, spot) orelse return self.endTyping();
        if (!self.nodes[index].enabled) return self.endTyping();
        const keys = self.input.typed orelse return;
        if (keys.isEmpty()) return;
        const said = try self.typeIn(index, keys);
        // Over a running game the keys are the game's again.
        if (said.submitted and !self.instance.captures_input) self.endTyping();
        if (said.left) self.endTyping();
        if (said.walk) |way| self.walkOut(index, way);
    }

    /// `keys` into the field at `index`.
    fn typeIn(self: *Hands, index: usize, keys: *const typing_mod.Keys) error{OutOfMemory}!typing_mod.Said {
        const view = self.view;
        const spot = Spot{ .entity = self.nodes[index].entity };
        var arena = std.heap.ArenaAllocator.init(view.allocator);
        defer arena.deinit();
        const page = try self.pageOf(index, arena.allocator()) orelse return .{};
        const revision = page.edit.revision;
        const is_shortcut = (keys.control or keys.command) and !keys.option;
        if (is_shortcut and (keys.pressed.contains(.c) or keys.pressed.contains(.x)) and !page.field.password) {
            try view.copied.appendSlice(view.allocator, page.edit.chosenText());
        }
        const said = try typing_mod.type_(&page, keys);
        view.caret_at = view.clock;
        if (page.edit.revision != revision) view.touch();
        if (said.changed) self.say(.change, spot);
        if (said.submitted) {
            self.say(.submit, spot);
            if (page.field.clear_on_submit) {
                view.clears = spot.entity;
                view.clears_at = view.clock +% @intFromBool(self.says_later);
            }
        }
        return said;
    }

    /// Tab, and an arrow up or down in a field of one line: on to what is next.
    fn walkOut(self: *Hands, from: usize, way: typing_mod.Said.Walk) void {
        switch (way) {
            .up => self.walk(.up),
            .down => self.walk(.down),
            .next, .previous => {
                var index = from;
                for (0..self.nodes.len) |_| {
                    index = if (way == .next) (index + 1) % self.nodes.len else (index + self.nodes.len - 1) % self.nodes.len;
                    const node = &self.nodes[index];
                    if (!node.focusable or node.entity == self.nodes[from].entity) continue;
                    self.arrive(index);
                    break;
                }
            },
        }
        const index = self.focusIndex() orelse return;
        if (index == from or self.nodes[index].entity == self.view.typing) return;
        if (self.nodes[index].kind == .field) self.beginTyping(index, .walked) else self.endTyping();
    }

    /// The pointer's button on a field: the caret comes to it, and what is chosen
    /// follows it while it is down.
    fn takeLetters(self: *Hands, index: usize, at: [2]f32) error{OutOfMemory}!void {
        const view = self.view;
        const spot = spotOf(&self.nodes[index]);
        const again = view.pressed_last.is(spot) and view.clock -% view.pressed_at <= double_press_frames;
        view.pressed_times = if (again) view.pressed_times % 3 + 1 else 1;
        view.pressed_last = spot;
        view.pressed_at = view.clock;
        const was_typing = view.typing == spot.entity;
        self.beginTyping(index, .pressed);
        if (view.typing != spot.entity) return;
        var arena = std.heap.ArenaAllocator.init(view.allocator);
        defer arena.deinit();
        const page = try self.pageOf(index, arena.allocator()) orelse return;
        const area = view.areas.get(spot.entity) orelse return;
        try typing_mod.point(&page, area, at, view.pressed_times, self.input.shift and was_typing);
        view.caret_at = view.clock;
        view.touch();
        if (self.input.held) view.hold = .{ .kind = .letters, .spot = spot, .at = at, .last = at, .area = spot.entity };
    }

    fn dragLetters(self: *Hands, at: [2]f32) error{OutOfMemory}!void {
        const view = self.view;
        const hand = &view.hold;
        // A word or a line that was chosen stays so until the pointer goes on.
        if (view.pressed_times > 1 and @abs(at[0] - hand.at[0]) + @abs(at[1] - hand.at[1]) < drag_distance * self.input.scale) return;
        const index = indexOf(self.nodes, hand.spot) orelse return;
        var arena = std.heap.ArenaAllocator.init(view.allocator);
        defer arena.deinit();
        const page = try self.pageOf(index, arena.allocator()) orelse return;
        const area = view.areas.get(hand.spot.entity) orelse return;
        const revision = page.edit.revision;
        try typing_mod.drag(&page, area, at);
        hand.last = at;
        if (page.edit.revision == revision) return;
        view.caret_at = view.clock;
        view.touch();
    }

    // ─── The focus ───────────────────────────────────────────────────────────

    const By = enum { pointer, keys };

    fn focusSpot(self: *const Hands) Spot {
        return .{ .entity = self.instance.focus, .row = self.view.focus_row, .piece = self.view.focus_piece };
    }

    fn focusIndex(self: *const Hands) ?usize {
        return indexOf(self.nodes, self.focusSpot());
    }

    /// The list the focus is in a row of, and that row's place; null when the
    /// focus is in none, or its row has gone.
    fn focusList(self: *const Hands) ?InList {
        const in = self.listAt(self.focusSpot()) orelse return null;
        in.held.focus_position = in.position;
        return in;
    }

    /// The same of any place the focus can be at.
    fn listAt(self: *const Hands, spot: Spot) ?InList {
        if (spot.row == 0 or spot.row >= view_mod.first_piece) return null;
        const entity = self.listAround(spot.entity) orelse return null;
        const list = self.instance.world.getComponent(entity, List) orelse return null;
        const held = self.view.lists.get(entity) orelse return null;
        const set = self.setOf(entity) orelse return null;
        const position = position: {
            // Most frames it is where it was.
            if (held.rowAt(set, held.focus_position)) |same| if (same.identity == spot.row) break :position held.focus_position;
            break :position held.positionOf(set, spot.row) orelse return null;
        };
        return .{ .entity = entity, .list = list, .held = held, .set = set, .position = position };
    }

    fn listAround(self: *const Hands, entity: Entity) ?Entity {
        var at = entity;
        for (0..layout.max_depth) |_| {
            if (self.instance.world.getComponent(at, List) != null) return at;
            at = self.instance.world.getParent(at) orelse return null;
        }
        return null;
    }

    fn setOf(self: *const Hands, entity: Entity) ?*const data.Set {
        const list = self.instance.world.getComponent(entity, List) orelse return null;
        const tables = self.input.tables orelse return null;
        return tables.find(list.getItems());
    }

    /// **The focus is on something that is there**: the first thing on the screen
    /// when it was never anywhere, the row that took its place when its own went.
    fn settleFocus(self: *Hands) void {
        if (!self.input.walks) return;
        const instance = self.instance;
        const is_new = !instance.focus_seeded;
        const has_turned = self.view.turned;
        self.view.turned = false;
        const back_to = self.view.tips.back_to;
        self.view.tips.back_to = null;
        if (!is_new) {
            if (self.focusIndex()) |index| if (self.nodes[index].focusable) {
                _ = self.focusList();
                self.view.walked = null;
                return;
            };
            // It was in a tooltip that is gone: back to whose that was.
            if (back_to) |spot| if (indexOf(self.nodes, spot) != null) return self.focusOn(spot, .keys);
            if (self.keepInList()) return;
        }
        instance.focus_seeded = true;
        const wanted = if (is_new) self.wantedFirst() else "";
        const begin = self.beginning(wanted);
        // A screen of pages begins on the page and not on its tabs, and one with links in
        // its words on what is there to be pressed.
        const index = begin orelse
            (if (is_new or has_turned) navigation.firstBesides(self.nodes, &.{ .tab, .link, .title_bar, .window_button }) else null) orelse
            self.landing(self.focusSpot(), navigation.firstIndex(self.nodes) orelse return);
        self.focusOn(self.chosenIn(spotOf(&self.nodes[index])), .keys);
        // A form that begins with a field is typed in at once; a window over the
        // game is not, or walking would write, and neither is one that wanted to begin
        // somewhere that is not there yet.
        if (!is_new or self.nodes[index].kind != .field or self.input.is_pad) return;
        if (instance.captures_input and (wanted.len == 0 or begin != null)) self.beginTyping(index, .walked);
    }

    /// The widget the screen's file says to begin on.
    fn wantedFirst(self: *const Hands) []const u8 {
        const world = &self.instance.world;
        const root = layout.rootOf(world) orelse return "";
        return world.getComponent(root, components.Screen).?.getFocus();
    }

    /// Where that is: the widget itself, the first row of that list, or the first thing in
    /// that panel.
    fn beginning(self: *const Hands, name: []const u8) ?usize {
        if (name.len == 0) return null;
        const entity = bindings.findByName(&self.instance.world, name) orelse return null;
        if (self.firstRowOf(entity)) |index| return index;
        for (self.nodes, 0..) |*node, index| {
            if (node.entity != entity or isBar(node)) continue;
            if (node.focusable) return self.landing(self.focusSpot(), index);
            var end = index + 1;
            while (end < self.nodes.len and self.nodes[end].depth > node.depth) end += 1;
            return index + (navigation.firstIndex(self.nodes[index..end]) orelse return null);
        }
        return null;
    }

    /// Where a list is entered for the first time: at the row that is chosen.
    fn chosenIn(self: *const Hands, spot: Spot) Spot {
        const held = self.view.lists.get(spot.entity) orelse return spot;
        const set = self.setOf(spot.entity) orelse return spot;
        for (held.selected.keys()) |row| {
            if (held.positionOf(set, row) != null) return .{ .entity = spot.entity, .row = row };
        }
        return spot;
    }

    /// The focus is in a list and its place is not drawn: scrolled out of sight,
    /// taken out of the table, or a row that has no such widget. True when it still
    /// is somewhere in the list.
    fn keepInList(self: *Hands) bool {
        const entity = self.listAround(self.instance.focus) orelse return false;
        const held = self.view.lists.get(entity) orelse return false;
        const list = self.instance.world.getComponent(entity, List) orelse return false;
        if (self.focusList()) |in| {
            // Not laid out: it is there, and out of sight.
            const drawn = indexOf(self.nodes, .{ .entity = entity, .row = self.view.focus_row }) orelse return true;
            if (self.nearestIn(drawn, null)) |index| {
                self.focusOn(spotOf(&self.nodes[index]), .keys);
                return true;
            }
            const way = self.view.walked orelse return false;
            const next = neighbour(&in, way) orelse return false;
            self.focusRow(&in, next);
            return true;
        }
        const set = self.setOf(entity) orelse return false;
        const count = held.order.items.len;
        // A header's cell, or a list whose rows have all gone.
        if (count == 0 or self.view.focus_row >= view_mod.first_piece) return false;
        if (self.view.focus_row == 0) {
            // Something asked for the list itself: the chosen row, or the first.
            if (self.instance.focus != entity) return false;
            const index = self.firstRowOf(entity) orelse return false;
            const spot = spotOf(&self.nodes[index]);
            self.focusOn(if (list.select == .none) spot else self.chosenIn(spot), .keys);
            if (self.focusList()) |in| self.bring(in);
            return true;
        }
        const next = held.rowAt(set, @min(held.focus_position, count - 1)) orelse return false;
        const spot = Spot{
            .entity = if (list.select == .none) self.instance.focus else entity,
            .row = next.identity,
            .piece = if (list.select == .none) self.view.focus_piece else 0,
        };
        self.focusOn(spot, .keys);
        return true;
    }

    fn focusOn(self: *Hands, spot: Spot, by: By) void {
        const instance = self.instance;
        // The lines of an open list are walked in it (`light`).
        if (self.view.popup != null) return;
        if (!self.focusSpot().is(spot)) {
            instance.focus = spot.entity;
            self.view.setFocusPlace(spot.row, spot.piece);
            self.say(.focus, spot);
        }
        instance.focus_seeded = true;
        const in = self.focusList() orelse return;
        // A pointer that only passes over a list chooses nothing in it.
        if (by == .keys and in.list.select == .focused) self.choose(.{ .entity = in.entity, .row = spot.row }, in.held);
    }

    // ─── The walk ────────────────────────────────────────────────────────────

    /// One step of the focus. An arrow key that comes to a field types there next.
    fn walk(self: *Hands, direction: Direction) void {
        const before = self.focusSpot();
        self.moveFocus(direction);
        const index = self.focusIndex() orelse return;
        if (self.focusSpot().is(before)) return;
        const node = &self.nodes[index];
        if (node.entity == self.view.typing) return;
        if (node.kind == .field and self.input.is_arrows) self.beginTyping(index, .walked) else self.endTyping();
    }

    fn moveFocus(self: *Hands, direction: Direction) void {
        self.view.walked = direction;
        const in = self.focusList();
        if (in == null and self.focusIndex() == null) {
            const first = navigation.firstIndex(self.nodes) orelse return;
            return self.focusOn(spotOf(&self.nodes[first]), .keys);
        }
        switch (self.wayFrom(self.focusSpot(), in, direction)) {
            .nowhere => {},
            .node => |index| self.arrive(index),
            .row => |row| if (row.position == in.?.position) self.bring(in.?) else self.focusRow(&in.?, row.position),
        }
    }

    /// Where one step leads from a spot, in the row of a list it is in. Nothing is moved.
    fn wayFrom(self: *const Hands, spot: Spot, in: ?InList, direction: Direction) Way {
        const at = indexOf(self.nodes, spot);
        if (in) |list| return self.wayFromRow(spot, &list, at, direction);
        const from = at orelse return .nowhere;
        // From a column's title into the rows under it, wherever they are.
        if (self.nodes[from].part == .header_cell and direction == .down) {
            if (self.firstRowOf(self.nodes[from].list)) |index| return .{ .node = index };
        }
        return self.wayOut(from, null_entity, direction);
    }

    fn wayFromRow(self: *const Hands, spot: Spot, in: *const InList, at: ?usize, direction: Direction) Way {
        const row_index = indexOf(self.nodes, .{ .entity = in.entity, .row = spot.row });
        // The row went out of sight under the wheel: back to it first.
        if (row_index == null or at == null) return in.wayTo(neighbour(in, direction) orelse in.position);
        const on_row = spot.entity == in.entity;
        const is_grid = in.across() > 1 or in.list.layout == .grid;
        const sideways = direction == .left or direction == .right;
        if (!on_row) {
            if (self.nearestIn(row_index.?, .{ .from = at.?, .direction = direction })) |index| return .{ .node = index };
            if (direction == .left and self.nodes[row_index.?].focusable) return .{ .node = row_index.? };
        } else if (direction == .right and !is_grid) {
            if (self.firstInRow(row_index.?)) |index| return .{ .node = index };
        }
        // The same place one row on need not be drawn yet; `settleFocus` finds the nearest
        // to it when it is.
        if (!sideways or is_grid) if (neighbour(in, direction)) |position| return in.wayTo(position);
        return self.wayOut(at.?, in.entity, direction);
    }

    /// The row a step away, by its place in the list; null past its edge.
    fn neighbour(in: *const InList, direction: Direction) ?usize {
        const across = in.across();
        const count = in.held.order.items.len;
        const position = in.position;
        return switch (direction) {
            .left => if (position % across > 0) position - 1 else null,
            .right => if (position % across + 1 < across and position + 1 < count) position + 1 else null,
            .up => if (position >= across) position - across else null,
            // Down from the last full line ends on the last thing there is.
            .down => if (position + across < count) position + across else if (position / across < (count - 1) / across) count - 1 else null,
        };
    }

    /// The row at a place of its list: the row itself, or the same widget in it.
    fn focusRow(self: *Hands, in: *const InList, position: usize) void {
        const identity = in.identityAt(position);
        if (identity == 0) return;
        in.held.focus_position = position;
        self.focusOn(.{ .entity = self.instance.focus, .row = identity, .piece = self.view.focus_piece }, .keys);
        self.bring(.{ .entity = in.entity, .list = in.list, .held = in.held, .set = in.set, .position = position });
    }

    /// The row with the focus into sight, and the list with it.
    fn bring(self: *Hands, in: InList) void {
        in.held.wanted = in.identityAt(in.position);
        in.held.follows = in.position + 1 >= in.held.order.items.len;
        self.view.touch();
        if (indexOf(self.nodes, .{ .entity = in.entity })) |index| self.revealIn(index);
    }

    /// The focus lands on something drawn, which comes into full sight.
    fn arrive(self: *Hands, index: usize) void {
        const at = self.landing(self.focusSpot(), index);
        self.focusOn(spotOf(&self.nodes[at]), .keys);
        self.reveal(at);
    }

    /// Where the focus comes to rest when it comes to `index` from `from`: of a row of
    /// tabs, on the one that is open.
    fn landing(self: *const Hands, from: Spot, index: usize) usize {
        const node = &self.nodes[index];
        if (node.part != .tab or from.isWith(spotOf(node))) return index;
        return self.tabOf(node.entity, node.row, 0) orelse index;
    }

    fn reveal(self: *Hands, index: usize) void {
        const node = &self.nodes[index];
        if (node.list != null_entity and node.row != 0 and node.row < view_mod.first_piece) {
            if (self.focusList()) |in| return self.bring(in);
        }
        self.revealIn(index);
    }

    /// Scroll every panel around a widget so that it is in sight.
    fn revealIn(self: *Hands, index: usize) void {
        const rect = self.nodes[index].rect;
        const scale = self.input.scale;
        var around = self.areaAround(self.nodes[index].parent);
        while (around) |area| : (around = self.areaOutside(area)) {
            if (area.list != null) continue;
            const room = self.nodes[area.index].content;
            if (area.y) |scroll| {
                const top = scroll.offset + (rect.y - room.y) / scale;
                scroll.reveal(top, top + rect.h / scale, reveal_margin);
            }
            if (area.x) |scroll| {
                const left = scroll.offset + (rect.x - room.x) / scale;
                scroll.reveal(left, left + rect.w / scale, reveal_margin);
            }
            self.view.touch();
        }
    }

    /// Out of where the focus is, to what comes next that way. `skipped` is the list being
    /// left.
    fn wayOut(self: *const Hands, from: usize, skipped: Entity, direction: Direction) Way {
        const step = walk_mod.Walk{ .world = &self.instance.world, .nodes = self.nodes, .from = from, .direction = direction, .skipped = skipped };
        const found = if (walk_mod.isFor(self.nodes)) step.next() else self.nearest(from, direction);
        if (found) |index| return .{ .node = index };
        if (self.input.wraps) if (self.farthest(from, direction)) |index| return .{ .node = index };
        return .nowhere;
    }

    /// Where a walk off the edge comes in again: the last thing the other way, in the
    /// same row or, up and down, in the row at the other end.
    fn farthest(self: *const Hands, from: usize, direction: Direction) ?usize {
        const upright = direction == .up or direction == .down;
        const at = &self.nodes[from];
        const x, const y = navigation.middle(at);
        var best: ?usize = null;
        var best_far: f32 = 0;
        var best_across: f32 = 0;
        for (self.nodes, 0..) |*node, index| {
            if (!node.focusable or index == from or !node.isSeen()) continue;
            const node_x, const node_y = navigation.middle(node);
            const far: f32 = switch (direction) {
                .up => node_y - y,
                .down => y - node_y,
                .left => node_x - x,
                .right => x - node_x,
            };
            const across = if (upright) @abs(node_x - x) else @abs(node_y - y);
            if (far <= navigation.same_line) continue;
            if (!upright and across > at.rect.h / 2) continue;
            const is_farther = far > best_far + navigation.same_line;
            const is_nearer_across = far > best_far - navigation.same_line and across < best_across;
            if (best != null and !is_farther and !is_nearer_across) continue;
            best = index;
            best_far = far;
            best_across = across;
        }
        return best;
    }

    /// The nearest thing to focus that way by the widgets' middles, on a screen of buttons
    /// alone (`walk.zig` says why).
    fn nearest(self: *const Hands, from: usize, direction: Direction) ?usize {
        var best: ?usize = null;
        var best_cost: f32 = std.math.floatMax(f32);
        for (self.nodes, 0..) |*node, index| {
            if (!node.focusable or index == from) continue;
            const cost = navigation.costTo(&self.nodes[from], node, direction) orelse continue;
            if (cost < best_cost or (cost == best_cost and best != null and node.entity < self.nodes[best.?].entity)) {
                best = index;
                best_cost = cost;
            }
        }
        return best;
    }

    /// What of a row the focus can go to: the nearest that way from where it is,
    /// else the one nearest to the row's left, else the row.
    const Step = struct { from: usize, direction: Direction };

    fn nearestIn(self: *const Hands, row_index: usize, step: ?Step) ?usize {
        const row = &self.nodes[row_index];
        var best: ?usize = null;
        var best_cost: f32 = std.math.floatMax(f32);
        for (self.nodes[row_index + 1 ..], row_index + 1..) |*node, index| {
            if (node.list != row.list or node.row != row.row) break;
            if (!node.focusable) continue;
            const cost = if (step) |taken| cost: {
                if (index == taken.from) continue;
                if (!navigation.isPast(&self.nodes[taken.from], node, taken.direction)) continue;
                break :cost navigation.costTo(&self.nodes[taken.from], node, taken.direction) orelse continue;
            } else node.rect.x + node.rect.y;
            if (cost < best_cost) {
                best = index;
                best_cost = cost;
            }
        }
        if (step != null) return best;
        return if (row.focusable) row_index else best;
    }

    /// The first thing in a row that can be pressed on its own.
    fn firstInRow(self: *const Hands, row_index: usize) ?usize {
        const row = &self.nodes[row_index];
        var best: ?usize = null;
        for (self.nodes[row_index + 1 ..], row_index + 1..) |*node, index| {
            if (node.list != row.list or node.row != row.row) break;
            if (node.focusable and (best == null or node.rect.x < self.nodes[best.?].rect.x)) best = index;
        }
        return best;
    }

    fn firstRowOf(self: *const Hands, list: Entity) ?usize {
        for (self.nodes, 0..) |*node, index| {
            if (node.part != .row or node.entity != list or !node.isSeen()) continue;
            if (self.nearestIn(index, null)) |found| return found;
        }
        return null;
    }

    // ─── Page and edge keys ──────────────────────────────────────────────────

    fn turnPage(self: *Hands, way: i8) void {
        if (self.focusList()) |in| {
            const geometry = in.held.geometry;
            const lines: usize = @intFromFloat(@max(@floor(in.held.scroll.room / @max(geometry.pitch, 1)) - 1, 1));
            const step = lines * in.across();
            const last = in.held.order.items.len - 1;
            const target = if (way < 0) in.position -| step else @min(in.position + step, last);
            return self.focusRow(&in, target);
        }
        const area = self.areaForKeys() orelse return;
        const scroll = area.y orelse area.x orelse return;
        if (!scroll.by(scroll.page() * @as(f64, @floatFromInt(way)))) return;
        letGo(area);
        self.scrolled(area);
    }

    fn toEdge(self: *Hands, way: i8) void {
        if (self.focusList()) |in| {
            return self.focusRow(&in, if (way < 0) 0 else in.held.order.items.len - 1);
        }
        const area = self.areaForKeys() orelse return;
        const scroll = area.y orelse area.x orelse return;
        scroll.to(if (way < 0) 0 else scroll.limit());
        letGo(area);
        self.scrolled(area);
    }
};

/// The air kept around what comes into sight, pixels at 1080p.
const reveal_margin: f64 = 24;

fn spotOf(node: *const Node) Spot {
    return .{ .entity = node.entity, .row = node.row, .piece = node.piece };
}

fn isBar(node: *const Node) bool {
    return node.part == .scroll_track or node.part == .scroll_thumb;
}

fn isFlung(area: Area) bool {
    if (area.x) |scroll| if (scroll.isFlung()) return true;
    if (area.y) |scroll| if (scroll.isFlung()) return true;
    return false;
}

/// The node a spot is, of those that are drawn.
pub fn indexOf(nodes: []const Node, spot: Spot) ?usize {
    if (spot.isNone()) return null;
    for (nodes, 0..) |*node, index| {
        if (node.entity == spot.entity and node.row == spot.row and node.piece == spot.piece and !isBar(node)) return index;
    }
    return null;
}

/// Where a pointer is along a scroll bar's track, and how long that is, in pixels
/// at 1080p.
fn along(track: layout.Rect, at: [2]f32, upright: bool, scale: f32) struct { at: f64, length: f64 } {
    const start = if (upright) track.y else track.x;
    const length = if (upright) track.h else track.w;
    const pointed = if (upright) at[1] else at[0];
    return .{ .at = (pointed - start) / scale, .length = length / scale };
}

test {
    _ = @import("interact_tests.zig");
    _ = @import("corner_cases_tests.zig");
    _ = @import("value_input_tests.zig");
}
