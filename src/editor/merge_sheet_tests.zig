//! The merge sheet and its conflict page through the pane, over pretend lanes
//! (`lane_views_demo.zig` answering as `merge_sheet_demo.zig`): opened from a
//! view's `⋯` and the tool bar, its plan, parts and choices, the request
//! Merge sends, what the strip and the view say while it merges, the lint
//! and the pictures.
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const window_keys_tests = @import("window_keys_tests.zig");
const lane_views = @import("lane_views.zig");
const demo_mod = @import("lane_views_demo.zig");
const merge_sheet = @import("merge_sheet.zig");
const preview_status = @import("preview_status.zig");
const preview_pane = @import("preview_pane.zig");
const layout = @import("layout.zig");
const fixtures = @import("input_sheet_tests.zig");
const merge_background = @import("../ops/merge_background.zig");

const Demo = demo_mod.Demo;
const Recorder = lane_views.play.Recorder;
const Fixture = window_keys_tests.Fixture;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const three = [_]demo_mod.Lane{
    .{ .name = "fox-ai", .last_tool = "set_component", .last_call_age = 2, .changed = 3 },
    .{ .name = "fox-flee", .last_tool = "run_tests", .last_call_age = 40, .changed = 4 },
    .{ .name = "fox-pack", .last_tool = "edit_script", .last_call_age = 15, .changed = 1 },
};

fn openAt(scale: f32) !Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(1400 * scale), @intFromFloat(860 * scale));
    harness.scale = scale;
    // Its picture's fades land at the same frame on any machine.
    harness.fixed_clock = true;
    return harness;
}

/// The preview with pretend lanes (owned by the pane from here on).
fn withLanes(fixture: *Fixture, recorder: *Recorder) !*Demo {
    const parent = std.fs.path.dirname(fixture.root).?;
    const demo = try Demo.create(allocator, io, parent, &three);
    errdefer demo.source().destroy();
    const rings = try std.fs.path.join(allocator, &.{ parent, "rings" });
    defer allocator.free(rings);
    fixture.preview.lane_views = try lane_views.LaneViews.create(allocator, io, demo.source(), .{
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

fn notice(fixture: *Fixture) []const u8 {
    return fixture.preview.notice[0..fixture.preview.notice_len];
}

fn sheetOf(fixture: *Fixture) *merge_sheet.MergeSheet {
    return &fixture.preview.merge_sheet;
}

fn call(demo: *Demo, index: usize) []const u8 {
    return demo.merge_calls[index].what.slice();
}

test "merge sheet: ⋯ Merge into main… asks for the plan with a spinner, lists each file and each scene entity ticked, and Merge takes the whole lane" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    const demo = try withLanes(&fixture, &recorder);
    try fixture.settle(8);
    const sheet = sheetOf(&fixture);

    // The plan is not back yet: the sheet says it is reading.
    demo.merge_hold = true;
    try clickTag(&fixture, lane_views.menu_tags[2]);
    try clickTag(&fixture, lane_views.menu_merge_tag);
    try fixture.settle(2);
    try expectEqual(merge_sheet.Page.planning, sheet.page);
    try expect(tagged(&fixture, merge_sheet.planning_tag) != null);
    try expectEqual(@as(usize, 1), demo.merge_count);
    try expectEqualStrings("fox-flee", demo.merge_calls[0].name.slice());
    try expectEqualStrings("plan", call(demo, 0));

    demo.merge_hold = false;
    try fixture.settle(3);
    try expectEqual(merge_sheet.Page.parts, sheet.page);
    // The scene, its three entities, the script, the picture: all ticked.
    try expectEqual(@as(usize, 6), sheet.rows.items.len);
    for (sheet.rows.items, 0..) |row, index| {
        try expect(row.take);
        try expect(tagged(&fixture, merge_sheet.row_tags[index]) != null);
    }
    try expectEqual(@as(?u32, 7), sheet.rows.items[2].entity);
    try expectEqualStrings("Den", sheet.rows.items[2].name);
    try expect(tagged(&fixture, merge_sheet.next_tag) == null);

    try clickTag(&fixture, merge_sheet.go_tag);
    try expectEqual(@as(usize, 2), demo.merge_count);
    try expectEqualStrings("merge", call(demo, 1));
    try expect(!sheet.isOpen());
    try fixture.settle(3);
    try expectEqualStrings("Merged fox-flee into main: merge: fox-flee: the fox flees the pack", notice(&fixture));
}

test "merge sheet: unticking takes parts: a file's box sets its entities', the ticked files go whole and a scene's ticked entities by id" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    const demo = try withLanes(&fixture, &recorder);
    try fixture.settle(8);
    const sheet = sheetOf(&fixture);
    fixture.preview.openMergeSheet("fox-flee");
    try fixture.settle(4);
    try expectEqual(merge_sheet.Page.parts, sheet.page);

    // The scene's box: its entities follow it, off and on.
    try clickTag(&fixture, merge_sheet.row_tags[0]);
    for (sheet.rows.items[0..4]) |row| try expect(!row.take);
    try clickTag(&fixture, merge_sheet.row_tags[0]);
    for (sheet.rows.items[0..4]) |row| try expect(row.take);
    // One entity off (Den), the picture off.
    try clickTag(&fixture, merge_sheet.row_tags[2]);
    try clickTag(&fixture, merge_sheet.row_tags[5]);
    try expect(sheet.rows.items[0].take);
    try expect(!sheet.rows.items[2].take);

    try clickTag(&fixture, merge_sheet.go_tag);
    try expectEqualStrings("merge files=scripts/fox.lua entities=scenes/main.json#2,scenes/main.json#9", call(demo, 1));
    try fixture.settle(3);
    try expectEqualStrings("Merged fox-flee into main: merge: fox-flee: the fox flees the pack", notice(&fixture));
}

test "merge sheet: with conflicts, Settle… opens the conflict page: both values side by side, a choice each or all of one side, then Merge sends the choices" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    const demo = try withLanes(&fixture, &recorder);
    try fixture.settle(8);
    const sheet = sheetOf(&fixture);
    demo.merge_conflicts = 2;
    fixture.preview.openMergeSheet("fox-flee");
    try fixture.settle(4);

    // The picture merges; the scene and the script wait on their conflicts.
    try expectEqual(@as(usize, 3), sheet.rows.items.len);
    try expectEqual(@as(usize, 2), sheet.openConflicts());
    try expect(tagged(&fixture, merge_sheet.go_tag) == null);
    try clickTag(&fixture, merge_sheet.next_tag);
    try fixture.settle(2);
    try expectEqual(merge_sheet.Page.conflicts, sheet.page);
    for (0..2) |index| {
        try expect(tagged(&fixture, merge_sheet.lane_tags[index]) != null);
        try expect(tagged(&fixture, merge_sheet.main_tags[index]) != null);
    }
    // Side by side: this copy's value left of main's, on one line.
    const lane_side = tagged(&fixture, merge_sheet.lane_tags[0]).?;
    const main_side = tagged(&fixture, merge_sheet.main_tags[0]).?;
    try expect(lane_side.x + lane_side.w <= main_side.x);
    try expectEqual(lane_side.y, main_side.y);

    // Merge waits for a choice on each.
    try clickTag(&fixture, merge_sheet.go_tag);
    try expectEqual(@as(usize, 1), demo.merge_count);
    try clickTag(&fixture, merge_sheet.all_lane_tag);
    try expectEqual(@as(usize, 0), sheet.openConflicts());
    try clickTag(&fixture, merge_sheet.main_tags[1]);
    try expectEqual(@as(?@import("../ops/api.zig").MergeSide, .main), sheet.choices.items[1]);
    try clickTag(&fixture, merge_sheet.go_tag);
    try expectEqual(@as(usize, 2), demo.merge_count);
    try expectEqualStrings("merge choices=scenes/main.json#2.Transform.position:lane,scripts/fox.lua:main", call(demo, 1));
    try fixture.settle(3);
    try expectEqualStrings("Merged fox-flee into main: merge: fox-flee: the fox flees the pack", notice(&fixture));
}

test "merge sheet: a merge that meets a new conflict reopens on the conflict page with the same parts; a refusal is a notice" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    const demo = try withLanes(&fixture, &recorder);
    try fixture.settle(8);
    const sheet = sheetOf(&fixture);
    fixture.preview.openMergeSheet("fox-flee");
    try fixture.settle(4);
    try clickTag(&fixture, merge_sheet.row_tags[5]);
    // Main moves meanwhile: the merge meets a conflict and writes nothing.
    demo.merge_conflicts = 1;
    demo.merge_hold = true;
    try clickTag(&fixture, merge_sheet.go_tag);
    try expectEqualStrings("merge files=scenes/main.json,scripts/fox.lua", call(demo, 1));
    // Another sheet opening meanwhile closes this one's leftovers, not the
    // parts the merge was sent with.
    fixture.preview.closeSheets();
    try expect(!sheet.isOpen());
    demo.merge_hold = false;
    try fixture.settle(3);
    try expectEqual(merge_sheet.Page.conflicts, sheet.page);
    try expectEqualStrings("Main changed meanwhile: 1 conflict to settle before fox-flee merges", notice(&fixture));
    try expect(tagged(&fixture, merge_sheet.back_tag) == null);
    try clickTag(&fixture, merge_sheet.lane_tags[0]);
    try clickTag(&fixture, merge_sheet.go_tag);
    try expectEqualStrings("merge files=scenes/main.json,scripts/fox.lua choices=scenes/main.json#2.Transform.position:lane", call(demo, 2));
    try fixture.settle(3);
    try expect(!sheet.isOpen());
    try expectEqualStrings("Merged fox-flee into main: merge: fox-flee: the fox flees the pack", notice(&fixture));

    demo.refuse = "the game is playing: stop it first";
    fixture.preview.openMergeSheet("fox-ai");
    try fixture.settle(4);
    try expect(!sheet.isOpen());
    try expectEqualStrings("the game is playing: stop it first", notice(&fixture));
}

test "merge sheet: the tool bar's Merge chip opens it on the copy Play's list picked; Esc and Cancel close it" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    const demo = try withLanes(&fixture, &recorder);
    try fixture.settle(8);
    const sheet = sheetOf(&fixture);
    fixture.preview.lane_views.?.play_pick = 3;
    try fixture.settle(2);
    try clickTag(&fixture, "preview-tool-merge");
    try fixture.settle(3);
    try expectEqualStrings("fox-pack", demo.merge_calls[0].name.slice());
    try expectEqual(merge_sheet.Page.parts, sheet.page);
    try fixture.chord(.escape, .none);
    try expect(!sheet.isOpen());
    // Esc was the sheet's: the grid is still a grid.
    try expectEqual(lane_views.grid.Mode.grid, fixture.preview.lane_views.?.mode);

    try clickTag(&fixture, "preview-tool-merge");
    try fixture.settle(3);
    try clickTag(&fixture, merge_sheet.cancel_tag);
    try expect(!sheet.isOpen());
    try expectEqual(@as(usize, 2), demo.merge_count);
}

/// The height the widget tagged `name` asked for, in logical pixels.
fn askedBy(fixture: *Fixture, name: []const u8) ?f32 {
    const window = fixture.harness.window();
    const found = window.tags.get(name) orelse return null;
    const size = window.min_sizes.get(found.id) orelse return null;
    return size.h;
}

/// What the sheet needs to show all of its page, in logical pixels.
fn neededBySheet(fixture: *Fixture) !f32 {
    const list = askedBy(fixture, merge_sheet.list_tag) orelse 0;
    return (askedBy(fixture, merge_sheet.sheet_tag) orelse return error.NoSheet) + @max(0, list - layout.list_viewport);
}

/// The sheet is as tall as its page; answers where it is.
fn fittedSheet(fixture: *Fixture, scale: f32, page: []const u8) !dvui.Rect.Physical {
    const panel = tagged(fixture, merge_sheet.sheet_tag) orelse return error.NoSheet;
    const needed = try neededBySheet(fixture);
    if (@abs(panel.h / scale - needed) <= 1) return panel;
    std.debug.print("{s} at {d}: the sheet is {d:.0} px tall for {d:.0} px of page\n", .{ page, scale, panel.h / scale, needed });
    return error.NotAsTallAsItsPage;
}

test "merge sheet: it is as tall as each of its pages and grows under its title; in a low window the list scrolls and the buttons stay" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openAt(scale);
        defer harness.deinit();
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        var recorder: Recorder = .{};
        const demo = try withLanes(&fixture, &recorder);
        try fixture.settle(8);

        demo.merge_hold = true;
        demo.merge_conflicts = 2;
        fixture.preview.openMergeSheet("fox-flee");
        try fixture.settle(24);
        try expectEqual(merge_sheet.Page.planning, sheetOf(&fixture).page);
        const reading = try fittedSheet(&fixture, scale, "reading");
        demo.merge_hold = false;
        try fixture.settle(4);
        try expectEqual(merge_sheet.Page.parts, sheetOf(&fixture).page);
        const parts = try fittedSheet(&fixture, scale, "parts");
        try expect(parts.h > reading.h and parts.y == reading.y);
        try clickTag(&fixture, merge_sheet.next_tag);
        try fixture.settle(4);
        try expectEqual(merge_sheet.Page.conflicts, sheetOf(&fixture).page);
        _ = try fittedSheet(&fixture, scale, "conflicts");

        // The window shrinks under it: its list has less room than it asks for.
        harness.height = @intFromFloat(400 * scale);
        try fixture.settle(4);
        const low = tagged(&fixture, merge_sheet.sheet_tag) orelse return error.NoSheet;
        const button = tagged(&fixture, merge_sheet.go_tag) orelse return error.NoButton;
        try expect(low.h / scale < try neededBySheet(&fixture));
        try expect(button.h + 1 >= layout.control_height * scale);
        try expect(button.y + button.h <= low.y + low.h);
        try expect(low.y + low.h <= @as(f32, @floatFromInt(harness.height)));
    }
}

/// The status strip's `logs` toggle: there, whole, and inside the window.
fn expectStripWhole(fixture: *Fixture, scale: f32) !void {
    const logs = tagged(fixture, preview_pane.logs_toggle_tag) orelse return error.StripGone;
    const bottom: f32 = @floatFromInt(fixture.harness.height);
    if (logs.h < layout.control_height * scale / 2 or logs.y + logs.h > bottom) {
        std.debug.print("the strip's logs toggle at y={d} h={d} in a window {d} high (scale {d})\n", .{ logs.y, logs.h, bottom, scale });
        return error.StripPushedOut;
    }
}

test "lane views: with lanes from the first frame, and after the window shrinks, the grid leaves the status strip its row" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openAt(scale);
        defer harness.deinit();
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        var recorder: Recorder = .{};
        _ = try withLanes(&fixture, &recorder);
        try fixture.settle(8);
        try expectStripWhole(&fixture, scale);
        // The window shrinks under the grid.
        harness.height = @intFromFloat(640 * scale);
        try fixture.settle(4);
        try expectStripWhole(&fixture, scale);
    }
}

test "merge sheet: while a lane merges, the status strip says which with a spinner, its view wears a pill and its ⋯ row says so" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    const demo = try withLanes(&fixture, &recorder);
    try fixture.settle(8);

    try expect(tagged(&fixture, preview_status.merging_tag) == null);
    try expect(tagged(&fixture, lane_views.merging_tags[2]) == null);
    // The view and the menu read the source: a merge of fox-flee held.
    fixture.preview.openMergeSheet("fox-flee");
    try fixture.settle(4);
    demo.merge_hold = true;
    try clickTag(&fixture, merge_sheet.go_tag);
    try fixture.settle(3);
    try expect(tagged(&fixture, lane_views.merging_tags[2]) != null);
    try expect(tagged(&fixture, lane_views.merging_tags[1]) == null);
    try clickTag(&fixture, lane_views.menu_tags[2]);
    try clickTag(&fixture, lane_views.menu_merge_tag);
    try expect(fixture.preview.lane_views.?.takeMergeAsk() == null);
    try expect(!sheetOf(&fixture).isOpen());
    demo.merge_hold = false;
    try fixture.settle(3);
    try expect(tagged(&fixture, lane_views.merging_tags[2]) == null);

    // The strip reads the session's merge job: one running, as the editor's
    // thread leaves it while git writes.
    const session = fixture.session;
    const work = try merge_background.Work.create(session, .{ .name = "fox-flee" });
    session.merges.running = .{ .caller = .person, .work = work };
    try fixture.settle(3);
    const shown = tagged(&fixture, preview_status.merging_tag);
    session.merges.running = null;
    work.destroy();
    try expect(shown != null);
    try fixture.settle(2);
    try expect(tagged(&fixture, preview_status.merging_tag) == null);
}

test "merge sheet: its parts page and its conflict page pass the lint at 1.0 and 1.75; their pictures at 1.75 are this machine's fixtures" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openAt(scale);
        defer harness.deinit();
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        var recorder: Recorder = .{};
        const demo = try withLanes(&fixture, &recorder);
        try fixture.settle(8);

        fixture.preview.openMergeSheet("fox-flee");
        try fixture.settle(6);
        try expectEqual(merge_sheet.Page.parts, sheetOf(&fixture).page);
        // One entity left out, so the picture shows both states.
        try clickTag(&fixture, merge_sheet.row_tags[3]);
        try lintClean(&harness, &fixture, scale, "parts");
        if (scale == 1.75) {
            try fixture.settle(24);
            try fixtures.blessTagged(&harness, &fixture, "merge_sheet@1.75", merge_sheet.sheet_tag, 8, &.{"merge_sheet.zig"}, 0);
        }
        try clickTag(&fixture, merge_sheet.cancel_tag);

        demo.merge_conflicts = 2;
        fixture.preview.openMergeSheet("fox-flee");
        try fixture.settle(4);
        try clickTag(&fixture, merge_sheet.next_tag);
        try clickTag(&fixture, merge_sheet.lane_tags[0]);
        try fixture.settle(4);
        try expectEqual(merge_sheet.Page.conflicts, sheetOf(&fixture).page);
        try lintClean(&harness, &fixture, scale, "conflicts");
        if (scale == 1.75) {
            try fixture.settle(24);
            try fixtures.blessTagged(&harness, &fixture, "conflict_sheet@1.75", merge_sheet.sheet_tag, 8, &.{"merge_sheet.zig"}, 0);
        }
    }
}

fn lintClean(harness: *Harness, fixture: *Fixture, scale: f32, page: []const u8) !void {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.dump.deinit();
    defer lint.findings.deinit();
    var ours: usize = 0;
    for (lint.findings.items) |finding| {
        if (!std.mem.endsWith(u8, finding.src_file, "merge_sheet.zig")) continue;
        std.debug.print("merge sheet ({s}) lint @{d}: {s}:{d}: {s}: {s}\n", .{ page, scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        ours += 1;
    }
    try expectEqual(@as(usize, 0), ours);
}
