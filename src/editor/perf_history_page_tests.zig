//! **The performance panel's "10 min" page**: it says whether the game
//! stuttered, a row or a bar opens the frame it is about, and it measures
//! clean at 1.0 and 1.75.
//!
//! Driven through the whole shell with a real mouse, over a script that is
//! slow in one frame on the fixture's virtual clock (`perf_test_fixture.zig`).
const std = @import("std");
const perf_fixture = @import("perf_test_fixture.zig");
const perf_overlay = @import("perf_overlay.zig");
const history_page = @import("perf_history_page.zig");
const preview_pane = @import("preview_pane.zig");
const ui_dump = @import("ui_dump.zig");

const Fixture = perf_fixture.Fixture;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// About twenty milliseconds of Lua in the fortieth frame alone.
const once_source =
    \\local frame = 0
    \\function on_update(self, dt)
    \\  frame = frame + 1
    \\  if frame ~= 40 then return end
    \\  local total = 0
    \\  for step = 1, 200000 do total = total + step end
    \\end
    \\
;

fn openPage(scale: f32) !*Fixture {
    const fixture = Fixture.open(scale, false) catch |err| return if (err == error.NoGpu) error.SkipZigTest else err;
    errdefer fixture.deinit();
    const session = fixture.session;
    try session.project.writeFile("scripts/once.lua", once_source);
    try session.ops().setComponent(.{ .entity = fixture.tower, .component = "Script", .fields_json = "{\"path\":\"scripts/once.lua\"}" });
    try session.ops().setPerfSettings("{\"budget_ms\":5}");
    try session.keepFrames();
    try fixture.clickTag(preview_pane.Tool.perf.tagName().?);
    try fixture.clickTag(perf_overlay.Page.history.tagName());
    return fixture;
}

fn textOf(fixture: *Fixture, tag: []const u8) !?[]const u8 {
    var dump = try fixture.capture();
    defer dump.deinit();
    const widget = perf_fixture.tagged(&dump, tag) orelse return null;
    return try allocator.dupe(u8, widget.text);
}

fn expectStarts(fixture: *Fixture, tag: []const u8, start: []const u8) !void {
    const text = try textOf(fixture, tag) orelse return error.NotThere;
    defer allocator.free(text);
    if (std.mem.startsWith(u8, text, start)) return;
    std.debug.print("{s} says: {s}\n", .{ tag, text });
    return error.NotSaid;
}

test "the 10 min page says when the game stuttered, and a row opens the frame and closes it" {
    const fixture = try openPage(1);
    defer fixture.deinit();
    const page = &fixture.run.scene.preview.perf_overlay.history;
    try expectStarts(fixture, history_page.verdict_tag, "Press Play: the last ten minutes are kept");
    try fixture.clickTag(preview_pane.Tool.play.tagName().?);
    try fixture.play(20);
    try expectStarts(fixture, history_page.verdict_tag, "Smooth: no frame in the last ");
    try expectEqual(null, try textOf(fixture, history_page.rowTag(0)));
    try fixture.play(30);
    try expectStarts(fixture, history_page.verdict_tag, "It stuttered once in the last ");
    try expectEqual(null, page.opened);

    try fixture.clickTag(history_page.rowTag(0));
    try expectEqual(@as(?u64, 39), page.opened);
    try expectStarts(fixture, history_page.opened_tag, "Frame 39, just now, took 20");
    // Stopped, it is still there: that is when a person looks.
    try fixture.clickTag(preview_pane.Tool.stop.tagName().?);
    try expectStarts(fixture, history_page.opened_tag, "Frame 39, just now, took 20");
    try fixture.clickTag(history_page.rowTag(0));
    try expectEqual(null, page.opened);

    // Had other programs been why, it would be no stutter of the game's.
    const hitch = &fixture.session.frame_history.?.hitches[0];
    hitch.held_up = true;
    hitch.others_ms = 18;
    try expectStarts(fixture, history_page.verdict_tag, "Smooth, but for what else this computer does: that held it up once in the last ");
}

test "a row says how long ago its frame was" {
    const fixture = try openPage(1);
    defer fixture.deinit();
    fixture.clock.between_ns = std.time.ns_per_s / 60;
    try fixture.clickTag(preview_pane.Tool.play.tagName().?);
    try fixture.play(50);
    try expectStarts(fixture, history_page.whenTag(0), "just now");
    try fixture.play(120);
    try expectStarts(fixture, history_page.whenTag(0), "2 s ago");
}

/// Two milliseconds of Lua in every step.
const steady_source =
    \\function on_update(self, dt)
    \\  local total = 0
    \\  for step = 1, 20000 do total = total + step end
    \\end
    \\
;

/// The Lua a frame ran, a hundred and eighty milliseconds for each picture of
/// the preview, and fifty for a level that was loaded.
const SlowPictures = struct {
    lua: *perf_fixture.LuaClock,
    passed_ns: i96 = 0,
    in_picture: bool = false,
    frame: u64 = 0,

    fn read(ctx: *anyopaque) i96 {
        const self: *SlowPictures = @ptrCast(@alignCast(ctx));
        const session = self.lua.session;
        const in_picture = session.frame_history.?.picture_began != null;
        if (in_picture and !self.in_picture) self.passed_ns += 180 * std.time.ns_per_ms;
        self.in_picture = in_picture;
        if (session.frame < self.frame) self.passed_ns += 50 * std.time.ns_per_ms;
        self.frame = session.frame;
        return perf_fixture.LuaClock.read(self.lua) + self.passed_ns;
    }
};

test "a frame of the editor is a picture with the steps it owes: at ten pictures a second nothing stands out" {
    const fixture = try openPage(1);
    defer fixture.deinit();
    const session = fixture.session;
    session.setRenderer(fixture.run.scene.preview.scene.sessionRenderer());
    fixture.run.scene.live_preview = true;
    var clock: SlowPictures = .{ .lua = fixture.clock };
    session.setPerfClock(.{ .virtual = .{ .ctx = &clock, .read = SlowPictures.read } });
    try session.project.writeFile("scripts/once.lua", steady_source);
    // Between two frames, as a press does in the window.
    try session.ops().setPlayState(.playing);
    fixture.run.scene.frame_seconds = 0.1;
    try fixture.window(20);

    const newest = session.perf.latest().?;
    try expectEqual(6, newest.steps);
    const history = session.frame_history.?;
    try std.testing.expectApproxEqAbs(180 + 6 * 2, history.at(history.total - 1).?.ms(), 1);
    // They all take that long, from the first after Play on.
    try expectEqual(1, history.hitch_total);
    try expect(history.hitches[0].atStart());
    // Nor is that smooth.
    try expectStarts(fixture, history_page.verdict_tag, "Slow in every frame: 19");
    const verdict = (try textOf(fixture, history_page.verdict_tag)).?;
    defer allocator.free(verdict);
    try expect(std.mem.endsWith(u8, verdict, "and 200 pictures a second leave 5.0 ms. But for the first after Play, none in the last 4 seconds stood out by much."));
}

test "a level that a frame of the editor loads is a part of that frame" {
    const fixture = try openPage(1);
    defer fixture.deinit();
    const session = fixture.session;
    var clock: SlowPictures = .{ .lua = fixture.clock };
    session.setPerfClock(.{ .virtual = .{ .ctx = &clock, .read = SlowPictures.read } });
    try session.ops().saveScene("scenes/next.json");
    try session.project.writeFile("scripts/once.lua", "function on_update(self, dt) self.t = (self.t or 0) + 1 if self.t == 60 then zigame.scene.load(\"scenes/next.json\") end end\n");
    try fixture.clickTag(preview_pane.Tool.play.tagName().?);
    try fixture.window(70);
    // The editor stops the game there, and what it has played stays to be read.
    try expectEqual(.stopped, session.play_state);
    const loaded = session.frame_history.?.hitchBack(0) orelse return error.NothingStoodOut;
    try expectEqual(59, loaded.number);
    try std.testing.expectApproxEqAbs(50, loaded.ms, 1);
    try expectStarts(fixture, history_page.causeTag(0), "scenes/next.json was loaded");
    // The next game begins with nothing measured.
    try expectEqual(null, session.perf.latest());
}

test "the budget's words over the graph stand clear of the newest bars" {
    const fixture = try openPage(1);
    defer fixture.deinit();
    try fixture.clickTag(preview_pane.Tool.play.tagName().?);
    try fixture.play(50);
    var dump = try fixture.capture();
    defer dump.deinit();
    const graph = perf_fixture.tagged(&dump, history_page.graph_tag) orelse return error.NoGraph;
    const budget = perf_fixture.tagged(&dump, history_page.budget_tag) orelse return error.NoBudget;
    // The bars come in at the right. When they are ten minutes' and fill the
    // graph, the words have their own ground.
    try expect(budget.border.x + budget.border.w < graph.border.x + graph.border.w / 2);
    try expect(budget.background);
}

test "a press on the graph opens the slowest frame near it" {
    const fixture = try openPage(1);
    defer fixture.deinit();
    const page = &fixture.run.scene.preview.perf_overlay.history;
    try fixture.clickTag(preview_pane.Tool.play.tagName().?);
    // Three bars: the slow frame is in the oldest.
    try fixture.play(250);
    var dump = try fixture.capture();
    const graph = (perf_fixture.tagged(&dump, history_page.graph_tag) orelse return error.NoGraph).border;
    dump.deinit();
    const harness = fixture.harness();
    const bar = graph.w / 30;
    // Where no bar is; on the middle bar, beside the slow one; and on the slow
    // one itself, which was open and closes.
    const presses = [_]f32{ graph.x + 5, graph.x + graph.w - 2 * bar + 2, graph.x + graph.w - 2.5 * bar };
    for (presses, [_]?u64{ null, 39, null }) |x, place| {
        try harness.open();
        try harness.moveTo(x, graph.y + graph.h / 2);
        try harness.press();
        fixture.draw();
        try harness.close();
        try harness.open();
        try harness.release();
        fixture.draw();
        try harness.close();
        try expectEqual(place, page.opened);
    }
}

/// What is measured with a frame open.
const opened_look: perf_fixture.PageLook = .{
    .at_edge = &.{ history_page.verdict_tag, history_page.opened_tag },
    .paragraphs = &.{ history_page.verdict_tag, history_page.opened_tag },
};

/// The Lua a frame ran, and a little more each time somebody asks: every part
/// of the engine takes some of a frame, as it does on a real clock.
const EveryPart = struct {
    lua: *perf_fixture.LuaClock,
    asked: i96 = 0,

    fn read(ctx: *anyopaque) i96 {
        const self: *EveryPart = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        return perf_fixture.LuaClock.read(self.lua) + self.asked * 20 * std.time.ns_per_us;
    }
};

/// Every fortieth frame takes long, the later the longer.
const often_source =
    \\local frame = 0
    \\function on_update(self, dt)
    \\  frame = frame + 1
    \\  if frame % 40 ~= 0 then return end
    \\  local total = 0
    \\  for step = 1, 100000 + frame * 300 do total = total + step end
    \\end
    \\
;

/// Eight frames that took long: other programs were behind seven of them, and
/// the shortest is the game's own.
fn openBusy(scale: f32, clock: *EveryPart) !*Fixture {
    const fixture = try openPage(scale);
    errdefer fixture.deinit();
    clock.* = .{ .lua = fixture.clock };
    fixture.session.setPerfClock(.{ .virtual = .{ .ctx = clock, .read = EveryPart.read } });
    try fixture.session.project.writeFile("scripts/once.lua", often_source);
    try fixture.clickTag(preview_pane.Tool.play.tagName().?);
    try fixture.play(330);
    try fixture.clickTag(preview_pane.Tool.pause.tagName().?);
    const hitches = fixture.session.frame_history.?.hitches[0..@intCast(fixture.session.frame_history.?.hitch_total)];
    try expectEqual(8, hitches.len);
    for (hitches[1..]) |*hitch| {
        hitch.held_up = true;
        hitch.others_ms = hitch.ms - 1.2;
    }
    return fixture;
}

fn rowsShown(dump: *const ui_dump.Dump) usize {
    for (0..history_page.most_rows) |index| if (perf_fixture.tagged(dump, history_page.rowTag(index)) == null) return index;
    return history_page.most_rows;
}

test "the rows of the 10 min page are whole, with a frame open and without" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var clock: EveryPart = undefined;
        const fixture = try openBusy(scale, &clock);
        defer fixture.deinit();
        const page = &fixture.run.scene.preview.perf_overlay.history;
        // The first and the last row, each opened and closed again.
        for ([_]usize{ 0, history_page.most_rows - 1 }) |index| {
            var row = index;
            for ([_]bool{ true, false }) |open| {
                try fixture.clickTag(history_page.rowTag(row));
                try expectEqual(open, page.opened != null);
                try fixture.hoverPicture();
                try fixture.settle(8);
                var dump = try fixture.capture();
                defer dump.deinit();
                errdefer std.debug.print("row {d}, open: {}\n", .{ index, open });
                try perf_fixture.expectPageLook(&dump, scale, if (open) opened_look else .{
                    .at_edge = &.{history_page.verdict_tag},
                    .paragraphs = &.{history_page.verdict_tag},
                });
                // With a frame open fewer fit, and its row is one of them.
                row = @min(index, rowsShown(&dump) - 1);
            }
        }
    }
}

test "a row of the 10 min page says which script it was, however long its path is" {
    for ([_]f32{ 1, 1.75, 2 }) |scale| {
        for ([_][]const u8{ perf_fixture.long_path, perf_fixture.wide_path }) |path| {
            const fixture = try openPage(scale);
            defer fixture.deinit();
            try fixture.session.project.writeFile(path, once_source);
            const json = try std.fmt.allocPrint(allocator, "{{\"path\":\"{s}\"}}", .{path});
            defer allocator.free(json);
            try fixture.session.ops().setComponent(.{ .entity = fixture.tower, .component = "Script", .fields_json = json });
            try fixture.clickTag(preview_pane.Tool.play.tagName().?);
            try fixture.play(50);
            try fixture.hoverPicture();
            try fixture.settle(8);
            var dump = try fixture.capture();
            defer dump.deinit();
            try perf_fixture.expectSaysWhichFile(&dump, history_page.causeTag(0), path, " on Tower");
            try perf_fixture.expectPageLook(&dump, scale, .{ .at_edge = &.{history_page.verdict_tag}, .paragraphs = &.{history_page.verdict_tag} });
        }
    }
}

test "a closed row says in two words what held its frame up, the open one all of it, and the others are counted" {
    var clock: EveryPart = undefined;
    const fixture = try openBusy(1, &clock);
    defer fixture.deinit();
    for ([_]bool{ false, true }) |open| {
        if (open) try fixture.clickTag(history_page.rowTag(1));
        try fixture.settle(8);
        var dump = try fixture.capture();
        defer dump.deinit();
        const shown = rowsShown(&dump);
        for (0..shown) |index| {
            const row = perf_fixture.tagged(&dump, history_page.causeTag(index)) orelse return error.NoCause;
            if (open and index == 1) {
                try expect(std.mem.startsWith(u8, row.text, "other programs had the processor for "));
                try expect(std.mem.endsWith(u8, row.text, " ms of it"));
            } else if (index != 0) try expectEqualStrings("other programs", row.text);
        }
        try expect(shown > 1);
        var buffer: [32]u8 = undefined;
        const more = perf_fixture.tagged(&dump, history_page.more_tag) orelse return error.NotCounted;
        try expectEqualStrings(try std.fmt.bufPrint(&buffer, "and {d} more", .{8 - shown}), more.text);
    }
}

test "as many rows as fit, with the line that counts the others where they do not all" {
    const rowsIn = history_page.rowsIn;
    try expectEqual(3, rowsIn(3 * 28, 3, 28, 20));
    // Two and the line, for the third would be cut.
    try expectEqual(2, rowsIn(3 * 28 - 1, 3, 28, 20));
    try expectEqual(history_page.most_rows, rowsIn(1000, 40, 28, 20));
    try expectEqual(5, rowsIn(5 * 28 + 20, 40, 28, 20));
    try expectEqual(4, rowsIn(5 * 28 + 19, 40, 28, 20));
    // Something is always there to press.
    try expectEqual(1, rowsIn(0, 40, 28, 20));
}

test "the 10 min page measures clean at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        const fixture = try openPage(scale);
        defer fixture.deinit();
        try fixture.clickTag(preview_pane.Tool.play.tagName().?);
        try fixture.play(50);
        try fixture.clickTag(history_page.rowTag(0));
        try fixture.clickTag(preview_pane.Tool.pause.tagName().?);
        // Off the button, so no tooltip is up in the frame that is measured.
        try fixture.hoverPicture();
        // A cause longer than its row, and one that leaves room.
        const hitch = &fixture.session.frame_history.?.hitches[0];
        for ([_]@TypeOf(hitch.script_path){ .of("scripts/enemies/behaviour_of_the_guard.lua"), .{} }) |path| {
            hitch.script_path = path;
            // Nobody pressed anything: the panel would wait to get shorter.
            fixture.run.scene.preview.perf_overlay.fit.followAtOnce();
            try fixture.settle(8);
            var dump = try fixture.capture();
            defer dump.deinit();
            try perf_fixture.expectPageLook(&dump, scale, opened_look);
        }
    }
}
