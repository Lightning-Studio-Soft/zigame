//! **The lane views**: the grid, the views
//! following the lanes, each worker told its picture's size and rate, frames
//! read from real rings, focus, maximise, compare, `Esc`, each view's own
//! camera, the `⋯` menu, a dead worker's Start again, and Play's copy picker.
//! The workers are pretend (`lane_views_demo.zig`): they write known frames
//! into real rings, so everything from the ring on is the real path.
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const window_keys_tests = @import("window_keys_tests.zig");
const lane_views = @import("lane_views.zig");
const demo_mod = @import("lane_views_demo.zig");
const shortcuts = @import("shortcuts.zig");
const picture_ring = @import("../lanes/picture_ring.zig");
const preview_scene = @import("preview_scene.zig");
const math = @import("../math/vec.zig");

const LaneViews = lane_views.LaneViews;
const Demo = demo_mod.Demo;
const Recorder = lane_views.play.Recorder;
const FlyCamera = preview_scene.FlyCamera;
const Fixture = window_keys_tests.Fixture;
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const sandboxSession = @import("chat_subagents_tests.zig").sandboxSession;
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const test_project = @import("../project/test_project.zig");
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const ctrl: dvui.enums.Mod = shortcuts.primary_mod;
const control: dvui.enums.Mod = .lcontrol;
const control_shift: dvui.enums.Mod = @fromBackingInt(@intCast(@backingInt(dvui.enums.Mod.lcontrol) | @backingInt(dvui.enums.Mod.lshift)));
const alt: dvui.enums.Mod = .lalt;

const three = [_]demo_mod.Lane{
    .{ .name = "fox-ai", .last_tool = "set_component", .last_call_age = 2, .changed = 3 },
    .{ .name = "fox-flee", .last_tool = "run_tests", .last_call_age = 40, .changed = 4 },
    .{ .name = "fox-pack", .last_tool = "edit_script", .last_call_age = 15, .changed = 1 },
};

/// Views over pretend lanes, with their rings in a temporary folder.
const Bench = struct {
    tmp: std.testing.TmpDir,
    folder: []u8,
    demo: *Demo,
    views: *LaneViews,
    recorder: *Recorder,

    fn init(lanes: []const demo_mod.Lane) !Bench {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const folder = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(folder);
        const recorder = try allocator.create(Recorder);
        recorder.* = .{};
        errdefer allocator.destroy(recorder);
        const demo = try Demo.create(allocator, io, folder, lanes);
        errdefer demo.source().destroy();
        const views = try LaneViews.create(allocator, io, demo.source(), .{
            .ring_dir = folder,
            .rings_here = true,
            .pid = 7,
            .launcher = recorder.launcher(),
        });
        return .{ .tmp = tmp, .folder = folder, .demo = demo, .views = views, .recorder = recorder };
    }

    fn deinit(self: *Bench) void {
        self.views.destroy(null);
        allocator.destroy(self.recorder);
        allocator.free(self.folder);
        self.tmp.cleanup();
    }

    fn sync(self: *Bench, now: f64) void {
        self.views.sync(null, now, FlyCamera.lookingAt(math.vec3(4, 3, 6), math.vec3(0, 0, 0)));
    }

    /// Put lane view `view`'s picture at a size, as drawing it would.
    fn show(self: *Bench, view: usize, width: f32, height: f32) void {
        self.views.lanes.items[view - 1].picture_rect = .{ .x = 0, .y = 0, .w = width, .h = height };
    }
};

// ─── The views follow the lanes ─────────────────────────────────────────────

test "lane_views: the views follow the lanes: one view each after main, a focused lane keeps its focus by name" {
    var bench = try Bench.init(&three);
    defer bench.deinit();
    bench.sync(0);
    try expect(bench.views.active());
    try expectEqual(@as(usize, 4), bench.views.viewCount());
    try expectEqualStrings("fox-flee", bench.views.rowOf(2).?.name.slice());
    bench.views.focusView(2);
    bench.demo.remove("fox-ai");
    bench.sync(0.1);
    try expectEqual(@as(usize, 3), bench.views.viewCount());
    try expectEqual(@as(usize, 1), bench.views.focus);
    try expectEqualStrings("fox-flee", bench.views.rowOf(1).?.name.slice());
    bench.demo.remove("fox-flee");
    bench.demo.remove("fox-pack");
    bench.sync(0.2);
    try expect(!bench.views.active());
    try expectEqual(@as(usize, 0), bench.views.focus);
}

test "lane_views: a maximised view stays so while other lanes come and go, and goes back to the grid when its own goes" {
    var bench = try Bench.init(&three);
    defer bench.deinit();
    bench.sync(0);
    bench.views.toggleMaximise(3);
    try bench.demo.add(.{ .name = "fox-zz" });
    bench.demo.remove("fox-ai");
    bench.sync(0.1);
    try expectEqual(lane_views.grid.Mode{ .maximised = 2 }, bench.views.mode);
    try expectEqualStrings("fox-pack", bench.views.rowOf(2).?.name.slice());
    bench.demo.remove("fox-pack");
    bench.sync(0.2);
    try expectEqual(lane_views.grid.Mode.grid, bench.views.mode);
}

// ─── Size and rate ─────────────────────────────────────────────────────────

test "lane_views: each worker is told its picture's size at once, a new size once it holds, 33 ms focused and 100 ms not" {
    var bench = try Bench.init(&three);
    defer bench.deinit();
    bench.sync(0);
    bench.views.focusView(1);
    for (1..4) |view| bench.show(view, 640, 360);
    bench.sync(0.01);
    const first = bench.demo.lastPicture("fox-ai") orelse return error.NoRequest;
    try expectEqual(@as(u32, 640), first.width);
    try expectEqual(@as(u32, 360), first.height);
    try expectEqual(lane_views.grid.focused_interval_ms, first.interval_ms);
    try expectEqual(lane_views.grid.other_interval_ms, (bench.demo.lastPicture("fox-flee") orelse return error.NoRequest).interval_ms);

    // A split being dragged: nothing until the size has held still.
    const sent = bench.demo.pictures.items.len;
    bench.show(1, 600, 340);
    bench.sync(0.05);
    try expectEqual(sent, bench.demo.pictures.items.len);
    bench.sync(0.06 + lane_views.resize_debounce_seconds);
    try expectEqual(@as(u32, 600), bench.demo.lastPicture("fox-ai").?.width);

    // Focus moves: the rates swap.
    bench.views.focusView(2);
    bench.sync(0.5);
    try expectEqual(lane_views.grid.other_interval_ms, bench.demo.lastPicture("fox-ai").?.interval_ms);
    try expectEqual(lane_views.grid.focused_interval_ms, bench.demo.lastPicture("fox-flee").?.interval_ms);
}

test "lane_views: a hidden view's worker stops drawing, and a worker that starts again is told again" {
    var bench = try Bench.init(&three);
    defer bench.deinit();
    bench.sync(0);
    for (1..4) |view| bench.show(view, 400, 240);
    bench.sync(0.01);
    bench.views.toggleMaximise(2);
    bench.sync(0.02);
    try expectEqual(@as(u32, 0), bench.demo.lastPicture("fox-ai").?.width);
    try expectEqual(@as(u32, 400), bench.demo.lastPicture("fox-flee").?.width);

    bench.demo.rowNamed("fox-flee").?.worker = .crashed;
    bench.sync(0.03);
    const before = bench.demo.pictures.items.len;
    bench.demo.rowNamed("fox-flee").?.worker = .running;
    bench.show(2, 400, 240);
    bench.sync(0.04);
    try expectEqual(before + 1, bench.demo.pictures.items.len);
    try expectEqual(@as(u32, 400), bench.demo.lastPicture("fox-flee").?.width);
}

// ─── Frames ────────────────────────────────────────────────────────────────

test "lane_views: a lane's frame reaches its view: the pixels its worker wrote, at the size it was told" {
    var bench = try Bench.init(&three);
    defer bench.deinit();
    bench.sync(0);
    bench.show(1, 64, 36);
    bench.sync(0.01);
    // The pretend worker drew its first frame when told; the next sync reads it.
    bench.sync(0.02);
    const feed = &bench.views.lanes.items[0].feed;
    try expectEqual(@as(u32, 64), feed.width);
    try expectEqual(@as(u32, 36), feed.height);
    var expected: [64 * 36 * 4]u8 = undefined;
    // fox-ai, the first lane made, wears the first colour.
    const rgb = lane_views.lane_colour.at(0);
    demo_mod.paint(&expected, 64, 36, .{ rgb.r, rgb.g, rgb.b });
    try std.testing.expectEqualSlices(u8, &expected, feed.pixels.items);
    // A new size: its worker makes the ring again, from 1 again, and the view follows.
    bench.show(1, 32, 18);
    bench.sync(0.03);
    bench.sync(0.04 + lane_views.resize_debounce_seconds);
    bench.sync(0.05 + lane_views.resize_debounce_seconds);
    try expectEqual(@as(u32, 32), feed.width);
}

/// A pretend worker publishing at 30 frames a second.
const Publisher = struct {
    demo: *Demo,
    frames: u32,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Publisher) void {
        for (0..self.frames) |_| {
            _ = self.demo.publish("fox-ai", null);
            io.sleep(.fromMilliseconds(33), .awake) catch {};
        }
        self.done.store(true, .release);
    }
};

test "lane_views: a frame is under two frames old when the editor reads it, at 30 frames a second" {
    var bench = try Bench.init(&three);
    defer bench.deinit();
    bench.sync(0);
    bench.show(1, 320, 180);
    bench.sync(0.01);
    const lane = &bench.views.lanes.items[0];
    var publisher: Publisher = .{ .demo = bench.demo, .frames = 45 };
    const thread = try std.Thread.spawn(.{}, Publisher.run, .{&publisher});
    // The editor's frame loop: a poll every 16 ms (60 Hz), never waiting.
    var ages: std.ArrayList(i64) = .empty;
    defer ages.deinit(allocator);
    while (!publisher.done.load(.acquire)) {
        if (lane.feed.poll(io, allocator) and lane.feed.read_age_ns >= 0) try ages.append(allocator, lane.feed.read_age_ns);
        io.sleep(.fromMilliseconds(16), .awake) catch {};
    }
    thread.join();
    try expect(ages.items.len >= 20);
    std.mem.sort(i64, ages.items, {}, std.sort.asc(i64));
    const p95 = ages.items[ages.items.len * 95 / 100];
    const worst = ages.items[ages.items.len - 1];
    std.debug.print("lane frame age at read: {d} frames, median {d:.1} ms, p95 {d:.1} ms, worst {d:.1} ms\n", .{
        ages.items.len,
        @as(f64, @floatFromInt(ages.items[ages.items.len / 2])) / 1e6,
        @as(f64, @floatFromInt(p95)) / 1e6,
        @as(f64, @floatFromInt(worst)) / 1e6,
    });
    // Two frames at 30 fps.
    try expect(p95 < 2 * 33_333_333);
}

test "lane_views: a stale frame is one older than three of its intervals (and a second)" {
    try expect(!lane_views.grid.isStale(90, 33));
    try expect(lane_views.grid.isStale(1200, 33));
    try expect(!lane_views.grid.isStale(250, 100));
    try expect(lane_views.grid.isStale(1500, 100));
}

// ─── Focus, maximise, compare, Esc ─────────────────────────────────────────

test "lane_views: focus: Alt+N's view, Ctrl+Tab around and back, maximise follows it, compare keeps the main view" {
    var bench = try Bench.init(&three);
    defer bench.deinit();
    bench.sync(0);
    const views = bench.views;
    try expect(views.runKey(.view_lane, .two));
    try expectEqual(@as(usize, 2), views.focus);
    try expectEqual(@as(usize, 2), views.play_pick);
    try expect(views.runKey(.view_next, .tab));
    try expectEqual(@as(usize, 3), views.focus);
    try expect(views.runKey(.view_next, .tab));
    try expectEqual(@as(usize, 0), views.focus);
    try expect(views.runKey(.view_previous, .tab));
    try expectEqual(@as(usize, 3), views.focus);
    // Alt+9 with three lanes: nothing.
    try expect(views.runKey(.view_lane, .nine));
    try expectEqual(@as(usize, 3), views.focus);

    try expect(views.runKey(.view_maximise, .enter));
    try expectEqual(lane_views.grid.Mode{ .maximised = 3 }, views.mode);
    try expectEqualSlices(&.{3}, views.shown());
    try expect(views.runKey(.view_main, .zero));
    try expectEqual(lane_views.grid.Mode{ .maximised = 0 }, views.mode);
    try expect(views.escape());
    try expectEqual(lane_views.grid.Mode.grid, views.mode);
    try expect(!views.escape());

    views.compare(2);
    try expectEqualSlices(&.{ 0, 2 }, views.shown());
    views.focusView(1);
    try expectEqualSlices(&.{ 0, 1 }, views.shown());
    try expect(!views.runKey(.frame_selection, .f));
}

fn expectEqualSlices(expected: []const usize, actual: []const usize) !void {
    try std.testing.expectEqualSlices(usize, expected, actual);
}

test "lane_views: Esc closes Play's list, then a lane's menu, then puts the grid back" {
    var bench = try Bench.init(&three);
    defer bench.deinit();
    bench.sync(0);
    const views = bench.views;
    views.toggleMaximise(1);
    views.menu_view = 1;
    views.play_menu_open = true;
    try expect(views.escape());
    try expect(!views.play_menu_open);
    try expect(views.menu_view != null);
    try expect(views.escape());
    try expectEqual(@as(?usize, null), views.menu_view);
    try expect(views.mode != .grid);
    try expect(views.escape());
    try expectEqual(lane_views.grid.Mode.grid, views.mode);
}

test "lane_views: the views' keys are free: each answers its row, none is a window chord, Ctrl+Tab stays Ctrl on a Mac" {
    try expectEqual(@as(?shortcuts.Action, .view_lane), shortcuts.lookup(.two, alt));
    try expectEqual(@as(?shortcuts.Action, .view_lane), shortcuts.lookup(.kp_4, alt));
    try expectEqual(@as(?shortcuts.Action, .view_main), shortcuts.lookup(.zero, alt));
    try expectEqual(@as(?shortcuts.Action, .view_next), shortcuts.lookup(.tab, control));
    try expectEqual(@as(?shortcuts.Action, .view_previous), shortcuts.lookup(.tab, control_shift));
    try expectEqual(@as(?shortcuts.Action, .view_maximise), shortcuts.lookup(.enter, ctrl));
    // None of them is bound anywhere else, in either scope.
    const Chord = struct { key: dvui.enums.Key, mod: dvui.enums.Mod };
    for ([_]Chord{ .{ .key = .zero, .mod = alt }, .{ .key = .two, .mod = alt }, .{ .key = .nine, .mod = alt }, .{ .key = .tab, .mod = control }, .{ .key = .tab, .mod = control_shift }, .{ .key = .enter, .mod = ctrl } }) |chord| {
        try expectEqual(@as(?shortcuts.Action, null), shortcuts.lookupWindow(chord.key, chord.mod));
    }
    try expect(shortcuts.keepsControl(.tab, false) == shortcuts.primary_is_command);
    // Plain Tab and Enter stay dvui's (focus, press).
    try expectEqual(@as(?shortcuts.Action, null), shortcuts.lookup(.tab, .none));
    try expectEqual(@as(?shortcuts.Action, null), shortcuts.lookup(.enter, .none));
}

// ─── The label ─────────────────────────────────────────────────────────────

test "lane_views: a label says the lane's state, its tool and its files; the chat's word wins over the worker's" {
    var bench = try Bench.init(&three);
    defer bench.deinit();
    bench.sync(0);
    const views = bench.views;
    var buffer: [160]u8 = undefined;
    try expectEqualStrings("set_component · 3 files", lane_views.doingText(&buffer, views.rowOf(1).?));
    try expectEqual(lane_views.grid.State.working, views.stateOf(views.rowOf(1).?));
    try expectEqual(lane_views.grid.State.idle, views.stateOf(views.rowOf(2).?));
    views.mark("fox-pack", .waiting);
    try expectEqual(lane_views.grid.State.waiting, views.stateOf(views.rowOf(3).?));
    // Its agent thinks between two calls: at work all the same.
    views.mark("fox-pack", .working);
    try expectEqual(lane_views.grid.State.working, views.stateOf(views.rowOf(3).?));
    views.mark("fox-pack", .none);
    try expectEqual(lane_views.grid.State.idle, views.stateOf(views.rowOf(3).?));
    bench.demo.rowNamed("fox-flee").?.worker = .crashed;
    bench.sync(0.1);
    try expectEqual(lane_views.grid.State.failed, views.stateOf(views.rowOf(2).?));
}

// ─── Play ──────────────────────────────────────────────────────────────────

test "lane_views: Play's pick follows the focus and opens that copy's folder, main included, trusted as the editor is" {
    var bench = try Bench.init(&three);
    defer bench.deinit();
    bench.demo.main_checkpoint_at = 1_000;
    bench.demo.rowNamed("fox-flee").?.checkpoint_at = 1_000 - 240;
    bench.sync(0);
    const views = bench.views;
    views.focusView(2);
    views.playPicked("/projects/fox", true);
    const folder = try std.fs.path.join(allocator, &.{ bench.folder, "fox-flee" });
    defer allocator.free(folder);
    try expectEqualStrings(folder, bench.recorder.last().?);
    try expect(bench.recorder.trusted[0]);
    views.focusView(0);
    views.playPicked("/projects/fox", false);
    try expectEqualStrings("/projects/fox", bench.recorder.last().?);
    try expect(!bench.recorder.trusted[1]);

    var buffer: [96]u8 = undefined;
    try expectEqualStrings("main · 1 min", views.pickText(&buffer, 0, 1_060));
    try expectEqualStrings("fox-flee · 5 min", views.pickText(&buffer, 2, 1_060));
    try expectEqualStrings("fox-ai", views.pickText(&buffer, 1, 1_060));
}

// ─── A view's own camera ───────────────────────────────────────────────────

test "lane_views: a lane view's camera is its own: a move sends its worker the pose, once" {
    var bench = try Bench.init(&three);
    defer bench.deinit();
    bench.sync(0);
    // A running worker is told the camera it starts from.
    try expect(bench.demo.camera_calls >= 3);
    const calls = bench.demo.camera_calls;
    bench.sync(0.01);
    try expectEqual(calls, bench.demo.camera_calls);
    const lane = &bench.views.lanes.items[1];
    lane.camera.orbit(40, 0, lane_views.pivotOf(&lane.camera));
    lane.camera_dirty = true;
    bench.sync(0.02);
    try expectEqual(calls + 1, bench.demo.camera_calls);
    try expectEqualStrings("fox-flee", bench.demo.last_camera_lane.slice());
    const pose = bench.demo.last_camera.?;
    try std.testing.expectEqualDeep(lane_views.poseOf(&lane.camera), pose);
    // The pan's scale: a pixel at the pivot, so a drag across the picture
    // moves the view by about the width it shows.
    const per_pixel = lane_views.worldPerPixel(&lane.camera, 360);
    try expect(per_pixel > 0.001 and per_pixel < 0.1);
}

// ─── Through the pane (a real dvui frame, headless GPU) ────────────────────

fn openAt(scale: f32) !Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(1400 * scale), @intFromFloat(860 * scale));
    harness.scale = scale;
    return harness;
}

/// The preview with pretend lanes (owned by the pane from here on).
fn withLanes(fixture: *Fixture, lanes: []const demo_mod.Lane, recorder: *Recorder) !*Demo {
    const parent = std.fs.path.dirname(fixture.root).?;
    const demo = try Demo.create(allocator, io, parent, lanes);
    errdefer demo.source().destroy();
    const rings = try std.fs.path.join(allocator, &.{ parent, "rings" });
    defer allocator.free(rings);
    fixture.preview.lane_views = try LaneViews.create(allocator, io, demo.source(), .{
        .ring_dir = rings,
        .rings_here = true,
        .pid = 7,
        .launcher = recorder.launcher(),
    });
    return demo;
}

fn tagged(fixture: *Fixture, name: []const u8) ?dvui.Rect.Physical {
    const found = fixture.harness.window().tags.get(name) orelse return null;
    if (!found.visible) return null;
    return found.rect;
}

fn clickTag(fixture: *Fixture, name: []const u8) !void {
    const rect = tagged(fixture, name) orelse return error.TagNotFound;
    const middle = rect.center();
    try fixture.harness.clickAt(fixture, middle.x, middle.y);
}

fn pressKey(fixture: *Fixture, code: dvui.enums.Key) !void {
    try fixture.harness.open();
    errdefer if (fixture.harness.encoder != null) fixture.harness.close() catch {};
    try fixture.harness.pressKey(code);
    fixture.draw();
    try fixture.harness.close();
    try fixture.settle(2);
}

test "lane_views: with lanes the pane is a grid: main first, a view per lane, each with its label and its worker's picture" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openAt(scale);
        defer harness.deinit();
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        var recorder: Recorder = .{};
        _ = try withLanes(&fixture, &three, &recorder);
        try fixture.settle(14);
        const grid_rect = tagged(&fixture, lane_views.grid_tag) orelse return error.NoGrid;
        for (0..4) |view| {
            const cell = tagged(&fixture, lane_views.cell_tags[view]) orelse return error.NoCell;
            try expect(grid_rect.contains(cell.center()));
            _ = tagged(&fixture, lane_views.label_tags[view]) orelse return error.NoLabel;
        }
        // 2 × 2: main top-left, fox-pack bottom-right.
        const main_cell = tagged(&fixture, lane_views.cell_tags[0]).?;
        const last_cell = tagged(&fixture, lane_views.cell_tags[3]).?;
        try expect(last_cell.x > main_cell.x + main_cell.w / 2);
        try expect(last_cell.y > main_cell.y + main_cell.h / 2);
        // The main picture is its cell's; each lane has its worker's frame.
        const main_picture = fixture.preview.content_rect.?;
        try expect(main_cell.contains(main_picture.center()));
        const views = fixture.preview.lane_views.?;
        for (views.lanes.items) |*lane| {
            try expect(lane.texture != null);
            const picture = lane.picture_rect.?;
            try expectEqual(@as(u32, @intFromFloat(@round(picture.w))), lane.feed.width);
        }
        // Main has no ⋯; a lane does.
        try expect(tagged(&fixture, lane_views.menu_tags[0]) == null);
        try expect(tagged(&fixture, lane_views.menu_tags[1]) != null);
        // Play's copy picker sits in the bar.
        try expect(tagged(&fixture, lane_views.play_pick_tag) != null);
    }
}

test "lane_views: a lane whose view changes size is drawn from a picture of the new size" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    _ = try withLanes(&fixture, &three, &recorder);
    try fixture.settle(14);
    const lane = &fixture.preview.lane_views.?.lanes.items[0];
    var last_width: u32 = 0;
    // The grid, then lane 1 with the whole pane, then the grid again.
    for ([_]dvui.enums.Key{ .unknown, .enter, .enter }) |key| {
        if (key == .enter) {
            const middle = lane.picture_rect.?.center();
            try fixture.pointAt(middle.x, middle.y);
            try fixture.chord(.one, alt);
            try fixture.chord(key, ctrl);
            // The new size holds, its worker makes the ring again, and a frame of it comes.
            try fixture.settle(20);
        }
        const texture = lane.texture orelse return error.NoPicture;
        const picture = lane.picture_rect.?;
        try expectEqual(@as(u32, @intFromFloat(@round(picture.w))), texture.width);
        try expectEqual(@as(u32, @intFromFloat(@round(picture.h))), texture.height);
        try expect(texture.width != last_width);
        last_width = texture.width;
    }
}

test "lane_views: with no lanes the pane is exactly the one picture" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    try expect(tagged(&fixture, lane_views.grid_tag) == null);
    try expect(tagged(&fixture, lane_views.play_pick_tag) == null);
    try expect(fixture.preview.lane_views == null);
}

test "lane_views: Alt+2 over the grid focuses lane 2, Ctrl+Tab the next, Ctrl+Enter maximises it, Esc puts the grid back" {
    var harness = try openAt(1.75);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    _ = try withLanes(&fixture, &three, &recorder);
    try fixture.settle(8);
    const views = fixture.preview.lane_views.?;
    const lane_cell = tagged(&fixture, lane_views.picture_tags[1]).?;
    try fixture.pointAt(lane_cell.center().x, lane_cell.center().y);
    try fixture.chord(.two, alt);
    try expectEqual(@as(usize, 2), views.focus);
    try fixture.chord(.tab, control);
    try expectEqual(@as(usize, 3), views.focus);
    try fixture.chord(.enter, ctrl);
    try expectEqual(lane_views.grid.Mode{ .maximised = 3 }, views.mode);
    try fixture.settle(2);
    try expect(tagged(&fixture, lane_views.cell_tags[0]) == null);
    try expect(fixture.preview.content_rect == null);
    try pressKey(&fixture, .escape);
    try expectEqual(lane_views.grid.Mode.grid, views.mode);
    try expect(tagged(&fixture, lane_views.cell_tags[0]) != null);

    // The main view maximised, the pointer over it: Esc still comes back.
    try fixture.chord(.zero, alt);
    try fixture.chord(.enter, ctrl);
    try expectEqual(lane_views.grid.Mode{ .maximised = 0 }, views.mode);
    const main_picture = fixture.preview.content_rect.?;
    try fixture.pointAt(main_picture.center().x, main_picture.center().y);
    try pressKey(&fixture, .escape);
    try expectEqual(lane_views.grid.Mode.grid, views.mode);
}

test "lane_views: a click focuses a view, a double click on its label maximises it, the icon puts the grid back" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    _ = try withLanes(&fixture, &three, &recorder);
    try fixture.settle(8);
    const views = fixture.preview.lane_views.?;
    try clickTag(&fixture, lane_views.picture_tags[3]);
    try expectEqual(@as(usize, 3), views.focus);
    const label = tagged(&fixture, lane_views.label_tags[2]).?;
    // Its name, left of the middle: not a chip.
    const x = label.x + label.w * 0.2;
    const y = label.y + label.h / 2;
    try fixture.harness.clickAt(&fixture, x, y);
    try expectEqual(@as(usize, 2), views.focus);
    try expectEqual(lane_views.grid.Mode.grid, views.mode);
    try fixture.harness.clickAt(&fixture, x, y);
    try expectEqual(lane_views.grid.Mode{ .maximised = 2 }, views.mode);
    try clickTag(&fixture, lane_views.maximise_tags[2]);
    try expectEqual(lane_views.grid.Mode.grid, views.mode);
}

test "lane_views: a drag in a lane's view orbits its own camera and tells its worker; the main camera does not move" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    const demo = try withLanes(&fixture, &three, &recorder);
    try fixture.settle(8);
    const main_before = fixture.preview.scene.editor_camera;
    const picture = tagged(&fixture, lane_views.picture_tags[2]).?;
    const calls = demo.camera_calls;
    const middle = picture.center();
    try fixture.harness.dragTo(&fixture, middle.x, middle.y, middle.x + 60, middle.y + 10, 4);
    try expect(demo.camera_calls > calls);
    try expectEqualStrings("fox-flee", demo.last_camera_lane.slice());
    const lane = &fixture.preview.lane_views.?.lanes.items[1];
    try std.testing.expectEqualDeep(lane_views.poseOf(&lane.camera), demo.last_camera.?);
    try std.testing.expectEqualDeep(main_before.pos, fixture.preview.scene.editor_camera.pos);
    // The wheel zooms it.
    const zoom_calls = demo.camera_calls;
    try fixture.pointAt(middle.x, middle.y);
    try fixture.harness.open();
    try fixture.harness.wheel(dvui.scroll_speed * 2);
    fixture.draw();
    try fixture.harness.close();
    try fixture.settle(2);
    try expect(demo.camera_calls > zoom_calls);
    try std.testing.expectEqualDeep(main_before.pos, fixture.preview.scene.editor_camera.pos);
}

test "lane_views: the ⋯ menu stops a lane's worker, compares it with main and removes it; a dead worker's view starts it again" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    const demo = try withLanes(&fixture, &three, &recorder);
    try fixture.settle(8);
    const views = fixture.preview.lane_views.?;

    try clickTag(&fixture, lane_views.menu_tags[1]);
    try expectEqual(@as(?usize, 1), views.menu_view);
    try expect(tagged(&fixture, lane_views.menu_merge_tag) != null);
    try clickTag(&fixture, lane_views.menu_stop_tag);
    try expectEqual(@as(?lane_views.source_mod.Action, .stop), demo.last_action);
    try expectEqualStrings("fox-ai", demo.last_action_lane.slice());
    try fixture.settle(3);
    // Stopped: its view says so and offers to start it again.
    try clickTag(&fixture, lane_views.start_tags[1]);
    try expectEqual(@as(?lane_views.source_mod.Action, .start), demo.last_action);
    try fixture.settle(3);
    try expect(tagged(&fixture, lane_views.start_tags[1]) == null);

    try clickTag(&fixture, lane_views.menu_tags[2]);
    try clickTag(&fixture, lane_views.menu_compare_tag);
    try expectEqual(lane_views.grid.Mode{ .compare = 2 }, views.mode);
    try fixture.settle(2);
    try expect(tagged(&fixture, lane_views.cell_tags[0]) != null);
    try expect(tagged(&fixture, lane_views.cell_tags[2]) != null);
    try expect(tagged(&fixture, lane_views.cell_tags[1]) == null);

    try clickTag(&fixture, lane_views.menu_tags[2]);
    try clickTag(&fixture, lane_views.menu_remove_tag);
    try expectEqual(@as(?lane_views.source_mod.Action, .remove), demo.last_action);
    try fixture.settle(3);
    try expectEqual(@as(usize, 3), views.viewCount());
    try expectEqual(lane_views.grid.Mode.grid, views.mode);
}

test "lane_views: the ⋯ menu's Ask about this copy hands the lane's name to the chat's composer, once" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    _ = try withLanes(&fixture, &three, &recorder);
    try fixture.settle(8);
    const views = fixture.preview.lane_views.?;
    try expectEqual(@as(?[]const u8, null), views.takeAskAbout());
    try clickTag(&fixture, lane_views.menu_tags[2]);
    try clickTag(&fixture, lane_views.menu_ask_tag);
    try expectEqual(@as(?usize, null), views.menu_view);
    try std.testing.expectEqualStrings("fox-flee", views.takeAskAbout().?);
    try expectEqual(@as(?[]const u8, null), views.takeAskAbout());
}

test "lane_views: Play while lanes exist opens the picked copy in its own window; the list picks main; the preview stays stopped" {
    var harness = try openAt(1.75);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    const demo = try withLanes(&fixture, &three, &recorder);
    try fixture.settle(8);
    const lane_cell = tagged(&fixture, lane_views.picture_tags[1]).?;
    try fixture.pointAt(lane_cell.center().x, lane_cell.center().y);
    try fixture.chord(.two, alt);
    try clickTag(&fixture, "preview-tool-play");
    const folder = try std.fs.path.join(allocator, &.{ demo.folders, "fox-flee" });
    defer allocator.free(folder);
    try expectEqualStrings(folder, recorder.last() orelse return error.NothingOpened);
    try expectEqual(@import("../ops/api.zig").PlayState.stopped, fixture.preview.scene.playState());

    try clickTag(&fixture, lane_views.play_pick_tag);
    try expect(fixture.preview.lane_views.?.play_menu_open);
    try clickTag(&fixture, lane_views.pick_tags[0]);
    try expectEqual(@as(usize, 0), fixture.preview.lane_views.?.play_pick);
    try fixture.chord(.p, ctrl);
    try expectEqualStrings(fixture.root, recorder.last().?);
    try expectEqual(@as(usize, 2), recorder.count);
    try expectEqual(@import("../ops/api.zig").PlayState.stopped, fixture.preview.scene.playState());
}

test "lane_views: a stale picture says how old it is" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    const demo = try withLanes(&fixture, &three, &recorder);
    try fixture.settle(8);
    try expect(tagged(&fixture, lane_views.age_tags[1]) == null);
    const old = picture_ring.now(io) -| 12 * std.time.ns_per_s;
    try expect(demo.publish("fox-ai", old));
    try fixture.settle(3);
    // At the bottom right: a game's own words are mostly at the top left.
    const age = (tagged(&fixture, lane_views.age_tags[1]) orelse return error.NoAge).center();
    const cell = (tagged(&fixture, lane_views.cell_tags[1]) orelse return error.NoCell).center();
    try expect(age.x > cell.x);
    try expect(age.y > cell.y);
}

test "lane_views: the grid with one, two and four lanes at 1.75 (pictures with ZIGAME_LANE_VIEWS_SHOTS=<folder>)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session = try sandboxSession(&tmp);
    defer session.deinit();
    var run = try ui_dump.Run.open(allocator, session, .views, 1.75, .rest);
    defer run.deinit();

    const folder: ?[]const u8 = if (std.c.getenv("ZIGAME_LANE_VIEWS_SHOTS")) |value| std.mem.span(value) else null;
    const wanted_columns = [_]usize{ 2, 2, 3 };
    const wanted_rows = [_]usize{ 1, 2, 2 };
    for ([_]usize{ 1, 2, 4 }, 0..) |count, index| {
        const preview = &run.scene.preview;
        if (preview.lane_views) |old| old.destroy(preview.renderer);
        preview.lane_views = null;
        preview.lane_views = try demo_mod.uiDumpViewsWith(allocator, session.io, session.project.root, demo_mod.picture_lanes[0..count]);
        try run.settle(ui_dump.Run.settle_frames);

        const views = preview.lane_views.?;
        try expectEqual(count + 1, views.viewCount());
        // Every view is drawn, and the grid is laid out.
        for (0..count + 1) |view| {
            const rect = run.harness.window().tags.get(lane_views.cell_tags[view]) orelse return error.TestUnexpectedResult;
            try expect(rect.rect.w > 100 and rect.rect.h > 50);
        }
        const first = run.harness.window().tags.get(lane_views.cell_tags[0]).?.rect;
        const second = run.harness.window().tags.get(lane_views.cell_tags[1]).?.rect;
        try expectEqual(first.y, second.y);
        try expect(second.x > first.x + first.w);
        var columns: usize = 0;
        var rows: usize = 0;
        for (0..count + 1) |view| {
            const rect = run.harness.window().tags.get(lane_views.cell_tags[view]).?.rect;
            if (rect.y == first.y) columns += 1;
            if (rect.x == first.x) rows += 1;
        }
        try expectEqual(wanted_columns[index], columns);
        try expectEqual(wanted_rows[index], rows);

        var image = try run.shot(allocator);
        defer image.deinit(allocator);
        try expect(image.width > 0 and image.height > 0);
        if (folder) |dir| {
            var name_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = try std.fmt.bufPrint(&name_buffer, "{s}/views-{d}-lanes@1.75.png", .{ dir, count });
            try ui_dump.writeShot(allocator, image, path);
            std.debug.print("wrote {s}\n", .{path});
        }
    }
}

test "lane_views: the ⋯ menu passes the lint at 1.0 and 1.75 (pictures with ZIGAME_LANE_VIEWS_SHOTS=<folder>)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session = try sandboxSession(&tmp);
    defer session.deinit();

    const folder: ?[]const u8 = if (std.c.getenv("ZIGAME_LANE_VIEWS_SHOTS")) |value| std.mem.span(value) else null;
    // The merge sheet it opens has its own (`merge_sheet_tests.zig`).
    const states = [_]struct { name: []const u8 }{
        .{ .name = "menu" },
    };
    for ([_]f32{ 1, 1.75 }) |scale| {
        var run = try ui_dump.Run.open(allocator, session, .views, scale, .rest);
        defer run.deinit();
        try run.settle(ui_dump.Run.settle_frames);
        const views = run.scene.preview.lane_views.?;
        for (states) |state| {
            views.menu_view = 1;
            try run.settle(4);
            try expect(run.harness.window().tags.get(lane_views.menu_merge_tag) != null);
            try expect(run.harness.window().tags.get(lane_views.menu_ask_tag) != null);

            var dump = try run.capture(allocator);
            defer dump.deinit();
            var findings = try dump.lint(allocator, .{});
            defer findings.deinit();
            if (findings.items.len > 0) {
                var report: std.Io.Writer.Allocating = .init(allocator);
                defer report.deinit();
                try ui_lint.writeReport(&findings, dump.frame, &report.writer);
                std.debug.print("{s} at {d}:\n{s}", .{ state.name, scale, report.written() });
            }
            try expectEqual(@as(usize, 0), findings.items.len);

            if (folder) |dir| {
                var image = try run.shot(allocator);
                defer image.deinit(allocator);
                var name_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const path = try std.fmt.bufPrint(&name_buffer, "{s}/views-{s}@{d:.2}.png", .{ dir, state.name, scale });
                try ui_dump.writeShot(allocator, image, path);
                std.debug.print("wrote {s}\n", .{path});
            }
        }
    }
}

/// The pointer at rest on the middle of `name`, long enough for a tooltip.
fn hoverTag(run: *ui_dump.Run, name: []const u8) !void {
    const middle = (run.harness.window().tags.get(name) orelse return error.TagNotFound).rect.center();
    try run.harness.open();
    errdefer if (run.harness.encoder != null) run.harness.close() catch {};
    try run.harness.moveTo(middle.x, middle.y);
    run.drawBody();
    try run.harness.close();
    try run.settle(30);
}

/// The widget that shows a label icon's tooltip, when one is up.
fn tooltipOf(frame: ui_lint.Frame) ?ui_lint.Widget {
    for (frame.widgets) |widget| {
        if (std.mem.startsWith(u8, widget.text, "Maximise (") or std.mem.eql(u8, widget.text, "Play, compare, stop, remove")) return widget;
    }
    return null;
}

test "lane_views: a label icon's tooltip opens under its own view's label, over no view's words or icons, and not over the open menu" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const session = try sandboxSession(&tmp);
    defer session.deinit();
    const folder: ?[]const u8 = if (std.c.getenv("ZIGAME_LANE_VIEWS_SHOTS")) |value| std.mem.span(value) else null;
    for ([_]f32{ 1, 1.75 }) |scale| {
        var run = try ui_dump.Run.open(allocator, session, .views, scale, .rest);
        defer run.deinit();
        var covered: usize = 0;
        for (0..4) |view| for ([_][]const u8{ lane_views.maximise_tags[view], lane_views.menu_tags[view] }) |icon| {
            // Main has no ⋯.
            if (run.harness.window().tags.get(icon) == null) continue;
            try hoverTag(&run, icon);
            var dump = try run.capture(allocator);
            defer dump.deinit();
            const tip = tooltipOf(dump.frame) orelse return error.NoTooltip;
            const cell = run.harness.window().tags.get(lane_views.cell_tags[view]).?.rect;
            if (tip.physical.x < cell.x or tip.physical.x + tip.physical.w > cell.x + cell.w + 0.5) {
                std.debug.print("{s} at {d}: \"{s}\" spans {d:.1}..{d:.1}, its view {d:.1}..{d:.1}\n", .{ icon, scale, tip.text, tip.physical.x, tip.physical.x + tip.physical.w, cell.x, cell.x + cell.w });
                covered += 1;
            }
            const label = run.harness.window().tags.get(lane_views.label_tags[view]).?.rect;
            if (tip.physical.y < label.y + label.h) {
                std.debug.print("{s} at {d}: its tooltip starts at {d:.1}, its label ends at {d:.1}\n", .{ icon, scale, tip.physical.y, label.y + label.h });
                covered += 1;
            }
            for (dump.frame.widgets, 0..) |widget, index| {
                const icon_button = std.mem.eql(u8, widget.src_file, "chip.zig") or std.mem.eql(u8, widget.src_file, "button.zig");
                if (widget.id == tip.id or index == tip.parent or (widget.text.len == 0 and !icon_button) or std.mem.eql(u8, widget.text, tip.text)) continue;
                const across = @min(tip.physical.x + tip.physical.w, widget.physical.x + widget.physical.w) - @max(tip.physical.x, widget.physical.x);
                const down = @min(tip.physical.y + tip.physical.h, widget.physical.y + widget.physical.h) - @max(tip.physical.y, widget.physical.y);
                if (across <= 0.5 or down <= 0.5) continue;
                std.debug.print("{s} at {d}: its tooltip covers {d:.1} x {d:.1} px of \"{s}\" ({s}:{d})\n", .{ icon, scale, across, down, widget.text, widget.src_file, widget.src_line });
                covered += 1;
            }
            if (folder) |dir| if (view == 1) {
                var image = try run.shot(allocator);
                defer image.deinit(allocator);
                var name_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const path = try std.fmt.bufPrint(&name_buffer, "{s}/views-tip-{s}@{d:.2}.png", .{ dir, icon, scale });
                try ui_dump.writeShot(allocator, image, path);
                std.debug.print("wrote {s}\n", .{path});
            };
        };
        try expectEqual(@as(usize, 0), covered);

        // Its menu open, the list says more than the tooltip does.
        run.scene.preview.lane_views.?.menu_view = 1;
        try hoverTag(&run, lane_views.menu_tags[1]);
        var dump = try run.capture(allocator);
        defer dump.deinit();
        try expect(tooltipOf(dump.frame) == null);
    }
}

/// Workers there are none of: what a session needs to be asked for its lanes.
const NoWorkers = struct {
    asked: u32 = 0,

    const vtable: api.LaneWorkers.VTable = .{ .start = start, .stop = stop, .status = status };

    fn start(_: *anyopaque, _: []const u8, _: []const u8, _: bool) error{ OutOfMemory, SpawnFailed }!void {}
    fn stop(_: *anyopaque, _: []const u8) bool {
        return false;
    }
    fn status(_: *anyopaque, _: std.mem.Allocator, _: []const u8) error{OutOfMemory}!api.LaneWorkerStatus {
        return .{};
    }
};

test "why a lane's action was refused is cut to the room for it, after a whole letter" {
    if (!test_project.hasGit()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try std.fs.path.join(allocator, &.{ buffer[0..try tmp.dir.realPath(io, &buffer)], "proj" });
    defer allocator.free(root);
    try test_project.createWithGit(root, "empty", "proj");
    const session = try Session.open(allocator, io, root);
    defer session.deinit();
    var none: NoWorkers = .{};
    session.lanes = .{ .workers = .{ .ctx = &none, .vtable = &NoWorkers.vtable } };
    const live = (try lane_views.source_mod.LiveSource.create(allocator, session)) orelse return error.NoSource;
    const source = live.source();
    defer source.destroy();

    var room: [400]u8 = undefined;
    const whole = "no lane 's\u{e9}a': there are no lanes yet (lane_new makes one)";
    // The answer it stood in is gone by the time it is read.
    for ([_][2]usize{ .{ room.len, whole.len }, .{ whole.len, whole.len }, .{ 12, 12 }, .{ 11, 10 } }) |length| {
        try expectEqualStrings(whole[0..length[1]], source.act("s\u{e9}a", .remove, room[0..length[0]]) orelse return error.NotRefused);
    }
}

test {
    _ = @import("lane_colour.zig");
}
