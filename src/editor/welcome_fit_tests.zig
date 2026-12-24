//! **The first screen fits, opens any folder, and hides what is gone**
//! (`welcome.zig`, `welcome_recent.zig`).
//!
//! The sheet is drawn in the headless harness at the sizes a person meets —
//! 1280 x 720 and 1920 x 1080 at 175 %, 1280 x 720 at 100 %, and the smallest
//! window the editor allows at both — with a list of thirty recent projects and
//! twenty that can't be found. At every size the actions and the first rows
//! are on screen with no scrolling, a wheel over the list scrolls the list and
//! nothing else, and the lint finds nothing. Each size is written to
//! `.zig-cache/ui-review/welcome-fit-<size>.png` for a person to look at.
//!
//! The folder picker and the browser are a `welcome.Recorder`: no test shows a
//! real dialog or opens a page. Recent folders are checked by a fake probe, so
//! the fixture needs no folders on the machine running it.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const welcome = @import("welcome.zig");
const welcome_recent = @import("welcome_recent.zig");
const welcome_pages = @import("welcome_pages.zig");
const recent = @import("recent.zig");
const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");
const title_bar = @import("title_bar.zig");
const layout = @import("layout.zig");
const Shell = @import("shell.zig").Shell;

const testing = std.testing;
const Welcome = welcome.Welcome;

/// "Now" for every fixture: ages read "1 hour ago", "2 days ago"… whatever the
/// day the test runs.
const fixture_now: i64 = 1_900_000_000;
/// The folder the fixture writes as `~`.
const fixture_home = "/home/player";

/// The names the fixture's games get, cycled and numbered. One is long enough
/// to be cut at the end of a narrow row.
const game_names = [_][]const u8{
    "Sky Climb",
    "Mushroom Forest",
    "Kart Racer",
    "The Lighthouse Keeper and the Very Long Winter Storm",
    "Pong",
    "Dungeon Crawl",
    "Orbit",
};

/// A fake folder check: everything under `/media/` is gone, the rest is there.
fn fixtureProbe(_: std.Io, _: std.mem.Allocator, path: []const u8) welcome.Found {
    if (std.mem.startsWith(u8, path, "/media/")) return .missing;
    return .present;
}

/// Whether entry `index` of `total` is one of the `gone` that can't be found:
/// spread evenly through the list, the way they pile up.
fn isGone(index: usize, total: usize, gone: usize) bool {
    return (index + 1) * gone / total != index * gone / total;
}

/// A sheet on the Recent page with `found` projects that can be found and
/// `gone` that can't, newest first, interleaved.
fn fixtureSheet(found: usize, gone: usize, options: welcome.Options) !Welcome {
    var made_options = options;
    made_options.create = .{ .git = false };
    if (made_options.recent_file == null) made_options.recent_file = ui_dump.WelcomeScene.no_recent_file;
    made_options.location = ui_dump.WelcomeScene.fixed_location;
    made_options.home = fixture_home;
    made_options.probe = fixtureProbe;
    made_options.now = fixture_now;
    made_options.page = .home;
    var sheet = Welcome.init(testing.allocator, std.testing.io, made_options);
    errdefer sheet.deinit();
    const total = found + gone;
    // Oldest first, so the newest ends up on top.
    var index: usize = total;
    while (index > 0) {
        index -= 1;
        const name = game_names[index % game_names.len];
        var name_buffer: [96]u8 = undefined;
        const numbered = try std.fmt.bufPrint(&name_buffer, "{s} {d}", .{ name, index + 1 });
        var folder_buffer: [96]u8 = undefined;
        const folder = welcome.folderName(&folder_buffer, numbered);
        var path_buffer: [256]u8 = undefined;
        const path = if (isGone(index, total, gone))
            try std.fmt.bufPrint(&path_buffer, "/media/old-drive/games/{s}", .{folder})
        else
            try std.fmt.bufPrint(&path_buffer, fixture_home ++ "/games/{s}", .{folder});
        try sheet.recent.touch(.{ .path = path, .name = numbered, .opened_at = fixture_now - @as(i64, @intCast(index + 1)) * 5400 });
    }
    sheet.reload();
    return sheet;
}

/// The index in `rows` of the `nth` row that can be found.
fn foundRow(sheet: *const Welcome, nth: usize) !usize {
    var seen: usize = 0;
    for (sheet.rows, 0..) |row, index| {
        if (row.found != .present) continue;
        if (seen == nth) return index;
        seen += 1;
    }
    return error.NoSuchRow;
}

/// The index in `rows` of the first row that can't be found.
fn goneRow(sheet: *const Welcome) !usize {
    for (sheet.rows, 0..) |row, index| {
        if (row.found != .present) return index;
    }
    return error.NoSuchRow;
}

/// One window size: logical, as the editor's window is; the sheet gets it less
/// the title bar.
const Size = struct {
    name: []const u8,
    width: f32,
    height: f32,
    scale: f32,

    fn physicalWidth(self: Size) u32 {
        return @intFromFloat(@round(self.width * self.scale));
    }

    fn physicalHeight(self: Size) u32 {
        return @intFromFloat(@round((self.height - title_bar.height) * self.scale));
    }
};

const sizes = [_]Size{
    .{ .name = "1280x720@175", .width = 1280.0 / 1.75, .height = 720.0 / 1.75, .scale = 1.75 },
    .{ .name = "1920x1080@175", .width = 1920.0 / 1.75, .height = 1080.0 / 1.75, .scale = 1.75 },
    .{ .name = "1280x720@100", .width = 1280, .height = 720, .scale = 1.0 },
    .{ .name = "smallest@100", .width = Shell.min_window_width, .height = Shell.min_window_height, .scale = 1.0 },
    .{ .name = "smallest@175", .width = Shell.min_window_width, .height = Shell.min_window_height, .scale = 1.75 },
};

/// The tag `name` as the last frame left it; draws one more frame.
fn tagNow(harness: *harness_mod.Harness, scene: anytype, name: []const u8) !?dvui.TagData {
    try harness.open();
    const found = dvui.tagGet(name);
    scene.draw();
    try harness.close();
    return found;
}

/// The tag `name`, which must be drawn whole inside the window.
fn onScreen(harness: *harness_mod.Harness, scene: anytype, name: []const u8) !dvui.Rect.Physical {
    const found = (try tagNow(harness, scene, name)) orelse {
        std.debug.print("{s}: not drawn\n", .{name});
        return error.TagNotFound;
    };
    const width: f32 = @floatFromInt(harness.width);
    const height: f32 = @floatFromInt(harness.height);
    const rect = found.rect;
    if (!found.visible or rect.x < -0.5 or rect.y < -0.5 or rect.x + rect.w > width + 0.5 or rect.y + rect.h > height + 0.5) {
        std.debug.print("{s}: at {d:.1},{d:.1} {d:.1}x{d:.1}, the window is {d}x{d}, visible {}\n", .{ name, rect.x, rect.y, rect.w, rect.h, width, height, found.visible });
        return error.OffScreen;
    }
    return rect;
}

fn click(harness: *harness_mod.Harness, scene: anytype, name: []const u8) !void {
    const rect = try onScreen(harness, scene, name);
    const middle = rect.center();
    try harness.clickAt(scene, middle.x, middle.y);
}

fn expectLintClean(harness: *harness_mod.Harness, scene: anytype, label: []const u8) !void {
    var dump = try ui_dump.captureUi(testing.allocator, harness, scene, .{ .pane = .welcome, .scale = harness.scale });
    defer dump.deinit();
    var findings = try dump.lint(testing.allocator, .{});
    defer findings.deinit();
    for (findings.items) |finding| {
        std.debug.print("welcome {s}: {s}:{d} {s}: {s}\n", .{ label, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
    }
    try testing.expectEqual(@as(usize, 0), findings.items.len);
}

/// A row's `name` that has room is drawn whole: its label is at least as wide
/// as its words. The lint cannot see it, because the label's width is set to
/// what the row gives it; a width rounded down by a fraction of a pixel made
/// dvui cut "Sky Climb 1" to "Sky Clim…" in a row with room to spare.
fn expectWhole(harness: *harness_mod.Harness, scene: anytype, name: []const u8) !void {
    var dump = try ui_dump.captureUi(testing.allocator, harness, scene, .{ .pane = .welcome, .scale = harness.scale });
    defer dump.deinit();
    try harness.open();
    const natural = ds.fontMedium(ds.tokens.current.font_size_md).textSize(name).w;
    scene.draw();
    try harness.close();
    var found = false;
    for (dump.frame.widgets) |widget| {
        if (!widget.visible or !std.mem.eql(u8, widget.text, name)) continue;
        found = true;
        if (widget.content.w < natural - 0.001) {
            std.debug.print("\"{s}\" is given {d:.3} px of the {d:.3} it needs\n", .{ name, widget.content.w, natural });
            return error.NameCut;
        }
    }
    if (!found) return error.NameNotDrawn;
}

/// For a person to look at (`.zig-cache/ui-review/`).
fn writePicture(harness: *harness_mod.Harness, name: []const u8) !void {
    const pixels = try harness.readback(testing.allocator);
    defer testing.allocator.free(pixels);
    var path_buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/ui-review/welcome-fit-{s}.png", .{name});
    try ui_dump.writeShot(testing.allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, path);
}

/// A harness at `size` drawing `sheet`, settled.
const Fit = struct {
    harness: harness_mod.Harness,
    scene: ui_dump.WelcomeScene,

    fn open(size: Size, sheet: Welcome) !*Fit {
        const fit = try testing.allocator.create(Fit);
        errdefer testing.allocator.destroy(fit);
        fit.harness = try harness_mod.openShared(testing.allocator, size.physicalWidth(), size.physicalHeight());
        fit.harness.scale = size.scale;
        fit.harness.fixed_clock = true;
        fit.scene = ui_dump.WelcomeScene.init(testing.allocator);
        fit.scene.sheet.deinit();
        fit.scene.sheet = sheet;
        try fit.harness.settle(&fit.scene, ui_dump.Run.settle_frames);
        return fit;
    }

    fn close(fit: *Fit) void {
        fit.scene.deinit();
        fit.harness.deinit();
        testing.allocator.destroy(fit);
    }

    fn settle(fit: *Fit, frames: usize) !void {
        try fit.harness.settle(&fit.scene, frames);
    }
};

test "the first screen fits: the actions and the first recent rows are on screen with no scrolling at every size" {
    for (sizes) |size| {
        const fit = try Fit.open(size, try fixtureSheet(30, 20, .{}));
        defer fit.close();
        fit.harness.drawn = true;
        const sheet = &fit.scene.sheet;
        errdefer std.debug.print("at {s}\n", .{size.name});

        // The ways in, side by side.
        const new_project = try onScreen(&fit.harness, &fit.scene, welcome.tags.new_project);
        const open_folder = try onScreen(&fit.harness, &fit.scene, welcome.tags.open_folder);
        try testing.expectEqual(new_project.y, open_folder.y);
        _ = try onScreen(&fit.harness, &fit.scene, welcome.tags.examples);
        _ = try onScreen(&fit.harness, &fit.scene, welcome.tags.features);
        _ = try onScreen(&fit.harness, &fit.scene, welcome.tags.docs);
        // The newest rows, and the one line the twenty that are gone fold into.
        for (0..2) |nth| _ = try onScreen(&fit.harness, &fit.scene, welcome_recent.row_tags[try foundRow(sheet, nth)]);
        _ = try onScreen(&fit.harness, &fit.scene, welcome.tags.gone_toggle);
        try testing.expectEqual(@as(?dvui.TagData, null), try tagNow(&fit.harness, &fit.scene, welcome_recent.row_tags[try goneRow(sheet)]));
        // Thirty projects: a search.
        _ = try onScreen(&fit.harness, &fit.scene, welcome.tags.search);

        try expectLintClean(&fit.harness, &fit.scene, size.name);
        try expectWhole(&fit.harness, &fit.scene, sheet.rows[try foundRow(sheet, 0)].entry.name);
        try writePicture(&fit.harness, size.name);

        // The wheel over the list scrolls the list; the actions stay.
        const first = try onScreen(&fit.harness, &fit.scene, welcome_recent.row_tags[try foundRow(sheet, 0)]);
        try fit.harness.open();
        try fit.harness.moveTo(first.x + first.w / 2, first.y + first.h / 2);
        fit.scene.draw();
        try fit.harness.close();
        for (0..3) |_| {
            try fit.harness.open();
            try fit.harness.wheel(-3);
            fit.scene.draw();
            try fit.harness.close();
        }
        try fit.settle(14);
        const moved = (try tagNow(&fit.harness, &fit.scene, welcome_recent.row_tags[try foundRow(sheet, 0)]));
        if (moved) |tag| try testing.expect(!tag.visible or tag.rect.y < first.y);
        const new_project_after = try onScreen(&fit.harness, &fit.scene, welcome.tags.new_project);
        try testing.expectEqual(new_project.y, new_project_after.y);

        // And over the actions it scrolls nothing: the sheet fits.
        try fit.harness.open();
        try fit.harness.moveTo(new_project.x + new_project.w / 2, new_project.y + new_project.h / 2);
        try fit.harness.wheel(-3);
        fit.scene.draw();
        try fit.harness.close();
        try fit.settle(14);
        try testing.expectEqual(new_project.y, (try onScreen(&fit.harness, &fit.scene, welcome.tags.new_project)).y);
    }
}

test "the projects that can't be found fold into one line that Show opens, and Remove all forgets them, never the folders" {
    var sandbox = std.testing.tmpDir(.{});
    defer sandbox.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try sandbox.dir.realPath(std.testing.io, &path_buffer)];
    const file = try std.fs.path.join(testing.allocator, &.{ root, "recent.json" });
    defer testing.allocator.free(file);

    const made = try fixtureSheet(30, 20, .{ .recent_file = file });
    try recent.saveFile(&made.recent, testing.allocator, std.testing.io, file);
    const fit = try Fit.open(sizes[0], made);
    defer fit.close();
    fit.harness.drawn = true;
    const sheet = &fit.scene.sheet;
    try testing.expectEqual(@as(usize, 20), sheet.goneCount());
    const gone = try goneRow(sheet);
    try testing.expectEqual(@as(?dvui.TagData, null), try tagNow(&fit.harness, &fit.scene, welcome_recent.row_tags[gone]));

    try click(&fit.harness, &fit.scene, welcome.tags.gone_toggle);
    try fit.settle(14);
    try testing.expect(sheet.show_gone);
    _ = try onScreen(&fit.harness, &fit.scene, welcome_recent.row_tags[gone]);
    _ = try onScreen(&fit.harness, &fit.scene, welcome_recent.locate_tags[gone]);
    // The opened box shares the list's room: it is whole on screen, the
    // list above keeps its first rows, and the sheet itself does not scroll.
    _ = try onScreen(&fit.harness, &fit.scene, welcome.tags.gone_list);
    _ = try onScreen(&fit.harness, &fit.scene, welcome_recent.row_tags[try foundRow(sheet, 0)]);
    _ = try onScreen(&fit.harness, &fit.scene, welcome.tags.new_project);
    try expectLintClean(&fit.harness, &fit.scene, "gone shown");
    try writePicture(&fit.harness, "gone-shown");

    try click(&fit.harness, &fit.scene, welcome.tags.gone_remove_all);
    try fit.settle(14);
    try testing.expectEqual(@as(usize, 0), sheet.goneCount());
    try testing.expectEqual(@as(?dvui.TagData, null), try tagNow(&fit.harness, &fit.scene, welcome.tags.gone_toggle));
    try testing.expectEqual(@as(?dvui.TagData, null), try tagNow(&fit.harness, &fit.scene, welcome_recent.row_tags[gone]));

    // The file says so too; the thirty that can be found are all still there.
    var saved = recent.loadFile(testing.allocator, std.testing.io, file);
    defer saved.deinit();
    try testing.expectEqual(@as(usize, 30), saved.items().len);
    for (saved.items()) |entry| try testing.expect(!std.mem.startsWith(u8, entry.path, "/media/"));
}

test "removing a recent row forgets it and leaves the folder, and the rows under it ease up" {
    var sandbox = std.testing.tmpDir(.{});
    defer sandbox.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try sandbox.dir.realPath(std.testing.io, &path_buffer)];
    const file = try std.fs.path.join(testing.allocator, &.{ root, "recent.json" });
    defer testing.allocator.free(file);
    // A real project among the fixture's, to see that its folder stays.
    const kept = try std.fs.path.join(testing.allocator, &.{ root, "Kept" });
    defer testing.allocator.free(kept);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, kept);

    var made = try fixtureSheet(6, 0, .{ .recent_file = file });
    try made.recent.touch(.{ .path = kept, .name = "Kept", .opened_at = fixture_now - 60 });
    try recent.saveFile(&made.recent, testing.allocator, std.testing.io, file);
    made.reload();
    const fit = try Fit.open(sizes[2], made);
    defer fit.close();
    const sheet = &fit.scene.sheet;
    try testing.expectEqualStrings(kept, sheet.rows[0].entry.path);

    // With motion: the next row moves up over several frames, through the
    // places between, and is where the first was after the design system's
    // `normal` (200 ms: 12 frames).
    fit.harness.motion = true;
    const second_before = try onScreen(&fit.harness, &fit.scene, welcome_recent.row_tags[1]);
    const first_before = try onScreen(&fit.harness, &fit.scene, welcome_recent.row_tags[0]);
    try click(&fit.harness, &fit.scene, welcome_recent.remove_tags[0]);
    try testing.expect(sheet.rows[0].removed);
    var path_y: [20]f32 = undefined;
    var between: usize = 0;
    for (&path_y) |*y| {
        y.* = (try onScreen(&fit.harness, &fit.scene, welcome_recent.row_tags[1])).y;
        if (y.* < second_before.y and y.* > first_before.y) between += 1;
    }
    if (between < 2 or path_y[path_y.len - 1] != first_before.y) {
        std.debug.print("row 1 from y {d:.1} to {d:.1}, frame by frame: {any}\n", .{ second_before.y, first_before.y, path_y });
        return error.NoEasedMove;
    }
    try testing.expectEqual(@as(?dvui.TagData, null), try tagNow(&fit.harness, &fit.scene, welcome_recent.row_tags[0]));

    // Forgotten in the file, still on the disk.
    var saved = recent.loadFile(testing.allocator, std.testing.io, file);
    defer saved.deinit();
    try testing.expectEqual(@as(usize, 6), saved.items().len);
    for (saved.items()) |entry| try testing.expect(!std.mem.eql(u8, entry.path, kept));
    try std.Io.Dir.cwd().access(std.testing.io, kept, .{});

    // With motion reduced the row simply goes.
    fit.harness.motion = false;
    const third_before = try onScreen(&fit.harness, &fit.scene, welcome_recent.row_tags[2]);
    try click(&fit.harness, &fit.scene, welcome_recent.remove_tags[1]);
    const third_now = try onScreen(&fit.harness, &fit.scene, welcome_recent.row_tags[2]);
    try testing.expectEqual(first_before.y, third_now.y);
    try testing.expect(third_now.y < third_before.y);
}

test "a search once the list is long keeps the rows that match every word, and they ease back when it is cleared" {
    const fit = try Fit.open(sizes[2], try fixtureSheet(30, 0, .{}));
    defer fit.close();
    fit.harness.drawn = true;
    // The rows ease away and back: the harness is still unless told.
    fit.harness.motion = true;
    const sheet = &fit.scene.sheet;
    try click(&fit.harness, &fit.scene, welcome.tags.search);
    try fit.harness.open();
    try fit.harness.typeText("kart 1");
    fit.scene.draw();
    try fit.harness.close();
    try fit.settle(14);
    try testing.expectEqualStrings("kart 1", sheet.searchText());
    var shown: usize = 0;
    for (sheet.rows, 0..) |row, index| {
        const tag = try tagNow(&fit.harness, &fit.scene, welcome_recent.row_tags[index]);
        const wanted = recent.matches(row.entry, "kart 1");
        if (wanted) shown += 1;
        try testing.expectEqual(wanted, tag != null);
    }
    // "Kart Racer 10" and "Kart Racer 17"; "Kart Racer 3" and "24" have no 1.
    try testing.expectEqual(@as(usize, 2), shown);
    try expectLintClean(&fit.harness, &fit.scene, "search");
    try writePicture(&fit.harness, "search");

    // Enter in the field opens the first that matches.
    try fit.harness.open();
    try fit.harness.pressKey(.enter);
    fit.scene.draw();
    try fit.harness.close();
    try fit.settle(2);
    const opened = sheet.takeOpened() orelse return error.NothingOpened;
    try testing.expect(std.mem.indexOf(u8, opened, "Kart-Racer-1") != null);

    // Cleared, the rest come back: on their way a frame later, all there
    // after the design system's `normal`.
    welcome.setBuffer(&sheet.search_buffer, "");
    try fit.settle(2);
    var returning: usize = 0;
    for (sheet.rows, 0..) |row, index| {
        if (recent.matches(row.entry, "kart 1")) continue;
        if (try tagNow(&fit.harness, &fit.scene, welcome_recent.row_tags[index])) |_| returning += 1;
    }
    try testing.expect(returning > 0);
    try fit.settle(14);
    for (sheet.rows, 0..) |_, index| {
        try testing.expect(try tagNow(&fit.harness, &fit.scene, welcome_recent.row_tags[index]) != null);
    }
}

test "Open folder… asks the system's picker and opens the project it answers, never a real dialog" {
    var recorder: welcome.Recorder = .{};
    const fit = try Fit.open(sizes[0], try fixtureSheet(3, 0, .{ .desktop = recorder.desktop() }));
    defer fit.close();
    const sheet = &fit.scene.sheet;

    try click(&fit.harness, &fit.scene, welcome.tags.open_folder);
    try testing.expectEqual(@as(usize, 1), recorder.picks);
    try testing.expectEqual(welcome.Purpose.open, recorder.last_purpose.?);
    try testing.expect(sheet.asking != null);
    // A second press while the picker is up asks nothing more.
    sheet.pick(.open);
    try testing.expectEqual(@as(usize, 1), recorder.picks);

    var sandbox = std.testing.tmpDir(.{});
    defer sandbox.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try sandbox.dir.realPath(std.testing.io, &path_buffer)];
    try sandbox.dir.writeFile(std.testing.io, .{ .sub_path = "project.json", .data = "{\"name\":\"Picked\"}" });
    sheet.answer(.{ .picked = root });
    try testing.expectEqualStrings(root, sheet.takeOpened() orelse return error.NothingOpened);
    try testing.expect(sheet.asking == null);

    // Cancelled: nothing happens. Failed: the typed path takes over.
    sheet.pick(.open);
    sheet.answer(.cancelled);
    try testing.expectEqual(@as(?welcome.Status, null), sheet.status);
    sheet.pick(.open);
    sheet.answer(.failed);
    try testing.expect(sheet.status.?.is_error);
    try testing.expect(sheet.show_path_field);
    try fit.settle(14);
    _ = try onScreen(&fit.harness, &fit.scene, welcome.tags.path_field);

    // An answer's trailing separator is dropped, except on a root.
    const slashed = try std.fmt.allocPrint(testing.allocator, "{s}{s}", .{ root, std.fs.path.sep_str });
    defer testing.allocator.free(slashed);
    sheet.pick(.open);
    sheet.answer(.{ .picked = slashed });
    try testing.expectEqualStrings(root, sheet.takeOpened() orelse return error.NothingOpened);
    sheet.pick(.open);
    sheet.answer(.{ .picked = std.fs.path.sep_str });
    try testing.expectEqualStrings(std.fs.path.sep_str, sheet.openText());

    // Documentation goes to the browser through the same door.
    try click(&fit.harness, &fit.scene, welcome.tags.docs);
    try testing.expectEqual(@as(usize, 1), recorder.pages);
    try testing.expectEqualStrings(welcome.docs_url, recorder.lastPage());
}

test "a picked folder that is not a project says what it is and offers what can be done there" {
    var sandbox = std.testing.tmpDir(.{});
    defer sandbox.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try sandbox.dir.realPath(std.testing.io, &path_buffer)];
    var sheet = try fixtureSheet(0, 0, .{});
    defer sheet.deinit();

    // An empty folder: make the project right there.
    try sandbox.dir.createDirPath(std.testing.io, "empty-one");
    const empty = try std.fs.path.join(testing.allocator, &.{ root, "empty-one" });
    defer testing.allocator.free(empty);
    sheet.openPath(empty);
    try testing.expect(std.mem.indexOf(u8, sheet.status.?.text, "the folder is empty") != null);
    try testing.expectEqualStrings("Make a new project here", sheet.offer.?.label());
    sheet.acceptOffer();
    try testing.expectEqual(welcome.Page.new_project, sheet.page);
    try testing.expectEqualStrings(empty, sheet.fixed_folder.?);
    try testing.expectEqualStrings("Empty One", sheet.nameText());
    sheet.createProject();
    try testing.expectEqualStrings(empty, sheet.takeOpened() orelse return error.NothingOpened);
    try testing.expect(welcome.isProject(testing.allocator, std.testing.io, empty));

    // A folder inside that project: open the project.
    try sandbox.dir.createDirPath(std.testing.io, "empty-one/assets/models");
    const inside = try std.fs.path.join(testing.allocator, &.{ empty, "assets", "models" });
    defer testing.allocator.free(inside);
    sheet.openPath(inside);
    try testing.expectEqualStrings("Open that project", sheet.offer.?.label());
    sheet.acceptOffer();
    try testing.expectEqualStrings(empty, sheet.takeOpened() orelse return error.NothingOpened);

    // A folder with other things in it: a new project INSIDE it, never over it.
    try sandbox.dir.createDirPath(std.testing.io, "documents");
    try sandbox.dir.writeFile(std.testing.io, .{ .sub_path = "documents/notes.txt", .data = "mine" });
    const documents = try std.fs.path.join(testing.allocator, &.{ root, "documents" });
    defer testing.allocator.free(documents);
    sheet.openPath(documents);
    try testing.expect(std.mem.indexOf(u8, sheet.status.?.text, "not a zigame project") != null);
    try testing.expectEqualStrings("Make a new project inside it", sheet.offer.?.label());
    sheet.acceptOffer();
    try testing.expectEqual(@as(?[]const u8, null), sheet.fixed_folder);
    try testing.expectEqualStrings(documents, sheet.locationText());
    // A name whose folder is already there with things in it is refused too.
    try sandbox.dir.createDirPath(std.testing.io, "documents/Taken");
    try sandbox.dir.writeFile(std.testing.io, .{ .sub_path = "documents/Taken/mine.txt", .data = "mine" });
    welcome.setBuffer(&sheet.name_buffer, "Taken");
    sheet.createProject();
    try testing.expect(std.mem.indexOf(u8, sheet.status.?.text, "already has files in it") != null);
    try testing.expectEqual(@as(?[]const u8, null), sheet.opened);

    // A file is not a folder.
    const notes = try std.fs.path.join(testing.allocator, &.{ documents, "notes.txt" });
    defer testing.allocator.free(notes);
    sheet.openPath(notes);
    try testing.expect(std.mem.indexOf(u8, sheet.status.?.text, "is a file, not a folder") != null);
    try testing.expectEqual(@as(?welcome.Offer, null), sheet.offer);

    // A folder that filled up after it was picked is refused, not written into.
    try sandbox.dir.createDirPath(std.testing.io, "was-empty");
    const was_empty = try std.fs.path.join(testing.allocator, &.{ root, "was-empty" });
    defer testing.allocator.free(was_empty);
    sheet.openPath(was_empty);
    sheet.acceptOffer();
    try sandbox.dir.writeFile(std.testing.io, .{ .sub_path = "was-empty/later.txt", .data = "x" });
    sheet.createProject();
    try testing.expect(sheet.status.?.is_error);
    try testing.expect(!welcome.isProject(testing.allocator, std.testing.io, was_empty));
}

test "a project that moved is found again by picking the folder it moved to" {
    var sandbox = std.testing.tmpDir(.{});
    defer sandbox.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try sandbox.dir.realPath(std.testing.io, &path_buffer)];
    const file = try std.fs.path.join(testing.allocator, &.{ root, "recent.json" });
    defer testing.allocator.free(file);
    const old_place = try std.fs.path.join(testing.allocator, &.{ root, "old", "Moved" });
    defer testing.allocator.free(old_place);
    const new_place = try std.fs.path.join(testing.allocator, &.{ root, "new", "Moved" });
    defer testing.allocator.free(new_place);
    try sandbox.dir.createDirPath(std.testing.io, "new/Moved");
    try sandbox.dir.writeFile(std.testing.io, .{ .sub_path = "new/Moved/project.json", .data = "{\"name\":\"Moved\"}" });
    try sandbox.dir.createDirPath(std.testing.io, "elsewhere");

    var recorder: welcome.Recorder = .{};
    var sheet = Welcome.init(testing.allocator, std.testing.io, .{
        .create = .{ .git = false },
        .recent_file = file,
        .home = fixture_home,
        .desktop = recorder.desktop(),
        .page = .home,
    });
    defer sheet.deinit();
    try sheet.recent.touch(.{ .path = old_place, .name = "Moved", .opened_at = 5 });
    try recent.saveFile(&sheet.recent, testing.allocator, std.testing.io, file);
    sheet.reload();
    try testing.expectEqual(welcome.Found.missing, sheet.rows[0].found);

    // The picker starts where the project used to be, as near as still exists.
    sheet.pick(.{ .locate = 0 });
    try testing.expectEqualStrings(root, recorder.lastStart().?);
    // A folder that is not a project is refused, and the row stays as it was.
    const elsewhere = try std.fs.path.join(testing.allocator, &.{ root, "elsewhere" });
    defer testing.allocator.free(elsewhere);
    sheet.answer(.{ .picked = elsewhere });
    try testing.expect(sheet.status.?.is_error);
    try testing.expectEqual(welcome.Found.missing, sheet.rows[0].found);

    sheet.pick(.{ .locate = 0 });
    sheet.answer(.{ .picked = new_place });
    try testing.expectEqual(welcome.Found.present, sheet.rows[0].found);
    try testing.expectEqualStrings(new_place, sheet.rows[0].entry.path);
    try testing.expectEqual(@as(usize, 0), sheet.goneCount());

    var saved = recent.loadFile(testing.allocator, std.testing.io, file);
    defer saved.deinit();
    try testing.expectEqual(@as(usize, 1), saved.items().len);
    try testing.expectEqualStrings(new_place, saved.items()[0].path);

    sheet.openRecent(0);
    try testing.expectEqualStrings(new_place, sheet.takeOpened() orelse return error.NothingOpened);
}

test "New project and Examples are pages under the actions, and Esc goes back" {
    const fit = try Fit.open(sizes[3], try fixtureSheet(4, 0, .{}));
    defer fit.close();
    fit.harness.drawn = true;
    const sheet = &fit.scene.sheet;
    try click(&fit.harness, &fit.scene, welcome.tags.new_project);
    try fit.settle(14);
    try testing.expectEqual(welcome.Page.new_project, sheet.page);
    // Create is on screen at the smallest window, with the gallery scrolling
    // inside its own box above it.
    _ = try onScreen(&fit.harness, &fit.scene, welcome.tags.create);
    _ = try onScreen(&fit.harness, &fit.scene, welcome.tags.browse_location);
    try expectLintClean(&fit.harness, &fit.scene, "new project, smallest");
    try writePicture(&fit.harness, "new-project-smallest");
    // The keyboard is in Name: Esc goes back all the same.
    try fit.harness.open();
    try fit.harness.pressKey(.escape);
    fit.scene.draw();
    try fit.harness.close();
    try fit.settle(14);
    try testing.expectEqual(welcome.Page.home, sheet.page);

    // At the smallest the examples' gallery starts on screen and scrolls; a
    // whole card is on screen from 1280x720 at 175 % up.
    try click(&fit.harness, &fit.scene, welcome.tags.examples);
    try fit.settle(14);
    try testing.expectEqual(welcome.Page.examples, sheet.page);
    _ = try onScreen(&fit.harness, &fit.scene, welcome.tags.back);
    const gallery = (try tagNow(&fit.harness, &fit.scene, welcome.tags.gallery)) orelse return error.TagNotFound;
    try testing.expect(gallery.visible and gallery.rect.y + layout.control_height * fit.harness.scale <= @as(f32, @floatFromInt(fit.harness.height)));
    try expectLintClean(&fit.harness, &fit.scene, "examples, smallest");
    try writePicture(&fit.harness, "examples-smallest");
    try click(&fit.harness, &fit.scene, welcome.tags.back);
    try fit.settle(14);
    try testing.expectEqual(welcome.Page.home, sheet.page);

    for (sizes[0..3]) |size| {
        const wide = try Fit.open(size, try fixtureSheet(4, 0, .{}));
        defer wide.close();
        try click(&wide.harness, &wide.scene, welcome.tags.examples);
        try wide.settle(14);
        _ = onScreen(&wide.harness, &wide.scene, welcome.example_tags[0]) catch |err| {
            std.debug.print("at {s}\n", .{size.name});
            return err;
        };
        _ = try onScreen(&wide.harness, &wide.scene, welcome.tags.open_folder);
    }
}

test "a page chosen on the first screen fades in" {
    const fit = try Fit.open(sizes[2], try fixtureSheet(4, 0, .{}));
    defer fit.close();
    fit.harness.drawn = true;
    fit.harness.motion = true;
    try fit.settle(2);
    try click(&fit.harness, &fit.scene, welcome.tags.new_project);
    // The design system's `normal` is 12 frames.
    var pictures: [20][]u8 = undefined;
    try fit.harness.film(testing.allocator, &fit.scene, &pictures);
    defer for (pictures) |pixels| testing.allocator.free(pixels);
    try fit.harness.expectFadesIn(&pictures, try onScreen(&fit.harness, &fit.scene, welcome.tags.create));
}

/// The line under New project's fields that says where Create puts the
/// project: one label on one line, its words no wider than the room it is
/// given (so nothing is cut off its end), ending in `end`; `whole`, when
/// given, is the line exactly.
fn expectCreatesLine(harness: *harness_mod.Harness, scene: anytype, end: []const u8, whole: ?[]const u8) !void {
    var dump = try ui_dump.captureUi(testing.allocator, harness, scene, .{ .pane = .welcome, .scale = harness.scale });
    defer dump.deinit();
    var lines: usize = 0;
    for (dump.frame.widgets) |widget| {
        if (!widget.visible or !std.mem.startsWith(u8, widget.text, "Creates ")) continue;
        lines += 1;
        try harness.open();
        const natural = ds.font(ds.tokens.current.font_size_md).textSize(widget.text);
        scene.draw();
        try harness.close();
        if (!std.mem.endsWith(u8, widget.text, end) or widget.content.w < natural.w - 0.001 or widget.content.h > natural.h + 0.5) {
            std.debug.print("the Creates line \"{s}\" needs {d:.2} x {d:.2} and is given {d:.2} x {d:.2}\n", .{ widget.text, natural.w, natural.h, widget.content.w, widget.content.h });
            return error.CreatesLineCut;
        }
        if (whole) |expected| try testing.expectEqualStrings(expected, widget.text);
    }
    try testing.expectEqual(@as(usize, 1), lines);
}

test "the Creates line stays one line ending in the new folder's name however long the home or the location, and the cards under it stay put" {
    // A home or a location far longer than the line: a test runner's own home,
    // a projects folder deep in a shared drive. The line wrapped onto a second
    // line and pushed the cards down, or was cut at its end, which is the very
    // folder it names.
    const long_home = "/home/a-long-folder-name-the-home-sits-under/a-second-long-folder-under-it/a-third-long-folder-under-that/player";
    const long_location = "/srv/projects-kept-on-a-shared-drive/a-team-folder-inside-it/one-more-for-this-year/and-one-for-this-month/games";
    for ([_]Size{ sizes[2], sizes[0] }) |size| {
        for ([_][]const u8{ "~/zigame", long_location }) |location| {
            var made = try fixtureSheet(4, 0, .{});
            made.home_dir = long_home;
            welcome.setBuffer(&made.location_buffer, location);
            const fit = try Fit.open(size, made);
            defer fit.close();
            try click(&fit.harness, &fit.scene, welcome.tags.new_project);
            try fit.settle(14);
            const before = ((try tagNow(&fit.harness, &fit.scene, welcome.template_tags[0])) orelse return error.NoTemplateCard).rect;
            welcome.setBuffer(&fit.scene.sheet.name_buffer, "Pong");
            try fit.settle(6);
            const after = ((try tagNow(&fit.harness, &fit.scene, welcome.template_tags[0])) orelse return error.NoTemplateCard).rect;
            // Under the home it is written from `~`, whatever the home is: the
            // line, and the dump that reads it, are the same on every machine.
            const sep = std.fs.path.sep_str;
            const whole: ?[]const u8 = if (location.len < long_location.len) "Creates ~" ++ sep ++ "zigame" ++ sep ++ "Pong" else null;
            expectCreatesLine(&fit.harness, &fit.scene, "Pong", whole) catch |err| {
                std.debug.print("at {s}, location {s}\n", .{ size.name, location });
                return err;
            };
            if (before.y != after.y) {
                std.debug.print("at {s}, location {s}: the first template card moved from y {d:.2} to {d:.2} when a name was typed\n", .{ size.name, location, before.y, after.y });
                return error.CardsMoved;
            }
        }
    }
}

/// One unit of width a character, for `elideMiddle` without a font.
const CharWidth = struct {
    pub fn of(_: CharWidth, text: []const u8) f32 {
        return @floatFromInt(std.unicode.utf8CountCodepoints(text) catch text.len);
    }
};

test "a line too long for its room loses its middle: where the path starts and the folder it ends in stay" {
    const elide = welcome_pages.elideMiddle;
    var buffer: [128]u8 = undefined;
    const line = "Creates /srv/projects/games/kept/Pong";
    const keep = "Creates ".len + welcome_pages.rootLength("/srv/projects/games/kept/Pong");
    // It fits: as it is.
    try testing.expectEqualStrings(line, elide(&buffer, line, keep, 100, CharWidth{}));
    // Too long: the head and as much of the end as fits.
    try testing.expectEqualStrings("Creates /…games/kept/Pong", elide(&buffer, line, keep, 25, CharWidth{}));
    // Not even the head fits: the end alone.
    try testing.expectEqualStrings("…pt/Pong", elide(&buffer, line, keep, 8, CharWidth{}));
    // Nothing fits: the folder, for the label to cut.
    try testing.expectEqualStrings("…Pong", elide(&buffer, line, keep, 0.5, CharWidth{}));
    // A cut never splits a character.
    try testing.expectEqualStrings("Creates /…é/Pong", elide(&buffer, "Creates /srv/jeux-été/Pong", keep, 16, CharWidth{}));
    // A buffer too small for the cut gives the line back.
    try testing.expectEqualStrings(line, elide(buffer[0..8], line, keep, 25, CharWidth{}));
    // Where a path is rooted.
    try testing.expectEqual(@as(usize, 2), welcome_pages.rootLength("~/zigame"));
    try testing.expectEqual(@as(usize, 3), welcome_pages.rootLength("D:\\Games"));
    try testing.expectEqual(@as(usize, 1), welcome_pages.rootLength("/srv"));
    try testing.expectEqual(@as(usize, 0), welcome_pages.rootLength("games/pong"));
}

test "Tab reaches Open folder…, a recent row and its remove button, and Enter on the row opens it" {
    const fit = try Fit.open(sizes[2], try fixtureSheet(4, 2, .{}));
    defer fit.close();
    const sheet = &fit.scene.sheet;
    const wanted = [_][]const u8{ welcome.tags.open_folder, welcome_recent.row_tags[0], welcome_recent.remove_tags[0] };
    for (wanted) |name| {
        const target = (try tagNow(&fit.harness, &fit.scene, name)) orelse return error.TagNotFound;
        var steps: usize = 0;
        while (true) : (steps += 1) {
            if (steps > 60) {
                std.debug.print("Tab never reached {s}\n", .{name});
                return error.NeverReached;
            }
            try fit.harness.open();
            const focused = dvui.focusedWidgetId();
            fit.scene.draw();
            try fit.harness.close();
            if (focused != null and focused.? == target.id) break;
            try fit.harness.open();
            try fit.harness.pressKey(.tab);
            fit.scene.draw();
            try fit.harness.close();
        }
    }
    // Back to the row (Shift+Tab) and Enter opens it.
    try fit.harness.open();
    try fit.harness.pressKeyMod(.tab, .lshift);
    fit.scene.draw();
    try fit.harness.close();
    try fit.harness.open();
    try fit.harness.pressKey(.enter);
    fit.scene.draw();
    try fit.harness.close();
    try fit.settle(2);
    try testing.expectEqualStrings(sheet.rows[0].entry.path, sheet.takeOpened() orelse return error.NothingOpened);
}
