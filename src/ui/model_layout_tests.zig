//! A 3D model on a screen as the layout has it, and the hands that turn it:
//! `model_layout.zig` and `interact.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const dump = @import("dump.zig");
const layout = @import("layout.zig");
const model_layout = @import("model_layout.zig");
const Page = @import("page_test_kit.zig").Page;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const ModelView = components.ModelView;
const setString = components.ui_common.setString;

fn has(events: []const event_bus.Event, kind: event_bus.Kind) usize {
    var many: usize = 0;
    for (events) |event| {
        if (event.kind == kind) many += 1;
    }
    return many;
}

fn on(node: layout.Node) [2]f32 {
    return .{ node.rect.x + node.rect.w / 2, node.rect.y + node.rect.h / 2 };
}

/// The hero, seen from the front, who can be turned.
fn hero() ModelView {
    var view = ModelView{ .yaw = 0, .turnable = true };
    view.setEntity("Hero");
    return view;
}

/// How far the doll is turned.
fn turned(page: *Page) !f64 {
    return (try page.node("Doll")).value;
}

fn focusName(page: *Page) []const u8 {
    return page.instance.world.getName(page.instance.focus) orelse "";
}

test "ui.model_layout: what a file says of the view is kept within what can be seen" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var view = ModelView{ .yaw = 370, .pitch = 200, .zoom = 0, .aim = -3, .spin = std.math.inf(f32), .light = -1 };
    view.setModel("assets/models/sword.glb");
    view.setClip("Idle");
    _ = try page.add("Prize", page.root, view);
    _ = try page.layOut();
    const node = try page.node("Prize");
    try expectEqual(layout.Kind.model, node.kind);
    try expectEqual(@as(f64, 10), node.value);
    const look = node.model.?;
    try expectEqualStrings("assets/models/sword.glb", look.model);
    try expectEqualStrings("Idle", look.clip);
    try expectEqual(@as(f32, 10), look.yaw);
    try expectEqual(@as(f32, 85), look.pitch);
    try expectEqual(@as(f32, 0.05), look.zoom);
    try expectEqual(@as(f32, 0), look.aim);
    try expectEqual(@as(f32, 0), look.spin);
    try expectEqual(@as(f32, 0), look.light);
    // One that only stands there is a picture: nobody comes to it.
    try expect(!node.focusable);
}

test "ui.model_layout: somebody of the game goes before a file" {
    var view = ModelView{};
    view.setModel("cube");
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const entity = try page.add("Doll", page.root, view);
    _ = try page.layOut();
    try expectEqualStrings("cube", (try page.node("Doll")).model.?.name());
    page.instance.world.getComponentMut(entity, ModelView).?.setEntity("Hero");
    _ = try page.layOut();
    try expectEqualStrings("Hero", (try page.node("Doll")).model.?.name());
}

test "ui.model_layout: each row of a list shows its own model, and one that names none shows nothing" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const prizes = try page.store.open("prizes");
    try prizes.replace(&.{
        &.{ .{ .name = "id", .value = .{ .number = 1 } }, .{ .name = "model", .value = .{ .text = "sword" } } },
        &.{ .{ .name = "id", .value = .{ .number = 2 } }, .{ .name = "model", .value = .{ .text = "shield" } } },
        &.{.{ .name = "id", .value = .{ .number = 3 } }},
    });
    const list = try page.list("Prizes", "prizes", 400, 600);
    var view = ModelView{ .size = .{ 96, 96, 0, 0 } };
    view.setModel("assets/models/{item.model}.glb");
    _ = try page.add("Prize", list, view);
    _ = try page.layOut();
    const expected = [_][]const u8{ "assets/models/sword.glb", "assets/models/shield.glb", "" };
    try expectRows(&page, &expected);

    // One row is another thing now: its model is that one, and the others are theirs.
    try prizes.update(1, &.{.{ .name = "model", .value = .{ .text = "axe" } }});
    _ = try page.layOut();
    try expectRows(&page, &.{ expected[0], "assets/models/axe.glb", expected[2] });
}

fn expectRows(page: *Page, expected: []const []const u8) !void {
    var many: usize = 0;
    for (page.nodes) |node| if (node.kind == .model) {
        try expect(many < expected.len);
        try expectEqualStrings(expected[many], node.model.?.model);
        many += 1;
    };
    try expectEqual(expected.len, many);
}

test "ui.model_layout: rectangles only have no look, and still say where one stands and who can be there" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Doll", page.root, hero());
    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(allocator);
    try layout.layout(allocator, &page.instance.world, .{ .width = 1920, .height = 1080, .theme = &page.theme }, &nodes);
    for (nodes.items) |node| if (node.kind == .model) {
        try expectEqual(null, node.model);
        try expect(node.focusable);
        try expectEqual(@as(f32, 320), node.rect.w);
        return;
    };
    return error.NoSuchNode;
}

test "ui.model_layout: a drag turns it half a degree a pixel from where it was taken, and letting go says so once" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Doll", page.root, hero());
    _ = try page.frame(.{});
    const at = on(try page.node("Doll"));

    var events = try page.frame(.{ .pointer = at, .pointer_moved = true, .click = true, .held = true });
    // In the hand, and where it was.
    try expectEqual(@as(f64, 0), try turned(&page));
    try expectEqual(@as(usize, 0), has(events, .change));
    events = try page.frame(.{ .pointer = .{ at[0] + 60, at[1] + 40 }, .pointer_moved = true, .held = true });
    try expectEqual(@as(f64, 30), try turned(&page));
    try expectEqual(@as(usize, 1), has(events, .change));
    // A hand that rests says nothing.
    events = try page.frame(.{ .pointer = .{ at[0] + 60, at[1] + 40 }, .held = true });
    try expectEqual(@as(usize, 0), has(events, .change));
    // Far off its side it is still in the hand, and past half way round it is behind.
    _ = try page.frame(.{ .pointer = .{ at[0] + 500, at[1] }, .pointer_moved = true, .held = true });
    try expectEqual(@as(f64, -110), try turned(&page));
    // Back where it was taken it is as it was: nothing adds up.
    _ = try page.frame(.{ .pointer = at, .pointer_moved = true, .held = true });
    try expectEqual(@as(f64, 0), try turned(&page));
    _ = try page.frame(.{ .pointer = .{ at[0] - 20, at[1] }, .pointer_moved = true, .held = true });
    events = try page.frame(.{ .pointer = .{ at[0] - 20, at[1] } });
    try expectEqual(@as(usize, 1), has(events, .submit));
    try expectEqual(@as(usize, 0), has(events, .change));
    // Let go is let go.
    events = try page.frame(.{ .pointer = .{ at[0] + 90, at[1] }, .pointer_moved = true });
    try expectEqual(@as(f64, -10), try turned(&page));
    try expectEqual(@as(usize, 0), has(events, .submit));
}

test "ui.model_layout: on a finer screen the same way of the hand turns it as far" {
    var page = try Page.init(3840, 2160);
    defer page.deinit();
    _ = try page.add("Doll", page.root, hero());
    _ = try page.frame(.{});
    const at = on(try page.node("Doll"));
    _ = try page.frame(.{ .pointer = at, .pointer_moved = true, .click = true, .held = true });
    _ = try page.frame(.{ .pointer = .{ at[0] + 120, at[1] }, .pointer_moved = true, .held = true });
    try expectEqual(@as(f64, 30), try turned(&page));
}

test "ui.model_layout: left and right turn the one with the focus, up and down walk past it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const stack = try page.add("Column", page.root, components.Panel{ .layout = .column, .gap = 20, .padding = 0, .size = .{ 400, 700, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    _ = try page.add("Above", stack, components.Button{ .size = .{ 200, 40, 0, 0 } });
    _ = try page.add("Doll", stack, hero());
    _ = try page.add("Below", stack, components.Button{ .size = .{ 200, 40, 0, 0 } });
    _ = try page.frame(.{});
    try expectEqual(@as(f32, 0), (try page.node("Doll")).border);
    _ = try page.frame(.{ .down = true });
    try expectEqualStrings("Doll", focusName(&page));
    // The one the keys are on is seen to be it.
    try expect((try page.node("Doll")).border > 0);

    const events = try page.frame(.{ .right = true });
    try expectEqual(@as(f64, 15), try turned(&page));
    try expectEqual(@as(usize, 1), has(events, .change));
    try expectEqual(@as(usize, 1), has(events, .submit));
    for (0..3) |_| _ = try page.frame(.{ .left = true });
    try expectEqual(@as(f64, -30), try turned(&page));
    try expectEqualStrings("Doll", focusName(&page));
    _ = try page.frame(.{ .down = true });
    try expectEqualStrings("Below", focusName(&page));
    _ = try page.frame(.{ .up = true });
    try expectEqualStrings("Doll", focusName(&page));
}

test "ui.model_layout: a stick turns the one with the focus as long as it is pushed, and scrolls what is beside it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const area = try page.add("Area", page.root, components.Panel{ .size = .{ 400, 300, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .scroll = .vertical, .layout = .column, .padding = 0 });
    _ = try page.add("Doll", area, hero());
    _ = try page.line("Story", area, "Born under a wandering star.", 600);
    _ = try page.frame(.{});
    try expectEqualStrings("Doll", focusName(&page));

    var submits: usize = 0;
    for (0..10) |_| submits += has(try page.frame(.{ .stick = .{ 1, 0 } }), .submit);
    try expectEqual(@as(f64, 30), try turned(&page));
    for (0..4) |_| submits += has(try page.frame(.{ .stick = .{ -0.5, 0 } }), .submit);
    try expectEqual(@as(f64, 24), try turned(&page));
    try expectEqual(@as(usize, 0), submits);
    // It comes to rest: it has been turned, once.
    try expectEqual(@as(usize, 1), has(try page.frame(.{}), .submit));
    try expectEqual(@as(usize, 0), has(try page.frame(.{}), .submit));
    // Down is no turn: the page it stands in goes on.
    for (0..5) |_| _ = try page.frame(.{ .stick = .{ 0, 1 } });
    try expectEqual(@as(f64, 24), try turned(&page));
    try expect(page.instance.view.areas.get(area).?.y.offset > 0);
}

test "ui.model_layout: a slider that is bound to the same value turns it, and a hand on it moves the slider" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var view = hero();
    view.setBind("screen.turn");
    _ = try page.add("Doll", page.root, view);
    var made = components.Slider{ .min = -180, .max = 180, .size = .{ 230, 56, 0, 0 }, .offset = .{ 0, 300, 0, 0 } };
    setString(&made.bind, &made.bind_len, "screen.turn");
    _ = try page.add("Turn", page.root, made);
    _ = try page.frame(.{});
    const way = (try page.node("Turn")).fill_rect;
    _ = try page.frame(.{ .pointer = .{ way.x + way.w * 0.75, way.y + way.h / 2 }, .pointer_moved = true, .click = true, .held = true });
    _ = try page.frame(.{});
    try expectEqual(@as(f64, 90), try turned(&page));

    const at = on(try page.node("Doll"));
    _ = try page.frame(.{ .pointer = at, .pointer_moved = true, .click = true, .held = true });
    _ = try page.frame(.{ .pointer = .{ at[0] - 200, at[1] }, .pointer_moved = true, .held = true });
    try expectEqual(@as(f64, -10), try turned(&page));
    try expectEqual(@as(f64, -10), (try page.node("Turn")).value);
}

test "ui.model_layout: one that is off is turned by nobody, and still shows how it stands" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const entity = try page.add("Doll", page.root, hero());
    var never = components.ShowWhen{ .effect = .enable };
    never.setWhen("1 = 2");
    try page.instance.world.setComponent(entity, components.ShowWhen, never);
    _ = try page.frame(.{});
    const node = try page.node("Doll");
    try expect(!node.focusable and !node.enabled);
    _ = try page.frame(.{ .pointer = on(node), .pointer_moved = true, .click = true, .held = true });
    _ = try page.frame(.{ .pointer = .{ on(node)[0] + 60, on(node)[1] }, .pointer_moved = true, .held = true });
    try expectEqual(@as(f64, 0), try turned(&page));
}

test "ui.model_layout: one that only stands there is pressed through, so its row is the one that is chosen" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.fill("cars", 3);
    const list = try page.list("Cars", "cars", 400, 600);
    page.instance.world.getComponentMut(list, components.List).?.select = .one;
    var view = ModelView{ .size = .{ 96, 96, 0, 0 } };
    view.setModel("cube");
    _ = try page.add("Car", list, view);
    _ = try page.frame(.{});
    const at = on(for (page.nodes) |node| {
        if (node.kind == .model and node.row_index == 1) break node;
    } else return error.NoSuchNode);
    // The rows all fit, so a press counts as it goes down.
    const events = try page.frame(.{ .pointer = at, .pointer_moved = true, .click = true, .held = true });
    try expectEqual(@as(usize, 1), has(events, .select));
    try expect(page.row(1).?.selected);
}

test "ui.model_layout: how far it has turned by itself goes by the frames of its screen, and round" {
    try expectEqual(@as(f32, 30), model_layout.spunBy(30, 60));
    try expectEqual(@as(f32, 0.5), model_layout.spunBy(30, 1));
    try expectEqual(@as(f32, 30), model_layout.spunBy(30, 13 * 60));
    try expectEqual(@as(f32, 270), model_layout.spunBy(-90, 60));
    try expectEqual(@as(f32, 0), model_layout.spunBy(0, 12345));
    const late = model_layout.spunBy(720, std.math.maxInt(u32));
    try expect(late >= 0 and late <= 360);
    try expectEqual(@as(f64, 1.5), model_layout.secondsOf(90));
}

test "ui.model_layout: the words of a screen say who is shown and how they stand" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.add("Doll", page.root, hero());
    _ = try page.frame(.{});
    _ = try page.frame(.{ .right = true });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try dump.write(page.nodes, &out.writer);
    if (std.mem.indexOf(u8, out.written(), " model=\"Hero\" turn=15") == null) {
        std.debug.print("{s}\n", .{out.written()});
        return error.NotSaid;
    }
    // Nothing about it is something to complain of.
    var findings = try dump.lint(allocator, page.nodes, "ui/sheet.json");
    defer findings.deinit();
    try expectEqual(@as(usize, 0), findings.items.len);
}
