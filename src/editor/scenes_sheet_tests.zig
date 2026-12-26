//! **`/scenes`, and the tree grouped by scene**,
//! through both panes with a real synthetic mouse and real
//! keys at 1.0 and 1.75 — the pane harness, not the ops alone: what a person
//! clicks is what the tests click.
//!
//! Run with `openScenes` a no-op and the tree's `buildGrouped` ignoring its
//! grouping (2026-09-24): the sheet test failed on its first look for the
//! `scenes-sheet` tag, the tree test on its first header tag, and the three
//! pure grouping tests in `scene_tree_tests.zig` on their row counts.
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const window_keys_tests = @import("window_keys_tests.zig");
const scenes_sheet = @import("scenes_sheet.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const scene_ops = @import("../ops/scene_ops.zig");
const fixtures = @import("input_sheet_tests.zig");
const ops_mod = @import("../ops/ops.zig");
const blur = @import("sheet_blur_tests.zig");
const ui_lint = @import("ui_lint.zig");

const Fixture = window_keys_tests.Fixture;
const Harness = harness_mod.Harness;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn openAt(scale: f32) !Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(1400 * scale), @intFromFloat(860 * scale));
    harness.scale = scale;
    return harness;
}

/// Click a tagged widget the way a pointer does: arrive, rest two frames,
/// press, release. Arriving and pressing in ONE frame lands the press on
/// whatever was under the pointer the frame before — here the (still
/// transparent) tooltip of the button the previous click hovered, which
/// hangs below it over the next row's buttons and closes a frame after the
/// pointer leaves.
fn click(fixture: *Fixture, tag: []const u8) !void {
    const harness = fixture.harness;
    try harness.open();
    errdefer if (harness.encoder != null) harness.close() catch {};
    try harness.moveToTag(tag);
    fixture.draw();
    try harness.close();
    try fixture.settle(2);
    try harness.open();
    try harness.press();
    fixture.draw();
    try harness.close();
    try harness.open();
    try harness.release();
    fixture.draw();
    try harness.close();
    try fixture.settle(3);
}

/// Rest the pointer on a tagged widget for `frames` frames.
fn hover(fixture: *Fixture, tag: []const u8, frames: usize) !void {
    const harness = fixture.harness;
    try harness.open();
    errdefer if (harness.encoder != null) harness.close() catch {};
    try harness.moveToTag(tag);
    fixture.draw();
    try harness.close();
    try fixture.settle(frames);
}

/// Whether a floating window (a tooltip) hangs right under the tagged widget,
/// overlapping it sideways.
fn tooltipUnder(harness: *Harness, tag: []const u8) bool {
    const found = harness.window().tags.get(tag) orelse return false;
    const bottom = found.rect.y + found.rect.h;
    const stack = harness.window().subwindows.stack.items;
    if (stack.len < 2) return false;
    for (stack[1..]) |sub| {
        const rect = sub.rect_pixels;
        const beside = rect.x < found.rect.x + found.rect.w and rect.x + rect.w > found.rect.x;
        if (beside and rect.y >= bottom - 1 and rect.y <= bottom + 4 * harness.scale) return true;
    }
    return false;
}

fn typeText(fixture: *Fixture, text: []const u8) !void {
    try fixture.harness.open();
    try fixture.harness.typeText(text);
    fixture.draw();
    try fixture.harness.close();
    try fixture.settle(2);
}

fn hasTag(harness: *Harness, tag: []const u8) bool {
    return harness.window().tags.get(tag) != null;
}

/// The sheet's row for `path`, or an error naming it.
fn rowOf(fixture: *Fixture, path: []const u8) !usize {
    return fixture.preview.scenes_sheet.indexOf(path) orelse {
        std.debug.print("/scenes has no row for {s}\n", .{path});
        return error.NoSuchRow;
    };
}

/// Findings in `files` from the layout lint at this scale; printed, counted.
fn ownFindings(fixture: *Fixture, harness: *Harness, files: []const []const u8, what: []const u8) !usize {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.dump.deinit();
    defer lint.findings.deinit();
    var ours: usize = 0;
    for (lint.findings.items) |finding| {
        var mine = false;
        for (files) |name| {
            if (std.mem.endsWith(u8, finding.src_file, name)) mine = true;
        }
        if (!mine) continue;
        std.debug.print("{s} lint @{d}: {s}:{d}: {s}: {s}\n", .{ what, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        ours += 1;
    }
    return ours;
}

test "/scenes: new, add, edit here, duplicate, rename, start, unload and open with a real mouse, at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openAt(scale);
        defer harness.deinit();
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(6);
        const session = fixture.session;

        // The chat's `/scenes` asks for the sheet; the shell hands the request
        // to the preview (`Shell.update`), the one line done by hand.
        try fixture.typeInComposer("/scenes");
        try fixture.chord(.enter, .none);
        const request = fixture.chat.takeSheetRequest() orelse return error.NoSheetRequest;
        try expectEqual(.scenes, request.which);
        fixture.preview.openScenes();
        try fixture.settle(4);
        try expect(hasTag(&harness, scenes_sheet.sheet_tag));
        const main = try rowOf(&fixture, "scenes/main.json");
        try expect(fixture.preview.scenes_sheet.rows[main].start and fixture.preview.scenes_sheet.rows[main].base);
        const edits = fixture.preview.direct_edits.count();

        // New: a name in the footer, then the button. A file change: an edit.
        try click(&fixture, scenes_sheet.new_field_tag);
        try typeText(&fixture, "level1");
        try click(&fixture, scenes_sheet.new_tag);
        try expect(session.project.exists("scenes/level1.json"));
        try expectEqual(edits + 1, fixture.preview.direct_edits.count());
        const level = try rowOf(&fixture, "scenes/level1.json");

        // Add it under the open scene: loaded, and NOT an edit (no file moved).
        try click(&fixture, scenes_sheet.rowTag("scenes.add.", level));
        try expectEqual(@as(usize, 2), session.scene_set.count);
        try expect(fixture.preview.scenes_sheet.rows[level].loaded);
        try expectEqual(edits + 1, fixture.preview.direct_edits.count());

        // Edit here: a spawn now lands in level one's file.
        try click(&fixture, scenes_sheet.rowTag("scenes.target.", level));
        try expect(fixture.preview.scenes_sheet.rows[level].active);
        _ = try session.ops().spawn(.{ .name = "Lamp", .components_json = "{}" });
        try scene_ops.saveAll(session);
        const level_text = try session.project.readFile(allocator, "scenes/level1.json", 1 << 20);
        defer allocator.free(level_text);
        try expect(std.mem.indexOf(u8, level_text, "\"Lamp\"") != null);

        // Duplicate: the next free name beside it.
        try click(&fixture, scenes_sheet.rowTag("scenes.duplicate.", level));
        try expect(session.project.exists("scenes/level1_2.json"));
        const copy = try rowOf(&fixture, "scenes/level1_2.json");

        // Rename the copy: the field opens focused with the path selected,
        // typing a bare name replaces it, Enter renames.
        try click(&fixture, scenes_sheet.rowTag("scenes.rename.", copy));
        try fixture.settle(2);
        try expect(hasTag(&harness, scenes_sheet.name_field_tag));
        try typeText(&fixture, "cave");
        try fixture.chord(.enter, .none);
        try expect(session.project.exists("scenes/cave.json"));
        try expect(!session.project.exists("scenes/level1_2.json"));
        try expect(!hasTag(&harness, scenes_sheet.name_field_tag));

        // A name that is not a scene's is explained, and Esc backs out.
        const cave = try rowOf(&fixture, "scenes/cave.json");
        try click(&fixture, scenes_sheet.rowTag("scenes.rename.", cave));
        try fixture.settle(2);
        try typeText(&fixture, "no good!");
        try fixture.chord(.enter, .none);
        try expect(hasTag(&harness, scenes_sheet.problem_tag));
        try fixture.chord(.escape, .none);
        try expect(!hasTag(&harness, scenes_sheet.name_field_tag));
        try expect(fixture.preview.scenes_sheet.open);

        // Start: the game opens with the cave now.
        try click(&fixture, scenes_sheet.rowTag("scenes.start.", cave));
        try expectEqualStrings("scenes/cave.json", session.project.defaultScenePath());

        // The layout, at this scale, with the sheet full of every kind of row.
        try expectEqual(@as(usize, 0), try ownFindings(&fixture, &harness, &.{"scenes_sheet.zig"}, "scenes sheet"));
        if (scale == 1.75) {
            try fixture.settle(24);
            try fixtures.blessTagged(&harness, &fixture, "scenes_sheet@1.75", scenes_sheet.sheet_tag, 8, &.{"scenes_sheet.zig"}, 0);
        }

        // An icon says what it does when the pointer rests on it (the
        // tooltip hangs under it; the ds default waits 300 ms).
        const cave_now = try rowOf(&fixture, "scenes/cave.json");
        try hover(&fixture, scenes_sheet.rowTag("scenes.duplicate.", cave_now), 30);
        try expect(tooltipUnder(&harness, scenes_sheet.rowTag("scenes.duplicate.", cave_now)));

        // Unload level one: gone from the world, still a file.
        const level_now = try rowOf(&fixture, "scenes/level1.json");
        try click(&fixture, scenes_sheet.rowTag("scenes.unload.", level_now));
        try expectEqual(@as(usize, 1), session.scene_set.count);
        try expect(session.project.exists("scenes/level1.json"));

        // Open the cave: everything is replaced by it.
        try click(&fixture, scenes_sheet.rowTag("scenes.open.", try rowOf(&fixture, "scenes/cave.json")));
        try expectEqualStrings("scenes/cave.json", session.scene_path.?);

        // Esc closes it.
        try fixture.chord(.escape, .none);
        try expect(!fixture.preview.scenes_sheet.open);
    }
}

test "/scenes: a scene that has no row in a long list is found by part of its name, and opens" {
    var harness = try openAt(1.75);
    defer harness.deinit();
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    const session = fixture.session;
    const sheet = &fixture.preview.scenes_sheet;
    // A list that is read at a glance needs no search.
    fixture.preview.openScenes();
    try fixture.settle(6);
    try expect(!hasTag(&harness, scenes_sheet.search_tag));

    for (0..scenes_sheet.max_rows) |index| {
        var path: [32]u8 = undefined;
        try session.ops().createScene(try std.fmt.bufPrint(&path, "scenes/room{d:0>2}.json", .{index}));
    }
    fixture.preview.openScenes();
    try fixture.settle(24);
    try expect(sheet.left_out > 0 and sheet.indexOf("scenes/room99.json") == null);
    const whole = harness.window().tags.get(scenes_sheet.sheet_tag).?.rect;

    try click(&fixture, scenes_sheet.search_tag);
    try typeText(&fixture, "ROOM99");
    try expectEqual(@as(usize, 1), sheet.count);
    try expectEqual(@as(usize, 0), sheet.left_out);
    // Nothing jumps while somebody types.
    try expectEqual(whole, harness.window().tags.get(scenes_sheet.sheet_tag).?.rect);
    try expectEqual(@as(usize, 0), try ownFindings(&fixture, &harness, &.{"scenes_sheet.zig"}, "scenes sheet, searched"));
    // Without the words the list is whole again, and so after each way to be rid of them.
    try click(&fixture, scenes_sheet.search_clear_tag);
    try expectEqual(scenes_sheet.max_rows, sheet.count);
    try expect(sheet.left_out > 0);
    try typeText(&fixture, "room99");
    try expectEqual(@as(usize, 1), sheet.count);
    try fixture.chord(.escape, .none);
    try expectEqual(scenes_sheet.max_rows, sheet.count);
    try expect(sheet.open);
    try typeText(&fixture, "room99");
    try click(&fixture, scenes_sheet.rowTag("scenes.open.", try rowOf(&fixture, "scenes/room99.json")));
    try expectEqualStrings("scenes/room99.json", session.scene_path.?);
}

test "the tree groups the roots by scene under a header each, and a header click moves the edit target, at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openAt(scale);
        defer harness.deinit();
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        const session = fixture.session;
        try session.project.writeFile("scenes/level1.json",
            \\{"zigame_scene":1,"entities":[{"id":0,"name":"Rock","parent":null,"components":{"Transform":{}}}]}
            \\
        );
        try session.ops().loadSceneWith(.{ .path = "scenes/level1.json", .mode = .additive });
        fixture.preview.drawer.state.open = true;
        try fixture.settle(8);

        // One scene is the plain tree; two are two headers, base first.
        try expect(hasTag(&harness, inspect_drawer.sceneHeaderTag(0)));
        try expect(hasTag(&harness, inspect_drawer.sceneHeaderTag(1)));
        const rows = fixture.preview.drawer.tree.rowSlice();
        try expect(rows[0].scene_header);
        try expectEqualStrings("scenes/main.json", rows[0].name);
        try expect(rows[0].active_scene);
        var rock_group: ?u8 = null;
        for (rows) |row| {
            if (!row.scene_header and std.mem.eql(u8, row.name, "Rock")) rock_group = row.scene;
        }
        try expectEqual(@as(?u8, 1), rock_group);

        // The sandbox's roots fill the list (it opens with a sky and a crate
        // since Phase 12's Environment): wheel down to level one's header,
        // as a person would.
        const list = fixture.preview.drawer.chrome.tree_list;
        try harness.open();
        try harness.moveTo(list.x + list.w / 2, list.y + list.h / 2);
        // dvui scrolls by `-wheel_y`: down the list is a negative tick.
        try harness.wheel(-400);
        fixture.draw();
        try harness.close();
        try fixture.settle(4);

        // The header of level one takes new entities from now on.
        try click(&fixture, inspect_drawer.sceneHeaderTag(1));
        try expectEqualStrings("scenes/level1.json", session.scene_set.pathOf(session.scene_set.active));
        const notice = fixture.preview.notice[0..fixture.preview.notice_len];
        try expect(std.mem.indexOf(u8, notice, "scenes/level1.json") != null);
        var level_header_active = false;
        for (fixture.preview.drawer.tree.rowSlice()) |row| {
            if (row.scene_header and row.scene == 1) level_header_active = row.active_scene;
        }
        try expect(level_header_active);
        // No selection came from a header.
        try expectEqual(@as(usize, 0), fixture.preview.drawer.state.selection.count());

        try expectEqual(@as(usize, 0), try ownFindings(&fixture, &harness, &(inspect_drawer.source_files ++ [_][]const u8{"scene_tree.zig"}), "tree"));
        if (scale == 1.75) {
            try fixture.settle(24);
            try fixtures.blessTagged(&harness, &fixture, "drawer_scenes@1.75", inspect_drawer.glass_tag, 8, &(inspect_drawer.source_files ++ [_][]const u8{"scene_tree.zig"}), 0);
        }
    }
}

test "/scenes: what it refuses, and the line there without a refusal, are whole in the smallest window, at 1.0 and 1.75" {
    var wrong: usize = 0;
    for ([_]f32{ 1, 1.75 }) |scale| {
        const editor = try blur.Editor.create("platformer_game", 642, 360, scale);
        defer editor.destroy();
        editor.harness.drawn = false;
        const sheet = &editor.scene.preview.scenes_sheet;
        editor.scene.preview.openScenes();
        try editor.frames(8);
        wrong += try wordsCut(editor, scale);
        inline for (comptime std.meta.declarations(scenes_sheet.refused)) |name| {
            sheet.problem = @field(scenes_sheet.refused, name);
            try editor.frames(2);
            try expect(editor.harness.window().tags.get(scenes_sheet.problem_tag) != null);
            wrong += try wordsCut(editor, scale);
        }

        // A name that a scene has already says so.
        const taken = "main";
        @memcpy(sheet.new_buffer[0..taken.len], taken);
        try editor.click(scenes_sheet.new_tag);
        try expectEqualStrings(scenes_sheet.refused.taken, sheet.problem);
        try editor.framesToPicture(8);
        try editor.save("scenes-refused-642x360@{d}.png", .{scale});
    }
    try expectEqual(@as(usize, 0), wrong);
}

/// How many of the sheet's words are cut; each is printed.
fn wordsCut(editor: *blur.Editor, scale: f32) !usize {
    editor.scene.pass = .only;
    var lint = try editor.harness.lintUi(editor.scene, allocator);
    defer lint.dump.deinit();
    defer lint.findings.deinit();
    const widgets = lint.dump.frame.widgets;
    var count: usize = 0;
    for (widgets) |*widget| {
        if (!std.mem.endsWith(u8, widget.src_file, "scenes_sheet.zig")) continue;
        const cut = ui_lint.wordsCut(widgets, widget);
        if (cut == 0) continue;
        std.debug.print("scenes sheet @{d}: \"{s}\" at {s}:{d} is cut by {d:.2} px\n", .{ scale, widget.text, widget.src_file, widget.src_line, cut });
        count += 1;
    }
    return count;
}

test "/scenes: a name that is no scene's says what is wrong with it" {
    var harness = try openAt(1);
    defer harness.deinit();
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    const sheet = &fixture.preview.scenes_sheet;
    fixture.preview.openScenes();
    try fixture.settle(6);
    const refused = scenes_sheet.refused;
    // The longest that fits, and one letter more.
    const longest: [35]u8 = @splat('a');
    const cases = [_]struct { typed: []const u8, says: []const u8 }{
        .{ .typed = "", .says = refused.no_name },
        .{ .typed = "scenes/", .says = refused.no_name },
        .{ .typed = "no good!", .says = refused.letters },
        .{ .typed = "../up", .says = refused.letters },
        .{ .typed = &(longest ++ "a".*), .says = refused.long },
        .{ .typed = &longest, .says = "" },
        .{ .typed = &longest, .says = refused.taken },
    };
    for (cases) |case| {
        sheet.new_buffer = @splat(0);
        @memcpy(sheet.new_buffer[0..case.typed.len], case.typed);
        try click(&fixture, scenes_sheet.new_tag);
        try expectEqualStrings(case.says, sheet.problem);
    }
}
