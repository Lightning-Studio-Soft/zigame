const std = @import("std");
const assets_sheet = @import("assets_sheet.zig");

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
    const ops_mod = @import("../ops/ops.zig");
    const ui_dump = @import("ui_dump.zig");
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
    var dump = try ui_dump.captureUi(allocator, &run.harness, &run.scene, .{ .pane = .shell, .scale = 1 });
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

test "Re-import is exactly what a hot reload does: the mixer rebuilds a sound playing the file too" {
    const allocator = std.testing.allocator;
    const ops_mod = @import("../ops/ops.zig");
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
