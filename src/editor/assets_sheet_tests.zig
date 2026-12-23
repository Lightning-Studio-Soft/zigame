const std = @import("std");
const assets_sheet = @import("assets_sheet.zig");
const preview_pane = @import("preview_pane.zig");
const git_mod = @import("../history/git.zig");
const ops_mod = @import("../ops/ops.zig");
const program_path = @import("../util/program_path.zig");
const ui_dump = @import("ui_dump.zig");

const Project = ops_mod.Project;
const Session = ops_mod.Session;

const Row = assets_sheet.Row;

fn row(path: []const u8, kind: @import("../ops/api.zig").AssetKind, bytes: u64, used_by: u32) Row {
    var made: Row = .{ .kind = kind, .bytes = bytes, .used_by = used_by };
    @memcpy(made.path_buffer[0..path.len], path);
    made.path_len = path.len;
    return made;
}

fn sample() [4]Row {
    return .{
        row("assets/models/crate.glb", .model, 48_213, 1),
        row("assets/textures/crate.png", .texture, 2_048, 2),
        row("assets/sounds/coin.wav", .sound, 900, 0),
        row("assets/textures/ui/panel.png", .texture, 12_000_000, 0),
    };
}

test "a row knows its name and the folder under assets/" {
    const rows = sample();
    try std.testing.expectEqualStrings("crate.glb", rows[0].name());
    try std.testing.expectEqualStrings("models", rows[0].folder());
    try std.testing.expectEqualStrings("textures/ui", rows[3].folder());
}

test "the filter matches any part of the path, case-insensitively" {
    const rows = sample();
    try std.testing.expectEqual(@as(usize, 4), assets_sheet.visibleCount(&rows, ""));
    try std.testing.expectEqual(@as(usize, 2), assets_sheet.visibleCount(&rows, "crate"));
    try std.testing.expectEqual(@as(usize, 2), assets_sheet.visibleCount(&rows, "CRATE"));
    try std.testing.expectEqual(@as(usize, 2), assets_sheet.visibleCount(&rows, "textures"));
    try std.testing.expectEqual(@as(usize, 0), assets_sheet.visibleCount(&rows, "nothing"));
    // Whitespace alone is not a filter — a field a person tabbed through must
    // not empty the list.
    try std.testing.expectEqual(@as(usize, 4), assets_sheet.visibleCount(&rows, "   "));
}

test "\"unused\" is the one word the filter treats as a question" {
    const rows = sample();
    try std.testing.expectEqual(@as(usize, 2), assets_sheet.visibleCount(&rows, "unused"));
    try std.testing.expectEqual(@as(usize, 2), assets_sheet.unusedCount(&rows));
    const first = assets_sheet.visibleAt(&rows, "unused", 0) orelse return error.NoRow;
    try std.testing.expectEqualStrings("coin.wav", first.name());
}

test "the cursor clamps at both ends rather than wrapping" {
    try std.testing.expectEqual(@as(usize, 1), assets_sheet.moveCursor(0, 4, 1));
    try std.testing.expectEqual(@as(usize, 0), assets_sheet.moveCursor(0, 4, -1));
    try std.testing.expectEqual(@as(usize, 3), assets_sheet.moveCursor(3, 4, 1));
    try std.testing.expectEqual(@as(usize, 3), assets_sheet.moveCursor(0, 4, 99));
    // An empty list has no cursor to move.
    try std.testing.expectEqual(@as(usize, 0), assets_sheet.moveCursor(2, 0, 1));
}

test "a size reads the way a file manager writes it" {
    var buffer: [assets_sheet.max_size_text]u8 = undefined;
    try std.testing.expectEqualStrings("0 B", assets_sheet.sizeText(&buffer, 0));
    try std.testing.expectEqualStrings("999 B", assets_sheet.sizeText(&buffer, 999));
    try std.testing.expectEqualStrings("1.0 kB", assets_sheet.sizeText(&buffer, 1000));
    try std.testing.expectEqualStrings("2.0 kB", assets_sheet.sizeText(&buffer, 2048));
    try std.testing.expectEqualStrings("48 kB", assets_sheet.sizeText(&buffer, 48_213));
    try std.testing.expectEqualStrings("12 MB", assets_sheet.sizeText(&buffer, 12_000_000));
    try std.testing.expectEqualStrings("1.5 GB", assets_sheet.sizeText(&buffer, 1_500_000_000));
}

test "the users column says a word for zero, not a digit" {
    var buffer: [assets_sheet.max_users_text]u8 = undefined;
    try std.testing.expectEqualStrings("unused", assets_sheet.usersText(&buffer, 0));
    try std.testing.expectEqualStrings("1 user", assets_sheet.usersText(&buffer, 1));
    try std.testing.expectEqualStrings("7 users", assets_sheet.usersText(&buffer, 7));
}

test "every kind has an icon of its own" {
    const kinds = [_]@import("../ops/api.zig").AssetKind{ .texture, .model, .sound, .font, .material, .other };
    for (kinds, 0..) |kind, index| {
        const icon = assets_sheet.kindIcon(kind);
        try std.testing.expect(icon.len > 0);
        for (kinds[index + 1 ..]) |other| {
            try std.testing.expect(!std.mem.eql(u8, icon, assets_sheet.kindIcon(other)));
        }
    }
}

test "the sheet's filter text is what was typed, trimmed" {
    var sheet: assets_sheet.AssetsSheet = .{};
    defer sheet.deinit();
    @memcpy(sheet.filter[0..7], "crate  ");
    try std.testing.expectEqualStrings("crate", sheet.filterText());
}

test "a row says where its file is named, and says maybe where a name is only put together" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    for ([_][]const u8{ "assets/levels/one.png", "assets/hop.wav", "assets/the/folder/of/a/kit/whose/name/is/longer/than/a/row/old.png" }) |file| {
        try session.project.writeFile(file, "a");
    }
    try session.project.writeFile("scripts/a.lua", "\nload(\"assets/levels/\" .. name)\nplay(\"assets/hop.wav\")\n");

    var run = try ui_dump.Run.open(allocator, session, .preview, 1, .rest);
    defer run.deinit();
    run.scene.preview.openAssets("");
    try run.settle(ui_dump.Run.settle_frames);
    var dump = try ui_dump.captureUi(allocator, &run.harness, run.scene, .{ .pane = .shell, .scale = 1 });
    defer dump.deinit();
    for ([_][]const u8{
        "levels \u{b7} 1 B \u{b7} may be used \u{b7} scripts/a.lua:2",
        " \u{b7} 1 user \u{b7} scripts/a.lua:3",
        "the/folder/of/a/kit/whose/name/is/longer/than/a/row \u{b7} 1 B \u{b7} unused",
    }) |detail| {
        errdefer std.debug.print("no row says \"{s}\"\n", .{detail});
        const found = for (dump.frame.widgets) |*widget| {
            if (std.mem.endsWith(u8, widget.text, detail)) break true;
        } else false;
        try std.testing.expect(found);
    }
}

test "Delete unused takes what nothing uses and leaves the rest, a picture only the unsaved scene wears too" {
    const allocator = std.testing.allocator;
    var game = try @import("../ops/file_use_doors_tests.zig").Game.init(true);
    defer game.deinit();
    var sheet: assets_sheet.AssetsSheet = .{};
    defer sheet.deinit();
    sheet.refresh(game.session, allocator);
    // Nothing names the two lists of pictures either.
    try std.testing.expectEqual(@as(u32, 3), sheet.deleteUnused(game.session, allocator));
    try game.expectOnlyIdleGone();
}

/// A project with a sound in it that nothing plays, added since its last version.
const Unused = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    const sound = "assets/sounds/hum.wav";
    const bytes = "RIFF, more or less";

    fn init(git: bool) !Unused {
        const allocator = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
        defer allocator.free(dir);
        const root = try std.fs.path.join(allocator, &.{ dir, "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = git });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const self: Unused = .{ .tmp = tmp, .root = root, .session = session };
        try self.tmp.dir.createDirPath(std.testing.io, "proj/assets/sounds");
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "proj/" ++ sound, .data = bytes });
        return self;
    }

    fn deinit(self: *Unused) void {
        self.session.deinit();
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn has(self: *const Unused) bool {
        self.tmp.dir.access(std.testing.io, "proj/" ++ sound, .{}) catch return false;
        return true;
    }
};

test "the question before Delete unused is read to its end" {
    const allocator = std.testing.allocator;
    var project: Unused = try .init(false);
    defer project.deinit();
    try project.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "proj/assets/sounds/rain.wav", .data = Unused.bytes });
    for ([_]f32{ 1, 1.75 }) |scale| {
        var run = try ui_dump.Run.open(allocator, project.session, .preview, scale, .rest);
        defer run.deinit();
        run.scene.preview.openAssets("");
        run.scene.preview.assets.confirming = true;
        try run.settle(ui_dump.Run.settle_frames);
        const window = run.harness.window();
        const question = window.tags.get(assets_sheet.question_tag) orelse return error.NoQuestion;
        const asked = window.min_sizes.get(question.id) orelse return error.NoSize;
        try std.testing.expect(asked.w <= question.rect.w / scale);
    }
}

test "Delete unused saves a version first: a file that was in none is brought back by Undo" {
    const allocator = std.testing.allocator;
    if (try program_path.find(allocator, std.testing.io, "git")) |git| allocator.free(git) else return error.SkipZigTest;
    var project: Unused = try .init(true);
    defer project.deinit();
    var sheet: assets_sheet.AssetsSheet = .{};
    defer sheet.deinit();
    sheet.show(project.session, allocator, "unused");
    try std.testing.expectEqual(1, sheet.deleteUnused(project.session, allocator));
    try std.testing.expect(!project.has());
    // What the pane does with it.
    preview_pane.commitDirectEdit(project.session, allocator, "Deleted 1 unused asset(s)");

    const undone = try project.session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undone);
    try std.testing.expectEqualStrings("Deleted 1 unused asset(s)", undone.caption());
    const back = try project.tmp.dir.readFileAlloc(std.testing.io, "proj/" ++ Unused.sound, allocator, .limited(1024));
    defer allocator.free(back);
    try std.testing.expectEqualStrings(Unused.bytes, back);
}

test "Delete unused keeps a file that git ignores: Undo could not bring it back" {
    const allocator = std.testing.allocator;
    if (try program_path.find(allocator, std.testing.io, "git")) |git| allocator.free(git) else return error.SkipZigTest;
    var project: Unused = try .init(true);
    defer project.deinit();
    const dir = project.tmp.dir;
    // The big files a picture is painted in, which many keep out of git.
    const painting = "proj/assets/source/hero.psd";
    try dir.createDirPath(std.testing.io, "proj/assets/source");
    try dir.writeFile(std.testing.io, .{ .sub_path = painting, .data = Unused.bytes });
    const lines = try dir.readFileAlloc(std.testing.io, "proj/.gitignore", allocator, .limited(4096));
    defer allocator.free(lines);
    const longer = try std.mem.concat(allocator, u8, &.{ lines, "\n*.psd\n" });
    defer allocator.free(longer);
    try dir.writeFile(std.testing.io, .{ .sub_path = "proj/.gitignore", .data = longer });

    var sheet: assets_sheet.AssetsSheet = .{};
    defer sheet.deinit();
    sheet.show(project.session, allocator, "unused");
    const deleted = sheet.deleteUnused(project.session, allocator);
    dir.access(std.testing.io, painting, .{}) catch return error.GoneForGood;
    try std.testing.expectEqual(1, deleted);
    try std.testing.expect(!project.has());
    try std.testing.expectEqualStrings("Deleted 1; kept 1 that Undo could not bring back", sheet.notice_text());
}

test "Delete unused keeps the files of a repository inside the project's" {
    const allocator = std.testing.allocator;
    if (try program_path.find(allocator, std.testing.io, "git")) |git| allocator.free(git) else return error.SkipZigTest;
    var project: Unused = try .init(true);
    defer project.deinit();
    const dir = project.tmp.dir;
    const kit = "proj/assets/kit/";
    try dir.createDirPath(std.testing.io, kit);
    try dir.writeFile(std.testing.io, .{ .sub_path = kit ++ "rain.wav", .data = Unused.bytes });
    const root = try std.fs.path.join(allocator, &.{ project.root, "assets", "kit" });
    defer allocator.free(root);
    var repository: git_mod.Runner = .{ .io = std.testing.io, .root = root };
    for ([_][]const []const u8{ &.{ "init", "-q" }, &.{ "add", "-A" }, &.{ "commit", "-q", "-m", "a kit" } }) |args| {
        try std.testing.expect(try repository.succeeds(allocator, args));
    }

    var sheet: assets_sheet.AssetsSheet = .{};
    defer sheet.deinit();
    sheet.show(project.session, allocator, "unused");
    const deleted = sheet.deleteUnused(project.session, allocator);
    // Its history too: `HEAD` is a file nothing points at.
    for ([_][]const u8{ kit ++ "rain.wav", kit ++ ".git/HEAD" }) |path| {
        dir.access(std.testing.io, path, .{}) catch return error.GoneForGood;
    }
    try std.testing.expectEqual(1, deleted);
    try std.testing.expect(!project.has());
}

test "Delete unused deletes nothing where no version can be saved" {
    const allocator = std.testing.allocator;
    var project: Unused = try .init(false);
    defer project.deinit();
    var sheet: assets_sheet.AssetsSheet = .{};
    defer sheet.deinit();
    sheet.show(project.session, allocator, "unused");
    try std.testing.expectEqual(0, sheet.deleteUnused(project.session, allocator));
    try std.testing.expect(project.has());
    try std.testing.expectEqualStrings("Nothing was deleted: no version could be saved first", sheet.notice_text());
}

test "Re-import is exactly what a hot reload does: the mixer rebuilds a sound playing the file too" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();

    const clip = try std.fs.path.join(allocator, &.{ root, "assets", "sounds", "hum.wav" });
    defer allocator.free(clip);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(clip).?);
    try @import("../audio/audio.zig").wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 0.5, 220);
    const speaker = try session.ops().spawn(.{ .name = "Speaker", .components_json =
        \\{"AudioSource":{"clip":"assets/sounds/hum.wav","looping":true}}
    });
    session.tick(ops_mod.Session.fixed_dt);
    const engine = session.audio orelse return error.NoAudio;
    try std.testing.expect(engine.hasSound(speaker));

    // The sheet's button: whatever the engine derived from the file goes —
    // the renderer's copy, a collider's geometry and, here, the sound — and
    // the next frame builds it again from disk.
    var sheet: assets_sheet.AssetsSheet = .{};
    defer sheet.deinit();
    sheet.reimport(session, allocator, "assets/sounds/hum.wav");
    try std.testing.expect(!engine.hasSound(speaker));
    session.tick(ops_mod.Session.fixed_dt);
    try std.testing.expect(engine.hasSound(speaker));
}
