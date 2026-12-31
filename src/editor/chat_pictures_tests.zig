//! **Pictures side by side in the chat** (`chat_pictures.zig`), on the live
//! chat pane at 1.0 and 1.75: a turn that steps and looks fifteen times is one
//! card and one strip, one result with several pictures lays them out the same
//! way, so does a reply; each has its few words under it, a click enlarges one
//! and the arrow keys go to the next. Every event is folded in by hand.
const std = @import("std");
const dvui = @import("dvui");
const agent_api = @import("../agent/api.zig");
const png = @import("../image/png.zig");
const chat_log = @import("chat_log.zig");
const chat_pictures = @import("chat_pictures.zig");
const conversation = @import("conversation.zig");
const document_sheet = @import("document_sheet.zig");
const harness_mod = @import("pane_test_harness.zig");
const review_pictures = @import("review_pictures.zig");
const ui_lint = @import("ui_lint.zig");
const viewers = @import("chat_viewers_tests.zig");

const Fixture = viewers.Fixture;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const scales = [_]f32{ 1, 1.75 };

/// A picture `width` by `height`, its colour by `shade`, as a PNG file's bytes.
fn pictureFile(width: u32, height: u32, shade: u8) ![]u8 {
    const rgba = try allocator.alloc(u8, width * height * 4);
    defer allocator.free(rgba);
    for (0..height) |row| for (0..width) |column| {
        const at = (row * width + column) * 4;
        // A horizon, so a picture is seen to be upright and whole.
        const ground = row * 5 > height * 3;
        rgba[at..][0..4].* = if (ground)
            .{ 70, @intCast(110 + column * 60 / width), shade / 2, 255 }
        else
            .{ shade, @intCast(150 + row * 80 / height), 235, 255 };
    };
    return png.encodeRgba(allocator, width, height, rgba);
}

/// `logical` px at `scale`: the same room at every scale.
fn scaled(logical: u32, scale: f32) u32 {
    return @intFromFloat(@round(@as(f32, @floatFromInt(logical)) * scale));
}

/// Pictures of a few shapes, freed together.
const Shots = struct {
    files: [4][]u8,

    fn init() !Shots {
        return .{ .files = .{
            try pictureFile(640, 360, 200),
            try pictureFile(640, 360, 90),
            try pictureFile(360, 640, 140),
            try pictureFile(400, 300, 40),
        } };
    }

    fn deinit(self: *Shots) void {
        for (self.files) |file| allocator.free(file);
    }
};

/// `count` times a `step` and a `screenshot`, as the agent plays and looks.
fn stepAndLook(fixture: *Fixture, shots: *const Shots, count: usize) !void {
    for (0..count) |turn| {
        const step_id = try fixture.pane.convo.ownFmt("step-{d}", .{turn});
        const shot_id = try fixture.pane.convo.ownFmt("shot-{d}", .{turn});
        const frame = 30 * (turn + 1);
        try fixture.fold(.{ .tool_use = .{ .id = step_id, .name = "mcp__zigame__step", .input_json = "{\"frames\":30}" } });
        try fixture.fold(.{ .tool_result = .{ .tool_use_id = step_id, .content = "Stepped 30 frame(s); play state: paused.", .is_error = false } });
        try fixture.fold(.{ .tool_use = .{ .id = shot_id, .name = "mcp__zigame__screenshot", .input_json = "{}" } });
        const answer = try fixture.pane.convo.ownFmt("{{\"path\":\".zigame/screenshots/17348{d:0>8}.png\",\"width\":1280,\"height\":720,\"camera\":\"game\",\"frame\":{d}}}\n[image]", .{ turn, frame });
        try fixture.fold(.{ .tool_result = .{ .tool_use_id = shot_id, .content = answer, .is_error = false, .image = shots.files[turn % 2] } });
    }
}

const Tile = struct { rect: ui_lint.Rect };

/// The tiles of every strip in view, in the order they are drawn.
fn tilesShown(harness: *harness_mod.Harness, fixture: *Fixture, out: []Tile) ![]Tile {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    var count: usize = 0;
    for (lint.dump.frame.widgets) |widget| {
        if (!widget.visible or !std.mem.endsWith(u8, widget.src_file, "picture_strip.zig")) continue;
        if (!std.mem.eql(u8, widget.name, "picture tile")) continue;
        if (count < out.len) out[count] = .{ .rect = widget.physical };
        count += 1;
    }
    return out[0..@min(count, out.len)];
}

/// How many rows of the transcript have something drawn in them.
fn rowsShown(fixture: *Fixture) usize {
    var count: usize = 0;
    for (0..fixture.pane.convo.entries.items.len) |index| count += @intFromBool(!fixture.pane.runs.hidden(index));
    return count;
}

/// Level rows, tiles apart, none past the pane; the number of rows.
fn expectTidy(harness: *const harness_mod.Harness, tiles: []const Tile) !usize {
    var rows: usize = 1;
    for (tiles[1..], tiles[0 .. tiles.len - 1]) |tile, before| {
        try std.testing.expectApproxEqAbs(tiles[0].rect.h, tile.rect.h, 0.01);
        if (tile.rect.y > before.rect.y + 1) {
            rows += 1;
            try std.testing.expectApproxEqAbs(tiles[0].rect.x, tile.rect.x, 0.01);
            try expect(tile.rect.y >= before.rect.y + before.rect.h);
        } else {
            try std.testing.expectApproxEqAbs(before.rect.y, tile.rect.y, 0.01);
            try expect(tile.rect.x >= before.rect.x + before.rect.w + 2);
        }
        try expect(tile.rect.x + tile.rect.w <= @as(f32, @floatFromInt(harness.width)));
    }
    return rows;
}

test "chat_pictures: fifteen steps and screenshots read as one card and one strip" {
    var shots = try Shots.init();
    defer shots.deinit();
    for (scales) |scale| for ([_]u32{ 1000, 520 }) |width| {
        var harness = try harness_mod.openShared(allocator, scaled(width, scale), scaled(1500, scale));
        defer harness.deinit();
        harness.drawn = review_pictures.wanted();
        harness.scale = scale;
        const fixture = try Fixture.create();
        defer fixture.destroy();
        const before = fixture.pane.convo.entries.items.len;
        try stepAndLook(fixture, &shots, 15);
        try harness.settle(fixture, 12);
        try expectEqual(before + 2, rowsShown(fixture));
        const tool = (try viewers.findText(&harness, fixture, "playtest \u{d7}30", 0)) orelse return error.NoCard;
        try expect(tool.w > 0);
        try expect((try viewers.findText(&harness, fixture, "step \u{d7}15, screenshot \u{d7}15", 0)) != null);
        var storage: [20]Tile = undefined;
        const tiles = try tilesShown(&harness, fixture, &storage);
        try expectEqual(@as(usize, 15), tiles.len);
        const rows = try expectTidy(&harness, tiles);
        try expect(rows <= 8);
        // The frame each shows is under it.
        for ([_][]const u8{ "Frame 30", "Frame 240", "Frame 450" }) |words| {
            try expect((try viewers.findText(&harness, fixture, words, 0)) != null);
        }
        try viewers.expectLintClean(&harness, fixture, "fifteen pictures");
        var name: [64]u8 = undefined;
        try viewers.writeReview(&harness, try std.fmt.bufPrint(&name, "pictures-fifteen-{d}-{d}.png", .{ width, @as(u32, @intFromFloat(scale * 100)) }));
    };
}

test "chat_pictures: one result with several pictures lays them side by side, each with its own line" {
    var shots = try Shots.init();
    defer shots.deinit();
    for ([_]usize{ 2, 3, 4, 7 }, [_]f32{ 1.75, 1, 1, 1.75 }) |count, scale| {
        var harness = try harness_mod.openShared(allocator, scaled(760, scale), scaled(900, scale));
        defer harness.deinit();
        harness.drawn = review_pictures.wanted();
        harness.scale = scale;
        const fixture = try Fixture.create();
        defer fixture.destroy();
        var more: [6]agent_api.ResultImage = undefined;
        const captions = [_][]const u8{
            "2 jump, frame 60, game: .zigame/looks/2.png",
            "3 the landing, frame 90, camera \"Side\": .zigame/looks/3.png",
            "4 turn, frame 120, game: .zigame/looks/4.png",
            "5 coin, frame 150, game: .zigame/looks/5.png",
            "6 door, frame 180, game: .zigame/looks/6.png",
            "7 end, frame 210, game: .zigame/looks/7.png",
        };
        for (&more, captions, 0..) |*one, caption, index| one.* = .{ .image = shots.files[(index + 1) % 4], .caption = caption };
        try fixture.fold(.{ .tool_use = .{ .id = "look", .name = "mcp__zigame__play_look", .input_json = "{\"moments\":[]}" } });
        try fixture.fold(.{ .tool_result = .{ .tool_use_id = "look", .content = "7 moments, all played", .is_error = false, .image = shots.files[0], .image_caption = "1 start, frame 0, game: .zigame/looks/1.png", .more_images = more[0 .. count - 1] } });
        try harness.settle(fixture, 12);
        var storage: [20]Tile = undefined;
        const tiles = try tilesShown(&harness, fixture, &storage);
        try expectEqual(count, tiles.len);
        _ = try expectTidy(&harness, tiles);
        // The words without the file; the whole line is the sheet's title.
        try expect((try viewers.findText(&harness, fixture, "1 start, frame 0, game", 0)) != null);
        try expect((try viewers.findText(&harness, fixture, ".zigame/looks", 0)) == null);
        try viewers.expectLintClean(&harness, fixture, "several pictures in one result");
        var name: [64]u8 = undefined;
        try viewers.writeReview(&harness, try std.fmt.bufPrint(&name, "pictures-result-{d}-{d}.png", .{ count, @as(u32, @intFromFloat(scale * 100)) }));
    }
}

test "chat_pictures: a click enlarges a picture of a strip, and the arrow keys and buttons go through them" {
    var shots = try Shots.init();
    defer shots.deinit();
    for (scales) |scale| {
        var harness = try harness_mod.openShared(allocator, 760, 900);
        defer harness.deinit();
        harness.drawn = review_pictures.wanted();
        harness.scale = scale;
        const fixture = try Fixture.create();
        defer fixture.destroy();
        try stepAndLook(fixture, &shots, 4);
        try harness.settle(fixture, 12);
        var storage: [8]Tile = undefined;
        const tiles = try tilesShown(&harness, fixture, &storage);
        try expectEqual(@as(usize, 4), tiles.len);
        try viewers.clickRect(&harness, fixture, tiles[1].rect);
        const Open = struct {
            fn expectNumber(pane: anytype, number: usize) !void {
                const sheet = pane.document orelse return error.SheetNotOpened;
                try expectEqual(document_sheet.Kind.picture, sheet.kind);
                try expectEqual(number, sheet.place.?.number);
                try expectEqual(@as(usize, 4), sheet.place.?.count);
                try expectEqual(@as(u32, 640), sheet.picture.?.width);
            }
        };
        try Open.expectNumber(&fixture.pane, 2);
        try harness.settle(fixture, 4);
        try expect((try viewers.findText(&harness, fixture, "2 of 4", 0)) != null);
        try expect((try viewers.findText(&harness, fixture, "Frame 60", 0)) != null);
        try viewers.expectLintClean(&harness, fixture, "a picture of a strip, enlarged");
        try viewers.writeReview(&harness, if (scale == 1) "pictures-sheet-100.png" else "pictures-sheet-175.png");
        for ([_]usize{ 3, 4, 4 }) |number| {
            try harness.pressKey(.right);
            try harness.settle(fixture, 3);
            try Open.expectNumber(&fixture.pane, number);
        }
        for ([_]usize{ 3, 2, 1, 1 }) |number| {
            try harness.pressKey(.left);
            try harness.settle(fixture, 3);
            try Open.expectNumber(&fixture.pane, number);
        }
        try viewers.clickRect(&harness, fixture, (try viewers.findTag(&harness, fixture, document_sheet.next_tag)) orelse return error.NoButton);
        try Open.expectNumber(&fixture.pane, 2);
        try harness.pressKey(.escape);
        try harness.settle(fixture, 3);
        try expect(fixture.pane.document == null);
    }
}

test "chat_pictures: a reply's own pictures stand side by side, and open from there" {
    var shots = try Shots.init();
    defer shots.deinit();
    for (scales) |scale| {
        var harness = try harness_mod.openShared(allocator, 760, 900);
        defer harness.deinit();
        harness.drawn = review_pictures.wanted();
        harness.scale = scale;
        const fixture = try Fixture.create();
        defer fixture.destroy();
        for ([_][]const u8{ "front", "side", "back" }, shots.files[0..3]) |name, file| {
            var path: [64]u8 = undefined;
            try fixture.session.project.writeFile(try std.fmt.bufPrint(&path, "art/{s}.png", .{name}), file);
        }
        try fixture.fold(.{ .assistant_text = "Three views of the fox:\n\n![Front](art/front.png)\n![Side](art/side.png)\n![Back](art/back.png)\n\n![Not there](art/none.png)\n\nWhich do you like?" });
        try harness.settle(fixture, 12);
        var storage: [8]Tile = undefined;
        const tiles = try tilesShown(&harness, fixture, &storage);
        try expectEqual(@as(usize, 3), tiles.len);
        try expect((try viewers.findText(&harness, fixture, "Front", 0)) != null);
        try viewers.expectLintClean(&harness, fixture, "a reply's pictures");
        try viewers.writeReview(&harness, if (scale == 1) "pictures-reply-100.png" else "pictures-reply-175.png");
        try viewers.clickRect(&harness, fixture, tiles[2].rect);
        try expectEqual(@as(usize, 3), (fixture.pane.document orelse return error.SheetNotOpened).place.?.number);
        try harness.settle(fixture, 3);
        try harness.pressKey(.left);
        try harness.settle(fixture, 3);
        try expectEqualStrings("art/side.png", fixture.pane.document.?.path);
    }
}

test "chat_pictures: the card opened, each picture is under its own call again" {
    var shots = try Shots.init();
    defer shots.deinit();
    var harness = try harness_mod.openShared(allocator, 760, 1600);
    defer harness.deinit();
    harness.scale = 1;
    const fixture = try Fixture.create();
    defer fixture.destroy();
    try stepAndLook(fixture, &shots, 3);
    try harness.settle(fixture, 12);
    const closed = rowsShown(fixture);
    try viewers.clickRect(&harness, fixture, (try viewers.findText(&harness, fixture, "playtest", 0)) orelse return error.NoCard);
    try harness.settle(fixture, 12);
    try expectEqual(closed + 7, rowsShown(fixture));
    var storage: [8]Tile = undefined;
    try expectEqual(@as(usize, 0), (try tilesShown(&harness, fixture, &storage)).len);
    try viewers.expectLintClean(&harness, fixture, "a playtest opened");
}

test "chat_pictures: the words under a picture" {
    const Shot = conversation.Screenshot;
    const image: @FieldType(Shot, "image") = undefined;
    for ([_]struct { shot: Shot, words: []const u8 }{
        .{ .shot = .{ .caption = ".zigame/screenshots/corner.png", .image = image }, .words = "corner" },
        .{ .shot = .{ .caption = ".zigame/screenshots/1734800000000.png", .image = image }, .words = "" },
        .{ .shot = .{ .caption = ".zigame/screenshots/20261222-101500-120.png", .image = image }, .words = "" },
        .{ .shot = .{ .caption = "screenshot", .image = image }, .words = "screenshot" },
        .{ .shot = .{ .caption = "art/hero.png", .label = "Frame 12", .image = image }, .words = "Frame 12" },
    }) |case| try expectEqualStrings(case.words, chat_pictures.shortCaption(&case.shot));
    try expectEqualStrings("2 jump, frame 60, game", chat_pictures.withoutPath("2 jump, frame 60, game: .zigame/looks/2.png"));
    try expectEqualStrings("2 mid-jump, frame 41, game", chat_pictures.withoutPath("2 mid-jump, frame 41, game: screenshots/20261222-101500-2.png"));
    try expectEqualStrings("Every picture in order, 4 to a row, each labelled with its moment and frame", chat_pictures.withoutPath("Every picture in order, 4 to a row, each labelled with its moment and frame: screenshots/20261222-101500-sheet.png"));
    try expectEqualStrings("Every picture: four to a row", chat_pictures.withoutPath("Every picture: four to a row"));
    try expectEqualStrings("art/hero.png", chat_pictures.withoutPath("art/hero.png"));

    const fixture = try Fixture.create();
    defer fixture.destroy();
    const pane = &fixture.pane;
    try expectEqualStrings("corner, frame 340", chat_pictures.label(pane, ".zigame/screenshots/corner.png", "", "{\"path\":\".zigame/screenshots/corner.png\",\"frame\":340}\n[image]"));
    try expectEqualStrings("Frame 340", chat_pictures.label(pane, ".zigame/screenshots/1734800000000.png", "", "{\"frame\":340}"));
    try expectEqualStrings("", chat_pictures.label(pane, "art/hero.png", "", "not json"));
}

test "chat_pictures: a saved chat keeps the words under its pictures" {
    var shots = try Shots.init();
    defer shots.deinit();
    const fixture = try Fixture.create();
    defer fixture.destroy();
    try fixture.pane.convo.appendUser("Play it and look");
    try stepAndLook(fixture, &shots, 2);
    chat_log.save(allocator, &fixture.session.project, &fixture.pane.convo, 1);
    var reopened: conversation.Conversation = .init(allocator);
    defer reopened.deinit();
    _ = chat_log.restore(allocator, &fixture.session.project, &reopened);
    var pictures: usize = 0;
    for (reopened.entries.items) |entry| if (entry == .screenshot) {
        try expectEqualStrings(if (pictures == 0) "Frame 30" else "Frame 60", entry.screenshot.label);
        pictures += 1;
    };
    try expectEqual(@as(usize, 2), pictures);
}

test "chat_pictures: a result that only names its pictures (Codex) still shows them" {
    var shots = try Shots.init();
    defer shots.deinit();
    const fixture = try Fixture.create();
    defer fixture.destroy();
    try fixture.session.project.writeFile(".zigame/looks/1.png", shots.files[0]);
    try fixture.session.project.writeFile(".zigame/looks/2.png", shots.files[1]);
    try fixture.fold(.{ .tool_use = .{ .id = "look", .name = "mcp__zigame__play_look", .input_json = "{}" } });
    try fixture.fold(.{ .tool_result = .{ .tool_use_id = "look", .content = "2 of 2 moments, frame 0 to 60; the game is now stopped.\n1 start: frame 0 (+0)\n2 jump: frame 60 (+60), jumped happened\n1 start, frame 0, game: .zigame/looks/1.png\n2 jump, frame 60, game: .zigame/looks/2.png\n3 gone: .zigame/looks/3.png", .is_error = false } });
    const entries = fixture.pane.convo.entries.items;
    try expectEqualStrings("1 start, frame 0, game", entries[entries.len - 2].screenshot.label);
    try expectEqualStrings("2 jump, frame 60, game", entries[entries.len - 1].screenshot.label);
}
