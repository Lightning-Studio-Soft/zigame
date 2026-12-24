//! A window in somebody's hand, with a pointer and with a pad: `window_input.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const interact = @import("interact.zig");
const layout = @import("layout.zig");
const stack = @import("stack.zig");
const window_layout = @import("window_layout.zig");
const Page = @import("page_test_kit.zig").Page;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Rect = layout.Rect;
const Window = components.Window;

/// A screen with one window at 200, 200, 400 by 300, with two buttons in it.
const Room = struct {
    page: Page,
    bag: u32,
    at: [2]f32 = .{ 0, 0 },

    fn init(window: Window) !Room {
        var out = Room{ .page = try .init(1920, 1080), .bag = 0 };
        errdefer out.page.deinit();
        out.bag = try out.box("Bag", 200, 200, window);
        for ([_][]const u8{ "One", "Two" }) |name| _ = try out.page.add(name, out.bag, components.Button{ .size = .{ 100, 60, 0, 0 }, .width_mode = .percent });
        _ = try out.page.frame(.{});
        return out;
    }

    fn deinit(self: *Room) void {
        self.page.deinit();
    }

    fn box(self: *Room, name: []const u8, left: f32, top: f32, window: Window) !u32 {
        const entity = try self.page.add(name, self.page.root, components.Panel{ .anchor = .top_left, .pivot = .top_left, .offset = .{ left, top, 0, 0 }, .size = .{ 400, 300, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .layout = .column, .justify = .start, .padding = 10, .gap = 10 });
        var made = window;
        if (made.title_len == 0 and made.handle_len == 0) made.setTitle("Bag");
        try self.page.instance.world.setComponent(entity, Window, made);
        return entity;
    }

    fn rect(self: *Room) !Rect {
        return (try self.page.node("Bag")).rect;
    }

    fn piece(self: *Room, part: layout.Part, which: u32) !layout.Node {
        for (self.page.nodes) |node| if (node.entity == self.bag and node.part == part and node.piece == which) return node;
        return error.NoSuchPiece;
    }

    /// A place on the title that is none of its buttons.
    fn onTitle(self: *Room) ![2]f32 {
        const bar = (try self.piece(.title_bar, window_layout.title_piece)).rect;
        return .{ bar.x + 120, bar.y + bar.h / 2 };
    }

    fn press(self: *Room, at: [2]f32) !void {
        self.at = at;
        _ = try self.page.frame(.{ .pointer = at, .pointer_moved = true });
        _ = try self.page.frame(.{ .pointer = at, .click = true, .held = true });
    }

    /// The pointer goes on by that much with the button down.
    fn drag(self: *Room, by: [2]f32) !void {
        self.at = .{ self.at[0] + by[0], self.at[1] + by[1] };
        _ = try self.page.frame(.{ .pointer = self.at, .pointer_moved = true, .held = true });
    }

    fn letGo(self: *Room) !void {
        _ = try self.page.frame(.{ .pointer = self.at });
    }

    fn click(self: *Room, at: [2]f32) !void {
        try self.press(at);
        try self.letGo();
    }

    /// The part of the window that has the focus.
    fn focusOn(self: *Room) ?layout.Part {
        for (self.page.nodes) |node| if (node.focused) return node.part;
        return null;
    }

    fn placed(self: *Room) @import("windows.zig").Place {
        return self.page.instance.view.windows.placeOf(self.bag);
    }
};

fn on(rect: Rect) [2]f32 {
    return .{ rect.x + rect.w / 2, rect.y + rect.h / 2 };
}

test "ui.window_input: by its title it goes with the pointer, once the pointer means it" {
    var room = try Room.init(.{ .snap = 0 });
    defer room.deinit();
    try room.press(try room.onTitle());
    // A hand that is not quite still moves nothing.
    try room.drag(.{ 3, 2 });
    try expectEqual(Rect{ .x = 200, .y = 200, .w = 400, .h = 300 }, try room.rect());
    try room.drag(.{ 117, 58 });
    try expectEqual(Rect{ .x = 320, .y = 260, .w = 400, .h = 300 }, try room.rect());
    // What is in it goes with it.
    try expectEqual(@as(f32, 330), (try room.page.node("One")).rect.x);
    // Its place is not the player's until it is let go.
    try expectEqual(layout.null_entity, room.page.instance.view.windows.changed);
    try room.letGo();
    try expectEqual(room.bag, room.page.instance.view.windows.changed);
    try room.drag(.{ 400, 0 });
    try expectEqual(@as(f32, 320), (try room.rect()).x);
    try expectEqual([2]f32{ 120, 60 }, room.placed().offset);
    // It was no press on anything.
    try expectEqual(@as(usize, 0), room.page.instance.bus.queue.items.len);
}

test "ui.window_input: near an edge of the screen or of another window it comes to stand at that" {
    var room = try Room.init(.{});
    defer room.deinit();
    const map = try room.box("Map", 1000, 180, .{});
    try room.press(try room.onTitle());
    try room.drag(.{ -194, 100 });
    try expectEqual(@as(f32, 0), (try room.rect()).x);
    try expectEqual(@as(f32, 300), (try room.rect()).y);
    // Farther away than that it is where the hand has it.
    try room.drag(.{ 14, 0 });
    try expectEqual(@as(f32, 20), (try room.rect()).x);
    // Its right edge at the left one of the map, whose top is 6 px from its own.
    try room.drag(.{ 577, -114 });
    try expectEqual(@as(f32, 600), (try room.rect()).x);
    try expectEqual(@as(f32, 180), (try room.rect()).y);
    try room.letGo();
    // A window of another screen is as good.
    _ = map;
    const other = [_]@import("windows.zig").Box{.{ .at = .{ 700, 500 }, .size = .{ 300, 300 } }};
    try room.press(try room.onTitle());
    room.at = .{ room.at[0] - 295, room.at[1] + 320 };
    _ = try room.page.frame(.{ .pointer = room.at, .pointer_moved = true, .held = true, .others = &other });
    try expectEqual(@as(f32, 300), (try room.rect()).x);
    try expectEqual(@as(f32, 500), (try room.rect()).y);
}

test "ui.window_input: an edge makes it bigger and a corner both ways, and the other edges stay" {
    var room = try Room.init(.{ .resizes = true, .snap = 0 });
    defer room.deinit();
    // The right edge, beside what is in it.
    try room.press(.{ 598, 430 });
    try room.drag(.{ 100, 40 });
    try expectEqual(Rect{ .x = 200, .y = 200, .w = 500, .h = 300 }, try room.rect());
    try room.letGo();
    // The left one: the right one stays where it is.
    try room.press(.{ 202, 430 });
    try room.drag(.{ -50, 0 });
    try expectEqual(Rect{ .x = 150, .y = 200, .w = 550, .h = 300 }, try room.rect());
    try room.letGo();
    // The corner at the lower right, and never less than it may be.
    try room.press(.{ 690, 490 });
    try room.drag(.{ 60, 70 });
    try expectEqual(Rect{ .x = 150, .y = 200, .w = 610, .h = 370 }, try room.rect());
    try room.drag(.{ -900, -900 });
    try expectEqual(Rect{ .x = 150, .y = 200, .w = 200, .h = 120 }, try room.rect());
    try room.letGo();
    try expectEqual([2]f32{ 200, 120 }, room.placed().size);
}

test "ui.window_input: one that does not resize has no edges, and what is pressed in one that does is pressed" {
    var room = try Room.init(.{ .snap = 0 });
    defer room.deinit();
    try room.press(.{ 598, 430 });
    try room.drag(.{ 100, 40 });
    try expectEqual(Rect{ .x = 200, .y = 200, .w = 400, .h = 300 }, try room.rect());
    try room.letGo();
    room.page.instance.world.getComponentMut(room.bag, Window).?.resizes = true;
    room.page.instance.world.getComponentMut(room.bag, components.Panel).?.padding = 2;
    _ = try room.page.frame(.{});
    // The button goes up to the edge, and the edge to the button.
    const button = (try room.page.node("One")).rect;
    try room.page.wait(1);
    try room.press(.{ button.right() - 2, button.y + 10 });
    try expect(room.page.instance.view.windows.held == null);
    try expectEqual(@as(usize, 1), room.page.instance.bus.queue.items.len);
    try room.letGo();
}

test "ui.window_input: the edge that would be dragged lights up, and goes out again" {
    var room = try Room.init(.{ .resizes = true });
    defer room.deinit();
    const before = room.page.pieces(.window_grip);
    _ = try room.page.frame(.{ .pointer = .{ 598, 430 }, .pointer_moved = true });
    try expectEqual(before + 1, room.page.pieces(.window_grip));
    _ = try room.page.frame(.{ .pointer = .{ 597, 497 }, .pointer_moved = true });
    try expectEqual(before + 2, room.page.pieces(.window_grip));
    _ = try room.page.frame(.{ .pointer = .{ 400, 430 }, .pointer_moved = true });
    try expectEqual(before, room.page.pieces(.window_grip));
}

test "ui.window_input: two presses on its title put it back where its file has it" {
    var room = try Room.init(.{ .resizes = true, .snap = 0 });
    defer room.deinit();
    try room.press(try room.onTitle());
    try room.drag(.{ 300, 200 });
    try room.letGo();
    try room.page.wait(interact.double_press_frames + 1);
    try room.click(try room.onTitle());
    try expectEqual(@as(f32, 500), (try room.rect()).x);
    try room.click(try room.onTitle());
    try expectEqual(Rect{ .x = 200, .y = 200, .w = 400, .h = 300 }, try room.rect());
    try expectEqual(room.bag, room.page.instance.view.windows.changed);
}

test "ui.window_input: a press on it, wherever, brings it before the others" {
    var room = try Room.init(.{});
    defer room.deinit();
    _ = try room.box("Map", 300, 250, .{});
    try room.page.wait(1);
    const windows = &room.page.instance.view.windows;
    try expectEqual(@as(usize, 0), windows.heightOf(room.bag));
    try room.click(.{ 220, 480 });
    try expectEqual(@as(usize, 1), windows.heightOf(room.bag));
    // Now it is what the pointer finds where both are.
    try room.press(.{ 400, 300 });
    try expect(room.page.instance.world.getComponent(room.page.instance.focus, components.Button) != null);
}

test "ui.window_input: the lock keeps it where it is until it is pressed again" {
    var room = try Room.init(.{ .locks = true, .resizes = true, .snap = 0 });
    defer room.deinit();
    try room.click(on((try room.piece(.window_button, window_layout.lock_piece)).rect));
    try expect(room.placed().is_locked);
    try expectEqual(room.bag, room.page.instance.view.windows.changed);
    try room.press(try room.onTitle());
    try room.drag(.{ 100, 100 });
    try room.letGo();
    try room.press(.{ 598, 430 });
    try room.drag(.{ 100, 0 });
    try room.letGo();
    try expectEqual(Rect{ .x = 200, .y = 200, .w = 400, .h = 300 }, try room.rect());
    try room.click(on((try room.piece(.window_button, window_layout.lock_piece)).rect));
    try expect(!room.placed().is_locked);
    try room.press(try room.onTitle());
    try room.drag(.{ 100, 100 });
    try expectEqual(@as(f32, 300), (try room.rect()).x);
}

test "ui.window_input: the cross says that the screen goes" {
    var room = try Room.init(.{});
    defer room.deinit();
    try room.click(on((try room.piece(.window_button, window_layout.close_piece)).rect));
    try expect(room.page.instance.view.windows.closes);
    try expect(room.page.instance.view.windows.held == null);
}

test "ui.window_input: a heading of its own moves it, and so does all of one that names itself" {
    var by_heading = Window{ .snap = 0 };
    by_heading.setHandle("Heading");
    var room = try Room.init(by_heading);
    defer room.deinit();
    const heading = try room.page.add("Heading", room.bag, components.Panel{ .size = .{ 100, 80, 0, 0 }, .height_mode = .pixels });
    _ = try room.page.add("Picture", heading, components.Text{});
    try room.page.wait(1);
    const at = on((try room.page.node("Picture")).rect);
    try room.press(at);
    try room.drag(.{ 100, 50 });
    try expectEqual(@as(f32, 300), (try room.rect()).x);
    try room.letGo();
    // Beside it nothing has hold of it.
    try room.press(.{ 320, 545 });
    try room.drag(.{ 100, 50 });
    try expectEqual(@as(f32, 300), (try room.rect()).x);
    try room.letGo();
    room.page.instance.world.getComponentMut(room.bag, Window).?.setHandle("Bag");
    try room.press(.{ 320, 545 });
    try room.drag(.{ 100, 50 });
    try expectEqual(@as(f32, 400), (try room.rect()).x);
    try room.letGo();
    // And its buttons are still pressed.
    try room.press(on((try room.page.node("One")).rect));
    try expect(room.page.instance.view.windows.held == null);
}

test "ui.window_input: with a pad its title is taken, moved and put down, or put back" {
    var room = try Room.init(.{ .resizes = true });
    defer room.deinit();
    // It begins on what is in it, not on the bar.
    try expectEqual(layout.Part.none, room.focusOn().?);
    _ = try room.page.frame(.{ .up = true });
    try expectEqual(layout.Part.title_bar, room.focusOn().?);
    _ = try room.page.frame(.{ .accept = true });
    try expect(room.page.instance.view.windows.held.?.by_keys);
    _ = try room.page.frame(.{ .right = true });
    _ = try room.page.frame(.{ .down = true });
    try expectEqual(Rect{ .x = 232, .y = 232, .w = 400, .h = 300 }, try room.rect());
    // The stick moves it smoothly, and is no direction then.
    _ = try room.page.frame(.{ .right = true, .lean = .{ 0.5, 0 } });
    try expectEqual(@as(f32, 239), (try room.rect()).x);
    // The other one makes it bigger, and so does Shift with a direction.
    _ = try room.page.frame(.{ .stick = .{ 1, 0 } });
    _ = try room.page.frame(.{ .down = true, .shift = true });
    try expectEqual(Rect{ .x = 239, .y = 232, .w = 414, .h = 332 }, try room.rect());
    // The focus has gone nowhere meanwhile.
    try expectEqual(layout.Part.title_bar, room.focusOn().?);
    _ = try room.page.frame(.{ .accept = true });
    try expect(room.page.instance.view.windows.held == null);
    try expectEqual(room.bag, room.page.instance.view.windows.changed);
    room.page.instance.view.windows.changed = layout.null_entity;

    _ = try room.page.frame(.{ .accept = true });
    _ = try room.page.frame(.{ .left = true });
    try expectEqual(@as(f32, 207), (try room.rect()).x);
    _ = try room.page.frame(.{ .back = true });
    try expectEqual(@as(f32, 239), (try room.rect()).x);
    try expectEqual(layout.null_entity, room.page.instance.view.windows.changed);
}

test "ui.window_input: what the edge of the screen held back is not kept for the way home" {
    var room = try Room.init(.{});
    defer room.deinit();
    _ = try room.page.frame(.{ .up = true });
    _ = try room.page.frame(.{ .accept = true });
    for (0..80) |_| _ = try room.page.frame(.{ .left = true });
    const far = (try room.rect()).x;
    try expectEqual(@as(f32, 0), far);
    _ = try room.page.frame(.{ .right = true });
    try expectEqual(far + 32, (try room.rect()).x);
}

test "ui.window_input: a pointer that presses while a pad has it lets go of it where it is" {
    var room = try Room.init(.{});
    defer room.deinit();
    _ = try room.page.frame(.{ .up = true });
    _ = try room.page.frame(.{ .accept = true });
    _ = try room.page.frame(.{ .right = true });
    try room.press(on((try room.page.node("Two")).rect));
    try expect(room.page.instance.view.windows.held == null);
    try expectEqual(@as(f32, 232), (try room.rect()).x);
    try expectEqual(room.bag, room.page.instance.view.windows.changed);
}

test "ui.window_input: a rollback that runs a frame again moves nothing twice" {
    var room = try Room.init(.{ .snap = 0 });
    defer room.deinit();
    const at = try room.onTitle();
    _ = try room.page.frame(.{ .pointer = at, .pointer_moved = true, .click = true, .held = true, .is_rerun = true });
    try expect(room.page.instance.view.windows.held == null);
    _ = try room.page.frame(.{ .up = true });
    _ = try room.page.frame(.{ .accept = true });
    _ = try room.page.frame(.{ .right = true });
    _ = try room.page.frame(.{ .right = true, .is_rerun = true });
    try expectEqual(@as(f32, 232), (try room.rect()).x);
}
