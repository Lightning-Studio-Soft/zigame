const std = @import("std");
const ui_frame = @import("ui_frame.zig");
const game_host = @import("game_host.zig");
const keys = @import("keys.zig");
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;

fn topDown(tmp: *std.testing.TmpDir, buffer: *[std.Io.Dir.max_path_bytes]u8) ![]u8 {
    const len = try tmp.dir.realPath(std.testing.io, buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..len], "proj" });
    errdefer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "top_down_2d", "proj", .{ .git = false });
    project.deinit();
    return root;
}

const Parsed = struct {
    width: u32,
    height: u32,
    labels: []const struct { text: []const u8, size: u16 },
    widgets: []const struct { kind: []const u8, rect: [4]f32, text: []const u8, focused: bool, dim: f32 },
};

test "the title screen's widgets reach the page with the text and focus the native overlay paints" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try topDown(&tmp, &buffer);
    defer allocator.free(root);
    var host = try game_host.Host.start(allocator, .{ .project_dir = root, .width = 800, .height = 600 });
    defer host.deinit();
    // One stepped frame: the menu's focus walk has run and picked a button.
    _ = host.frame(1000.0 / 60.0);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try ui_frame.write(allocator, host.session, 800, 600, &out);
    const parsed = try std.json.parseFromSlice(Parsed, allocator, out.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    try std.testing.expectEqual(@as(u32, 800), parsed.value.width);
    var play: ?usize = null;
    var focused: usize = 0;
    for (parsed.value.widgets, 0..) |widget, index| {
        if (std.mem.eql(u8, widget.kind, "button") and std.mem.eql(u8, widget.text, "Play")) play = index;
        if (widget.focused) focused += 1;
    }
    const button = parsed.value.widgets[play orelse return error.TestUnexpectedResult];
    // Inside the canvas, with a size: the page paints where the layout says.
    try std.testing.expect(button.rect[0] >= 0 and button.rect[0] + button.rect[2] <= 800);
    try std.testing.expect(button.rect[2] > 0 and button.rect[3] > 0);
    // Exactly one widget has the keyboard focus, as a menu has.
    try std.testing.expectEqual(@as(usize, 1), focused);
    // The title's root screen comes first: it is what paints (and dims) under the rest.
    try std.testing.expectEqualStrings("screen", parsed.value.widgets[0].kind);
}

test "after Play, the HUD's bound label reaches the page resolved, not as braces" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try topDown(&tmp, &buffer);
    defer allocator.free(root);
    var host = try game_host.Host.start(allocator, .{ .project_dir = root, .width = 800, .height = 600 });
    defer host.deinit();
    host.key(keys.indexOfName("Return").?, true);
    _ = host.frame(1000.0 / 60.0);
    host.key(keys.indexOfName("Return").?, false);
    for (0..3) |_| _ = host.frame(1000.0 / 60.0);
    try std.testing.expect(!host.session.screens.isShown("title"));

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try ui_frame.write(allocator, host.session, 800, 600, &out);
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "Pickups: 0 / 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "{coins}") == null);
}

test "before the first step, a bound label still reaches the page resolved" {
    // A fast display runs frames with no step: the page must not paint
    // "{coins}" for them (the native `screenshot` resolves first, too).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try topDown(&tmp, &buffer);
    defer allocator.free(root);
    var host = try game_host.Host.start(allocator, .{ .project_dir = root, .width = 800, .height = 600 });
    defer host.deinit();
    const digest = host.digest();
    const text = host.uiFrame();
    try std.testing.expect(std.mem.indexOf(u8, text, "Pickups: 0 / 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "{coins}") == null);
    // Resolving is display only: the game's state did not move.
    try std.testing.expectEqual(digest, host.digest());
}

test "a label placed at infinity or holding broken UTF-8 still makes a document the page can parse" {
    // std.json writes an f32 infinity as a bare `inf` and a string that is not
    // UTF-8 as an array of numbers: `JSON.parse` threw in the page's frame
    // callback and the web game stopped, where the native build painted on.
    // A script sets both in one line.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try topDown(&tmp, &buffer);
    defer allocator.free(root);
    var host = try game_host.Host.start(allocator, .{ .project_dir = root, .width = 800, .height = 600 });
    defer host.deinit();
    const components = @import("../components/mod.zig");
    const entity = try host.session.world.createNamedEntity("Broken");
    var label = components.Label{ .size = 32 };
    label.setText("caf\xc3");
    label.offset = .{ std.math.inf(f32), -std.math.inf(f32), 0, 0 };
    label.keep_inside = true;
    try host.session.world.setComponent(entity, components.Label, label);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try ui_frame.write(allocator, host.session, 800, 600, &out);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
    defer parsed.deinit();
    var found = false;
    for (parsed.value.object.get("labels").?.array.items) |item| {
        const text = item.object.get("text").?;
        try std.testing.expect(text == .string);
        if (!std.mem.startsWith(u8, text.string, "caf")) continue;
        found = true;
        // The page holds the line in the picture itself (`labelCorner`).
        try std.testing.expect(item.object.get("keep_inside").?.bool);
    }
    try std.testing.expect(found);
}

test "a label whose line begins at the right says so to the page, and no other does" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try topDown(&tmp, &buffer);
    defer allocator.free(root);
    var host = try game_host.Host.start(allocator, .{ .project_dir = root, .width = 800, .height = 600 });
    defer host.deinit();
    const components = @import("../components/mod.zig");
    for ([_][]const u8{ "12 שלום world!", "Score: שלום", "Score: 12" }) |words| {
        const entity = try host.session.world.createEntity();
        var label = components.Label{ .size = 32 };
        label.setText(words);
        try host.session.world.setComponent(entity, components.Label, label);
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try ui_frame.write(allocator, host.session, 800, 600, &out);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
    defer parsed.deinit();
    var leftward: usize = 0;
    var others: usize = 0;
    for (parsed.value.object.get("labels").?.array.items) |item| {
        if (item.object.get("leftward")) |told| {
            try std.testing.expect(told.bool);
            try std.testing.expectEqualStrings("12 שלום world!", item.object.get("text").?.string);
            leftward += 1;
        } else others += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), leftward);
    try std.testing.expect(others >= 2);
}

test "the page draws a game made with 1.0 as it did: no line begins at the right, and no picture is cut" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try topDown(&tmp, &buffer);
    defer allocator.free(root);
    var project = try std.Io.Dir.cwd().openDir(std.testing.io, root, .{});
    defer project.close(std.testing.io);
    try project.writeFile(std.testing.io, .{ .sub_path = "ui/old.json", .data =
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Old","components":{"Screen":{"dim":0}}},
        \\ {"id":1,"name":"Face","parent":0,"components":{"Image":{"texture":"assets/face.png","radius":20}}}]}
    });
    var host = try game_host.Host.start(allocator, .{ .project_dir = root, .width = 800, .height = 600 });
    defer host.deinit();
    const components = @import("../components/mod.zig");
    var label = components.Label{ .size = 32 };
    label.setText("שלום 12");
    try host.session.world.setComponent(try host.session.world.createEntity(), components.Label, label);
    try host.session.ops().showScreen(.{ .name = "old" });
    _ = host.frame(1000.0 / 60.0);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const Seen = struct { labels: []const struct { text: []const u8, leftward: ?bool = null }, widgets: []const struct { kind: []const u8, cut: ?bool = null } };
    for ([_]bool{ true, false }) |is_new| {
        host.session.theme.draws_as_written = is_new;
        try ui_frame.write(allocator, host.session, 800, 600, &out);
        const parsed = try std.json.parseFromSlice(Seen, allocator, out.written(), .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        var found: usize = 0;
        for (parsed.value.labels) |said| if (std.mem.eql(u8, said.text, "שלום 12")) {
            try std.testing.expectEqual(@as(?bool, if (is_new) true else null), said.leftward);
            found += 1;
        };
        for (parsed.value.widgets) |widget| if (std.mem.eql(u8, widget.kind, "image")) {
            try std.testing.expectEqual(@as(?bool, if (is_new) null else false), widget.cut);
            found += 1;
        };
        try std.testing.expectEqual(@as(usize, 2), found);
    }
}

test "a list reaches the page as the rows in sight, each cut at the list's edge and its words in their places" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try topDown(&tmp, &buffer);
    defer allocator.free(root);
    var project = try std.Io.Dir.cwd().openDir(std.testing.io, root, .{});
    defer project.close(std.testing.io);
    var rows: std.Io.Writer.Allocating = .init(allocator);
    defer rows.deinit();
    for (0..500) |index| try rows.writer.print("{s}{{\"id\":{d},\"name\":\"Thing {d}\"}}", .{ if (index == 0) "[" else ",", index, index });
    try rows.writer.writeAll("]");
    try project.createDirPath(std.testing.io, "data");
    try project.writeFile(std.testing.io, .{ .sub_path = "data/things.json", .data = rows.written() });
    try project.writeFile(std.testing.io, .{ .sub_path = "ui/things.json", .data =
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Things","components":{"Screen":{"dim":0}}},
        \\ {"id":1,"name":"Goods","parent":0,"components":{"List":{"items":"data/things.json","row_height":100,"gap":0,"size":[600,250],"padding":0}}},
        \\ {"id":2,"name":"What","parent":1,"components":{"Text":{"text":"{item.name}","text_align":"left","text_size":36}}}]}
    });
    var host = try game_host.Host.start(allocator, .{ .project_dir = root, .width = 1920, .height = 1080 });
    defer host.deinit();
    try host.session.ops().showScreen(.{ .name = "things" });
    _ = host.frame(1000.0 / 60.0);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try ui_frame.write(allocator, host.session, 1920, 1080, &out);
    const Run = struct { text: []const u8, x: f32, y: f32 };
    const Seen = struct { widgets: []const struct { kind: []const u8, part: ?[]const u8 = null, rect: [4]f32, clip: ?[4]f32 = null, runs: ?[]const Run = null } };
    const parsed = try std.json.parseFromSlice(Seen, allocator, out.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    var lines: usize = 0;
    var bars: usize = 0;
    for (parsed.value.widgets) |widget| {
        if (widget.part) |part| bars += @intFromBool(std.mem.eql(u8, part, "scroll_thumb"));
        const runs = widget.runs orelse continue;
        if (runs.len != 1 or !std.mem.startsWith(u8, runs[0].text, "Thing ")) continue;
        var name: [16]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&name, "Thing {d}", .{lines}), runs[0].text);
        // The list is 600 by 250 in the middle, two rows and a half; its bar has the
        // right edge to itself.
        const clip = widget.clip orelse return error.NotClipped;
        try std.testing.expectEqual([3]f32{ 660, 415, 250 }, .{ clip[0], clip[1], clip[3] });
        try std.testing.expect(clip[2] > 560 and clip[2] < 600);
        try std.testing.expectEqual(@as(f32, 415) + 100 * @as(f32, @floatFromInt(lines)), widget.rect[1]);
        lines += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), lines);
    try std.testing.expectEqual(@as(usize, 1), bars);
    // Five hundred rows of data, and a document of a few kilobytes.
    try std.testing.expect(out.written().len < 40_000);
}

test "a theme style's glow reaches the page with the widget it lights" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try topDown(&tmp, &buffer);
    defer allocator.free(root);
    var host = try game_host.Host.start(allocator, .{ .project_dir = root, .width = 800, .height = 600 });
    defer host.deinit();
    try host.session.ops().setTheme(.{ .json = "{\"styles\": {\"button\": {\"glow\": 20, \"glow_color\": \"#ff00ffff\", \"glow_strength\": 2}}}" });
    _ = host.frame(1000.0 / 60.0);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try ui_frame.write(allocator, host.session, 800, 600, &out);
    const Lit = struct { widgets: []const struct { kind: []const u8, text: []const u8, glow: f32, glow_color: [4]f32, glow_strength: f32 } };
    const parsed = try std.json.parseFromSlice(Lit, allocator, out.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    for (parsed.value.widgets) |widget| {
        if (!std.mem.eql(u8, widget.kind, "button") or !std.mem.eql(u8, widget.text, "Play")) continue;
        // 20 px at 1080p is about 11 at 600 px tall.
        try std.testing.expect(widget.glow > 8 and widget.glow < 14);
        try std.testing.expectEqual([4]f32{ 1, 0, 1, 1 }, widget.glow_color);
        try std.testing.expectEqual(@as(f32, 2), widget.glow_strength);
        return;
    }
    return error.TestUnexpectedResult;
}

test "a round bar reaches the page as its box and how far round it is, a straight one as it always did" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try topDown(&tmp, &buffer);
    defer allocator.free(root);
    var project = try std.Io.Dir.cwd().openDir(std.testing.io, root, .{});
    defer project.close(std.testing.io);
    try project.writeFile(std.testing.io, .{ .sub_path = "ui/dial.json", .data =
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Dial","components":{"Screen":{}}},
        \\ {"id":1,"name":"Ring","parent":0,"components":{"Bar":{"source":"{25 + 0}","shape":"ring","safe_area":false,"size":[200,100],"offset":[0,0],"thickness":10,"fill_color":"#ff0000"}}},
        \\ {"id":2,"name":"Straight","parent":0,"components":{"Bar":{"source":"{25 + 0}","size":[200,20],"offset":[0,300]}}}]}
    });
    var host = try game_host.Host.start(allocator, .{ .project_dir = root, .width = 1920, .height = 1080 });
    defer host.deinit();
    try host.session.ops().hideScreen(.{ .name = "title" });
    try host.session.ops().showScreen(.{ .name = "dial" });
    _ = host.frame(1000.0 / 60.0);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try ui_frame.write(allocator, host.session, 1920, 1080, &out);
    const Seen = struct { widgets: []const struct {
        kind: []const u8,
        part: []const u8 = "",
        color: [4]f32,
        round: ?struct { shape: []const u8, box: [4]f32, from: f32, to: f32, thickness: f32, rounded: bool } = null,
    } };
    const parsed = try std.json.parseFromSlice(Seen, allocator, out.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    var rings: usize = 0;
    var straight: usize = 0;
    for (parsed.value.widgets) |widget| {
        const round = widget.round orelse {
            straight += @intFromBool(std.mem.eql(u8, widget.kind, "bar"));
            continue;
        };
        rings += 1;
        // The biggest circle in 200 by 100, a quarter of it filled.
        try std.testing.expectEqualStrings("ring", round.shape);
        try std.testing.expectEqual([4]f32{ 50, 0, 100, 100 }, round.box);
        try std.testing.expectEqual(@as(f32, 10), round.thickness);
        const is_filled = std.mem.eql(u8, widget.part, "filled");
        try std.testing.expectEqual(@as(f32, 0), round.from);
        try std.testing.expectEqual(@as(f32, if (is_filled) 0.25 else 1), round.to);
        if (is_filled) try std.testing.expectEqual([4]f32{ 1, 0, 0, 1 }, widget.color);
    }
    try std.testing.expectEqual(@as(usize, 2), rings);
    try std.testing.expectEqual(@as(usize, 1), straight);
}

test "while a field is typed in the page is told where its caret is, and a password's letters stay in the game" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try topDown(&tmp, &buffer);
    defer allocator.free(root);
    var project = try std.Io.Dir.cwd().openDir(std.testing.io, root, .{});
    defer project.close(std.testing.io);
    try project.writeFile(std.testing.io, .{ .sub_path = "ui/sign_in.json", .data =
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Sign in","components":{"Screen":{}}},
        \\ {"id":1,"name":"Word","parent":0,"components":{"TextField":{"size":[400,60],"password":true}}}]}
    });
    var host = try game_host.Host.start(allocator, .{ .project_dir = root, .width = 1920, .height = 1080 });
    defer host.deinit();
    _ = host.frame(1000.0 / 60.0);

    const Seen = struct {
        widgets: []const struct { kind: []const u8, text: []const u8 = "" },
        typing: ?struct { caret: [4]f32, secret: bool, multiline: bool, pad: bool } = null,
    };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try ui_frame.write(allocator, host.session, 1920, 1080, &out);
    // Nobody types: the document is what it was before there were fields.
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"typing\"") == null);

    // The game's title is a menu of its own, over it. A form that begins with a field is
    // typed in as it comes up.
    try host.session.ops().hideScreen(.{ .name = "title" });
    try host.session.ops().showScreen(.{ .name = "sign_in" });
    _ = host.frame(1000.0 / 60.0);
    host.typeText("sesame");
    _ = host.frame(1000.0 / 60.0);
    out.clearRetainingCapacity();
    try ui_frame.write(allocator, host.session, 1920, 1080, &out);
    const parsed = try std.json.parseFromSlice(Seen, allocator, out.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const typing = parsed.value.typing orelse return error.NotTyping;
    try std.testing.expect(typing.secret and !typing.multiline and !typing.pad);
    // Six dots after the beginning of a field that is 400 by 60 in the middle.
    try std.testing.expect(typing.caret[0] > 790 and typing.caret[0] < 960);
    try std.testing.expect(typing.caret[1] >= 510 and typing.caret[1] + typing.caret[3] <= 570);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "sesame") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}") != null);

    // A pad in the hands: the game draws the keys, and the page is told to keep a
    // phone's own away.
    try host.session.ops().injectInput(.{ .kind = .gamepad_button, .name = "dpdown" });
    _ = host.frame(1000.0 / 60.0);
    _ = host.frame(1000.0 / 60.0);
    out.clearRetainingCapacity();
    try ui_frame.write(allocator, host.session, 1920, 1080, &out);
    const with_pad = try std.json.parseFromSlice(Seen, allocator, out.written(), .{ .ignore_unknown_fields = true });
    defer with_pad.deinit();
    try std.testing.expect((with_pad.value.typing orelse return error.NotTyping).pad);
    const has_key = for (with_pad.value.widgets) |widget| {
        if (std.mem.eql(u8, widget.text, "q")) break true;
    } else false;
    try std.testing.expect(has_key);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "sesame") == null);
}

test "the page is told where a held finger opens a menu, on the screens that take the pointer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try topDown(&tmp, &buffer);
    defer allocator.free(root);
    var project = try std.Io.Dir.cwd().openDir(std.testing.io, root, .{});
    defer project.close(std.testing.io);
    const menu = "\"ContextMenu\":{\"options\":[{\"label\":\"Look\"}]}";
    try project.writeFile(std.testing.io, .{ .sub_path = "ui/bag.json", .data = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Bag\",\"components\":{\"Screen\":{}}}," ++
        "{\"id\":1,\"name\":\"Sword\",\"parent\":0,\"components\":{\"Button\":{\"label\":\"Sword\",\"size\":[400,60]}," ++ menu ++ "}}," ++
        "{\"id\":2,\"name\":\"Hidden\",\"parent\":0,\"components\":{\"Button\":{\"label\":\"Gone\",\"visible\":false}," ++ menu ++ "}}]}" });
    try project.writeFile(std.testing.io, .{ .sub_path = "ui/marks.json", .data = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Marks\",\"components\":{\"Screen\":{\"pauses_world\":false,\"captures_input\":false}}}," ++
        "{\"id\":1,\"name\":\"Mark\",\"parent\":0,\"components\":{\"Button\":{\"label\":\"Mark\"}," ++ menu ++ "}}]}" });
    var host = try game_host.Host.start(allocator, .{ .project_dir = root, .width = 1920, .height = 1080 });
    defer host.deinit();
    try host.session.ops().hideScreen(.{ .name = "title" });
    try host.session.ops().showScreen(.{ .name = "marks" });
    _ = host.frame(1000.0 / 60.0);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try ui_frame.write(allocator, host.session, 1920, 1080, &out);
    // A screen nobody can press opens no menu, and the document says nothing new.
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"menus\"") == null);

    try host.session.ops().showScreen(.{ .name = "bag" });
    _ = host.frame(1000.0 / 60.0);
    out.clearRetainingCapacity();
    try ui_frame.write(allocator, host.session, 1920, 1080, &out);
    const Seen = struct { menus: []const [4]f32 = &.{} };
    const parsed = try std.json.parseFromSlice(Seen, allocator, out.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 1), parsed.value.menus.len);
    try std.testing.expectEqual(@as(f32, 400), parsed.value.menus[0][2]);
    // Held there it is the right button, and what the page paints next is the menu.
    host.pointerAt(parsed.value.menus[0][0] + 50, parsed.value.menus[0][1] + 20, 2);
    _ = host.frame(1000.0 / 60.0);
    host.pointerAt(parsed.value.menus[0][0] + 50, parsed.value.menus[0][1] + 20, 0);
    _ = host.frame(1000.0 / 60.0);
    out.clearRetainingCapacity();
    try ui_frame.write(allocator, host.session, 1920, 1080, &out);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"Look\"") != null);
}

test "a widget on its way reaches the page where it stands at rest, and how far from there it is drawn" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try topDown(&tmp, &buffer);
    defer allocator.free(root);
    var project = try std.Io.Dir.cwd().openDir(std.testing.io, root, .{});
    defer project.close(std.testing.io);
    try project.writeFile(std.testing.io, .{ .sub_path = "ui/bag.json", .data = "{\"zigame_scene\":1,\"entities\":[{\"id\":0,\"name\":\"Bag\",\"components\":{\"Screen\":{}}}," ++
        "{\"id\":1,\"name\":\"Card\",\"parent\":0,\"components\":{\"Panel\":{\"size\":[400,200],\"width_mode\":\"pixels\",\"height_mode\":\"pixels\"}," ++
        "\"Motion\":{\"moves\":[{\"kind\":\"slide\",\"by\":[0,60],\"seconds\":1,\"ease\":\"linear\"},{\"seconds\":1,\"ease\":\"linear\"}]}}}," ++
        "{\"id\":2,\"name\":\"Take\",\"parent\":1,\"components\":{\"Button\":{\"label\":\"Take\"}}}," ++
        "{\"id\":3,\"name\":\"Title\",\"parent\":0,\"components\":{\"Text\":{\"text\":\"The bag\",\"anchor\":\"top\"}}}," ++
        "{\"id\":4,\"name\":\"News\",\"parent\":0,\"components\":{\"Text\":{\"text\":\"New\",\"anchor\":\"bottom\"},\"Motion\":{\"moves\":[{\"kind\":\"grow\",\"amount\":2,\"seconds\":1,\"ease\":\"linear\"}]}}}]}" });
    var host = try game_host.Host.start(allocator, .{ .project_dir = root, .width = 1920, .height = 1080 });
    defer host.deinit();
    try host.session.ops().hideScreen(.{ .name = "title" });
    try host.session.ops().showScreen(.{ .name = "bag" });

    const Seen = struct { widgets: []const struct { text: []const u8, rect: [4]f32, drawn: ?[4]f32 = null } };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    // What nobody sees yet is not told: the title alone is.
    try ui_frame.write(allocator, host.session, 1920, 1080, &out);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"The bag\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"Take\"") == null);

    var at: [2][4]f32 = undefined;
    for (&at, [_]usize{ 30, 40 }, 0..) |*rect, frames, round| {
        for (0..frames) |_| _ = host.frame(1000.0 / 60.0);
        out.clearRetainingCapacity();
        try ui_frame.write(allocator, host.session, 1920, 1080, &out);
        const parsed = try std.json.parseFromSlice(Seen, allocator, out.written(), .{ .ignore_unknown_fields = true });
        defer parsed.deinit();
        for (parsed.value.widgets) |widget| {
            if (std.mem.eql(u8, widget.text, "The bag")) try std.testing.expectEqual(@as(?[4]f32, null), widget.drawn);
            if (std.mem.eql(u8, widget.text, "New")) {
                try std.testing.expectApproxEqAbs(@as(f32, if (round == 0) 1.5 else 1), if (widget.drawn) |drawn| drawn[0] else 1, 0.04);
            }
            if (!std.mem.eql(u8, widget.text, "Take")) continue;
            rect.* = widget.rect;
            if (round == 1) {
                try std.testing.expectEqual(@as(?[4]f32, null), widget.drawn);
                continue;
            }
            const drawn = widget.drawn orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual([2]f32{ 1, 0 }, drawn[0..2].*);
            try std.testing.expectApproxEqAbs(@as(f32, 30), drawn[2], 2.5);
            try std.testing.expectApproxEqAbs(@as(f32, 0.5), drawn[3], 0.04);
        }
    }
    try std.testing.expectEqual(at[1], at[0]);
}

/// Who draws the 3D models, as a page's graphics card would.
const Drawer = struct {
    asked: usize = 0,

    fn prepare(ctx: *anyopaque, session: *ops_mod.Session, nodes: []ui_frame.Node, width: u32, height: u32) void {
        const self: *Drawer = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        if (width != session.ui_width or height != session.ui_height) return;
        // What the second one names is not there.
        for (nodes) |*node| if (node.model != null and std.mem.eql(u8, node.name, "Doll")) {
            node.picture = 7;
        };
    }

    fn drawnAt(ctx: *anyopaque, picture: u32) u64 {
        const self: *Drawer = @ptrCast(@alignCast(ctx));
        return picture * 100 + self.asked;
    }
};

test "the page is told which picture a 3D model on a screen has and which drawing of it, and nothing of one that has none" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try topDown(&tmp, &buffer);
    defer allocator.free(root);
    var project = try std.Io.Dir.cwd().openDir(std.testing.io, root, .{});
    defer project.close(std.testing.io);
    try project.writeFile(std.testing.io, .{ .sub_path = "ui/hero.json", .data =
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Hero","components":{"Screen":{}}},
        \\ {"id":1,"name":"Doll","parent":0,"components":{"ModelView":{"model":"cube"}}},
        \\ {"id":2,"name":"Ghost","parent":0,"components":{"ModelView":{"model":"assets/gone.glb"}}}]}
    });
    var host = try game_host.Host.start(allocator, .{ .project_dir = root, .width = 1920, .height = 1080 });
    defer host.deinit();
    _ = host.frame(1000.0 / 60.0);
    try host.session.ops().hideScreen(.{ .name = "title" });
    try host.session.ops().showScreen(.{ .name = "hero" });
    _ = host.frame(1000.0 / 60.0);

    const Seen = struct {
        widgets: []const struct { kind: []const u8, model: ?[2]u64 = null },

        fn pictures(self: @This()) [2]usize {
            var count = [2]usize{ 0, 0 };
            for (self.widgets) |widget| if (std.mem.eql(u8, widget.kind, "model")) {
                count[if (widget.model == null) 0 else 1] += 1;
            };
            return count;
        }
    };
    // Where nothing is drawn their places are told, and that is all.
    const plain = try std.json.parseFromSlice(Seen, allocator, host.uiFrame(), .{ .ignore_unknown_fields = true });
    defer plain.deinit();
    try std.testing.expectEqual([2]usize{ 2, 0 }, plain.value.pictures());

    var drawer = Drawer{};
    host.pictures = .{ .ctx = &drawer, .prepareFn = Drawer.prepare, .drawnFn = Drawer.drawnAt };
    const told = try std.json.parseFromSlice(Seen, allocator, host.uiFrame(), .{ .ignore_unknown_fields = true });
    defer told.deinit();
    try std.testing.expectEqual([2]usize{ 1, 1 }, told.value.pictures());
    for (told.value.widgets) |widget| if (widget.model) |model| try std.testing.expectEqual([2]u64{ 7, 701 }, model);
}

test "the colours a player wants changed reach the page as one matrix, and a frame with none says nothing of it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try topDown(&tmp, &buffer);
    defer allocator.free(root);
    var host = try game_host.Host.start(allocator, .{ .project_dir = root, .width = 800, .height = 600 });
    defer host.deinit();
    _ = host.frame(1000.0 / 60.0);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try ui_frame.write(allocator, host.session, 800, 600, &out);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"colors\"") == null);

    const player_ops = @import("../ops/player_ops.zig");
    const color_vision = @import("../runtime/color_vision.zig");
    player_ops.setOption(host.session, 1, .colors, @floatFromInt(@backingInt(color_vision.Mode.deutan)));
    _ = host.frame(1000.0 / 60.0);
    try ui_frame.write(allocator, host.session, 800, 600, &out);
    const Changed = struct { colors: [12]f32 };
    const parsed = try std.json.parseFromSlice(Changed, allocator, out.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const matrix = color_vision.correction(.deutan, 1);
    for (parsed.value.colors, 0..) |number, place| try std.testing.expectApproxEqAbs(matrix[place / 4][place % 4], number, 1e-6);
}

test "a button between the words reaches the page as what it is drawn from, and a frame with none says nothing of it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try topDown(&tmp, &buffer);
    defer allocator.free(root);
    var host = try game_host.Host.start(allocator, .{ .project_dir = root, .width = 800, .height = 600 });
    defer host.deinit();

    // The game's own hint is the one line with buttons in it.
    const components = @import("../components/mod.zig");
    const world = &host.session.world;
    const hint = @import("../ui/mod.zig").bindings.findByName(world, "Hint") orelse return error.TestUnexpectedResult;
    world.getComponentMut(hint, components.Label).?.setText("Collect the three pickups!");
    _ = host.frame(1000.0 / 60.0);
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try ui_frame.write(allocator, host.session, 800, 600, &out);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"pictures\"") == null);

    world.getComponentMut(hint, components.Label).?.setText("Walk with {action:Horizontal}");
    _ = host.frame(1000.0 / 60.0);
    out.clearRetainingCapacity();
    try ui_frame.write(allocator, host.session, 800, 600, &out);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, out.written(), .{});
    defer parsed.deinit();

    // Each picture under the very characters the line has for it.
    const line = for (parsed.value.object.get("labels").?.array.items) |item| {
        const text = item.object.get("text").?.string;
        if (std.mem.startsWith(u8, text, "Walk with ")) break text["Walk with ".len..];
    } else return error.TestUnexpectedResult;
    const pictures = parsed.value.object.get("pictures").?.object;
    try std.testing.expectEqual(@as(usize, 2), pictures.count());
    var at: usize = 0;
    for ([_][]const u8{ "A", "D" }) |legend| {
        const picture = for (pictures.keys(), pictures.values()) |characters, one| {
            if (std.mem.startsWith(u8, line[at..], characters)) {
                at += characters.len;
                break one.object;
            }
        } else return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(legend, picture.get("legend").?.string);
        const parts = picture.get("ops").?.array.items;
        try std.testing.expect(parts.len >= 3);
        for (parts) |part| {
            const kind = part.array.items[0].string;
            try std.testing.expect(std.mem.eql(u8, kind, "box") or std.mem.eql(u8, kind, "shape") or std.mem.eql(u8, kind, "line") or std.mem.eql(u8, kind, "letters"));
        }
    }
    try std.testing.expectEqual(line.len, at);
}
