//! **The first screen of somebody who has never opened a project**: one button makes a
//! game, with no form before it, and Enter is enough. It fits every window, says where
//! the game goes, and a folder it can't write in is a sentence with a way on.
const std = @import("std");
const dvui = @import("dvui");
const welcome = @import("welcome.zig");
const project_mod = @import("../project/project.zig");
const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");
const title_bar = @import("title_bar.zig");
const Shell = @import("shell.zig").Shell;

const testing = std.testing;
const Welcome = welcome.Welcome;

/// The first screen at one window size, with its projects folder in a scratch folder.
const First = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    harness: harness_mod.Harness,
    scene: ui_dump.WelcomeScene,

    fn open(width: f32, height: f32, scale: f32) !*First {
        const first = try testing.allocator.create(First);
        errdefer testing.allocator.destroy(first);
        first.tmp = std.testing.tmpDir(.{});
        errdefer first.tmp.cleanup();
        first.root = try first.tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(first.root);
        first.harness = try harness_mod.openShared(
            testing.allocator,
            @intFromFloat(@round(width * scale)),
            @intFromFloat(@round((height - title_bar.height) * scale)),
        );
        first.harness.scale = scale;
        first.harness.fixed_clock = true;
        first.scene = ui_dump.WelcomeScene.init(testing.allocator);
        first.scene.sheet.deinit();
        first.scene.sheet = Welcome.init(testing.allocator, std.testing.io, .{
            .create = .{ .git = false },
            .recent_file = ui_dump.WelcomeScene.no_recent_file,
            .location = first.root,
            .home = first.root,
        });
        first.scene.sheet.shown_version = ui_dump.WelcomeScene.fixed_version;
        try first.harness.settle(&first.scene, ui_dump.Run.settle_frames);
        return first;
    }

    fn close(first: *First) void {
        first.scene.deinit();
        first.harness.deinit();
        testing.allocator.free(first.root);
        first.tmp.cleanup();
        testing.allocator.destroy(first);
    }

    fn press(first: *First, key: dvui.enums.Key) !void {
        try first.harness.open();
        try first.harness.pressKey(key);
        first.scene.draw();
        try first.harness.close();
        try first.harness.settle(&first.scene, 2);
    }

    /// Whether the words are drawn whole on the screen.
    fn says(first: *First, words: []const u8) !bool {
        var dump = try ui_dump.captureUi(testing.allocator, &first.harness, &first.scene, .{ .pane = .welcome, .scale = first.harness.scale });
        defer dump.deinit();
        for (dump.frame.widgets) |widget| {
            if (widget.visible and std.mem.indexOf(u8, widget.text, words) != null) return true;
        }
        return false;
    }
};

/// The manifest's name of the project at `path`.
fn nameOf(path: []const u8, buffer: []u8) ![]const u8 {
    var project = try project_mod.Project.open(testing.allocator, path);
    defer project.deinit();
    const name = project.manifest().name;
    @memcpy(buffer[0..name.len], name);
    return buffer[0..name.len];
}

test "with nothing opened yet, Enter makes a game and opens it: no form, no name" {
    const first = try First.open(1280, 720, 1);
    defer first.close();
    try testing.expectEqual(welcome.Page.home, first.scene.sheet.page);
    try testing.expect(try first.says("Make your first game"));
    try testing.expect(try first.says("It is saved in"));
    try first.press(.enter);
    const opened = first.scene.sheet.takeOpened() orelse return error.NothingOpened;
    try testing.expect(std.mem.endsWith(u8, opened, "My-First-Game"));
    try testing.expect(welcome.isProject(testing.allocator, std.testing.io, opened));
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("My First Game", try nameOf(opened, &buffer));
}

test "a folder of that name that is there already is left alone: the game becomes the second" {
    const first = try First.open(1280, 720, 1);
    defer first.close();
    try first.tmp.dir.createDirPath(std.testing.io, "My-First-Game");
    try first.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "My-First-Game/notes.txt", .data = "mine" });
    try first.press(.enter);
    const opened = first.scene.sheet.takeOpened() orelse return error.NothingOpened;
    try testing.expect(std.mem.endsWith(u8, opened, "My-First-Game-2"));
    try testing.expectError(error.FileNotFound, first.tmp.dir.access(std.testing.io, "My-First-Game/project.json", .{}));
}

test "a folder that can't be written in is said in plain words, with the way on" {
    const first = try First.open(1280, 720, 1);
    defer first.close();
    // A file where the projects folder should be: no system can make a folder in it.
    try first.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "taken", .data = "a file" });
    const taken = try std.fs.path.join(testing.allocator, &.{ first.root, "taken" });
    defer testing.allocator.free(taken);
    @memset(&first.scene.sheet.location_buffer, 0);
    @memcpy(first.scene.sheet.location_buffer[0..taken.len], taken);
    first.scene.sheet.first_game = null;
    try first.press(.enter);
    try testing.expectEqual(@as(?[]const u8, null), first.scene.sheet.takeOpened());
    const status = first.scene.sheet.status orelse return error.NothingSaid;
    try testing.expect(status.is_error);
    try testing.expect(std.mem.startsWith(u8, status.text, "zigame could not write in "));
    try testing.expect(std.mem.endsWith(u8, status.text, "Choose another folder with New project."));
    try testing.expect(try first.says("Choose another folder with New project."));
}

test "the first screen fits every window with nothing to scroll, and its layout is clean" {
    const sizes = [_][3]f32{
        .{ 1280, 720, 1 },
        .{ 1280.0 / 1.75, 720.0 / 1.75, 1.75 },
        .{ Shell.min_window_width, Shell.min_window_height, 1 },
        .{ Shell.min_window_width, Shell.min_window_height, 1.75 },
    };
    for (sizes) |size| {
        const first = try First.open(size[0], size[1], size[2]);
        defer first.close();
        const least: f32 = @round(24 * size[2]);
        for ([_][]const u8{ welcome.tags.first_game, welcome.tags.new_project, welcome.tags.open_folder, welcome.tags.examples }) |tag| {
            try first.harness.open();
            const found = dvui.tagGet(tag) orelse return error.TagNotFound;
            first.scene.draw();
            try first.harness.close();
            errdefer std.debug.print("{s} at {d}x{d}@{d}: {any}\n", .{ tag, size[0], size[1], size[2], found.rect });
            try testing.expect(found.visible);
            try testing.expect(found.rect.y + found.rect.h <= @as(f32, @floatFromInt(first.harness.height)) + 0.5);
            try testing.expect(found.rect.x + found.rect.w <= @as(f32, @floatFromInt(first.harness.width)) + 0.5);
            try testing.expect(found.rect.h >= least);
        }
        var dump = try ui_dump.captureUi(testing.allocator, &first.harness, &first.scene, .{ .pane = .welcome, .scale = size[2] });
        defer dump.deinit();
        var findings = try dump.lint(testing.allocator, .{});
        defer findings.deinit();
        for (findings.items) |finding| {
            std.debug.print("first screen {d}x{d}@{d}: {s}:{d} {s}: {s}\n", .{ size[0], size[1], size[2], finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        try testing.expectEqual(@as(usize, 0), findings.items.len);
    }
}

test "New project keeps its form, and Back returns to the first game's button" {
    const first = try First.open(1280, 720, 1);
    defer first.close();
    first.scene.sheet.goTo(.new_project);
    try first.harness.settle(&first.scene, 6);
    try testing.expect(try first.says("Creates a new folder in"));
    try testing.expect(!try first.says("Make your first game"));
    try first.press(.escape);
    try testing.expectEqual(welcome.Page.home, first.scene.sheet.page);
    try testing.expect(try first.says("Make your first game"));
}
