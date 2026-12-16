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
        if (std.mem.startsWith(u8, text.string, "caf")) found = true;
    }
    try std.testing.expect(found);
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
