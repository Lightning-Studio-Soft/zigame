//! **Effects in the drawer**: the add palette makes one that burns at once, and
//! a reaction that plays one is judged as `zigame check` judges it, down to the
//! settings it gives (`RowContext`). Both lint clean at 1.0 and 1.75.
//!
//! `ZIGAME_DRAWER_SHOTS=<folder>` writes a picture of each.
const std = @import("std");
const components = @import("../components/mod.zig");
const scene_tree = @import("scene_tree.zig");
const ui_dump = @import("ui_dump.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const reactions_editor = @import("reactions_editor.zig");
const harness_mod = @import("pane_test_harness.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Entity = u32;
const testing = std.testing;
const allocator = testing.allocator;

/// A new project in the editor, with nothing of anybody's in it.
const Stage = struct {
    tmp: testing.TmpDir,
    root: []u8,
    session: *Session,
    harness: harness_mod.Harness,
    scene: *ui_dump.Scene,

    /// `high` logical pixels high: a drawer whose cards are all in it.
    fn init(self: *Stage, scale: f32, high: u32) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(testing.io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(self.root);
        var project = try project_mod.Project.createWithOptions(allocator, self.root, "platformer", "Effects", .{ .git = false });
        project.deinit();
        self.session = try Session.open(allocator, blocking_io.io(), self.root);
        errdefer self.session.deinit();
        try self.session.loadDefaultScene();
        self.harness = try harness_mod.openShared(allocator, scaled(ui_dump.window_width, scale), scaled(high, scale));
        errdefer self.harness.deinit();
        self.harness.scale = scale;
        self.harness.fixed_clock = true;
        self.scene = try ui_dump.Scene.create(allocator, &self.harness, self.session);
    }

    fn deinit(self: *Stage) void {
        self.scene.destroy();
        self.harness.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn scaled(length: anytype, scale: f32) u32 {
        return @intFromFloat(@round(@as(f32, @floatFromInt(length)) * scale));
    }

    fn settle(self: *Stage) !void {
        try self.harness.settle(self.scene, ui_dump.Run.settle_frames);
    }

    /// No finding in the drawer's own files, and what the row's problem says in
    /// `said`, "" when nothing is said.
    fn cleanAndSaid(self: *Stage, what: []const u8, said: []u8) ![]const u8 {
        var result = try self.harness.lintUi(self.scene, allocator);
        defer result.dump.deinit();
        defer result.findings.deinit();
        var wrong: usize = 0;
        for (result.findings.items) |finding| {
            if (!inspect_drawer.isOwnSource(finding.src_file)) continue;
            std.debug.print("{s} at {d}: {s}:{d} {t} {s}\n", .{ what, self.harness.scale, finding.src_file, finding.src_line, finding.rule, finding.message });
            wrong += 1;
        }
        try testing.expectEqual(@as(usize, 0), wrong);
        for (result.dump.frame.widgets) |*widget| {
            const text = widget.text;
            if (!widget.visible or !std.mem.startsWith(u8, text, row_words)) continue;
            const words = text[row_words.len..];
            @memcpy(said[0..words.len], words);
            return said[0..words.len];
        }
        return "";
    }

    fn shoot(self: *Stage, name: []const u8) !void {
        const folder = std.c.getenv("ZIGAME_DRAWER_SHOTS") orelse return;
        self.harness.drawn = true;
        defer self.harness.drawn = false;
        try self.harness.settle(self.scene, 4);
        const pixels = try self.harness.readback(allocator);
        defer allocator.free(pixels);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&buffer, "{s}/{s}@{d:.2}.png", .{ std.mem.span(folder), name, self.harness.scale });
        try ui_dump.writeShot(allocator, .{ .pixels = pixels, .width = self.harness.width, .height = self.harness.height }, path);
    }
};

const row_words = "This reaction ";

test "effects in the drawer: the add palette finds one by what it is like, and one click has it burning" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var stage: Stage = undefined;
        try stage.init(scale, ui_dump.window_height);
        defer stage.deinit();
        const drawer = &stage.scene.preview.drawer;
        drawer.state.open = true;
        drawer.reveal = 1;
        drawer.openPalette();
        try stage.settle();
        for ([_][]const u8{ "fire", "smoke", "magic", "explosion" }) |words| {
            const search = stage.harness.window().tags.get(inspect_drawer.palette_search_tag).?.rect;
            try stage.harness.clickAt(stage.scene, search.x + search.w / 2, search.y + search.h / 2);
            try stage.harness.open();
            try stage.harness.selectAll();
            try stage.harness.typeText(words);
            stage.scene.draw();
            try stage.harness.close();
            try stage.settle();
            if (stage.harness.window().tags.get("palette.effect") == null) {
                std.debug.print("\"{s}\" does not find it\n", .{words});
                return error.NotFound;
            }
            try testing.expect(stage.harness.window().tags.get("palette.cube") == null);
            if (std.mem.eql(u8, words, "fire")) try stage.shoot("palette");
        }
        var said: [reactions_editor.problem_bytes]u8 = undefined;
        _ = try stage.cleanAndSaid("the palette", &said);
        const row = stage.harness.window().tags.get("palette.effect").?.rect;
        try stage.harness.clickAt(stage.scene, row.x + row.w / 2, row.y + row.h / 2);
        try stage.settle();
        const made = drawer.state.selection.primary() orelse return error.NothingMade;
        const effect = stage.session.world.getComponent(made, components.Effect) orelse return error.NoEffect;
        try testing.expectEqualStrings("fire", effect.getEffect());
        try testing.expect(effect.playing);
        try testing.expect(stage.session.effects.library.get("fire") != null);
        // The tree shows it as what it is, not as an empty thing.
        try testing.expectEqual(scene_tree.IconKind.particles, scene_tree.iconFor(&stage.session.world, made));
    }
}

test "effects in the drawer: a reaction's row says all that zigame check says of it" {
    const Case = struct { on: []const u8 = "enter", row: []const u8, says: []const u8 };
    const cases = [_]Case{
        .{ .row = "\"do\":\"play_effect\",\"target\":\"fire\",\"value\":\"size=2 heat=3\"", .says = "gives \"heat\", and the effect fire has no such setting" },
        .{ .row = "\"do\":\"play_effect\",\"target\":\"fire\",\"value\":\"color=3\"", .says = "a colour" },
        .{ .row = "\"do\":\"play_effect\",\"target\":\"\"", .says = "it has none" },
        .{ .row = "\"do\":\"play_effect\",\"target\":\"fir\"", .says = "no ready effect of that name" },
        .{ .row = "\"do\":\"play_effect\",\"target\":\"fire\",\"value\":\"size=2 color=#4080ff\"", .says = "" },
        // The same context judges these three.
        .{ .row = "\"do\":\"enter_context\",\"target\":\"nowhere\"", .says = "nowhere" },
        .{ .row = "\"do\":\"rumble\",\"value\":\"nosuch\"", .says = "nosuch" },
        .{ .row = "\"do\":\"start_level\",\"target\":\"nosuch\"", .says = "nosuch" },
    };
    for ([_]f32{ 1, 1.75 }) |scale| {
        var stage: Stage = undefined;
        try stage.init(scale, 1400);
        defer stage.deinit();
        const exit = try stage.session.ops().spawn(.{ .name = "Exit", .components_json = "{\"Transform\":{\"position\":[9,0.5,0]},\"Trigger\":{}}" });
        if (components.levels_mod.find(&stage.session.world) == null) {
            _ = try stage.session.ops().spawn(.{ .name = "Game levels", .components_json = "{\"Levels\":{\"levels\":[{\"name\":\"one\",\"scene\":\"scenes/main.json\"}]}}" });
        }
        const drawer = &stage.scene.preview.drawer;
        drawer.state.selectAndOpen(exit);
        drawer.reveal = 1;
        for (cases, 0..) |case, index| {
            errdefer std.debug.print("row {d}: {s}\n", .{ index, case.row });
            var fields: [256]u8 = undefined;
            try stage.session.ops().setComponent(.{
                .entity = exit,
                .component = "Trigger",
                .fields_json = try std.fmt.bufPrint(&fields, "{{\"reactions\":[{{\"on\":\"{s}\",{s}}}]}}", .{ case.on, case.row }),
            });
            try stage.settle();
            var buffer: [reactions_editor.problem_bytes]u8 = undefined;
            const said = try stage.cleanAndSaid("a row", &buffer);
            if (index == 0) try stage.shoot("row");
            try expectSays(case.says, said);
            // ... and `zigame check` says it in the same words.
            try stage.session.ops().saveScene(stage.session.project.defaultScenePath());
            const report = try stage.session.ops().check(allocator);
            defer Session.freeCheckResult(allocator, report);
            var checked: []const u8 = "";
            for (report.diagnostics) |finding| {
                const at = std.mem.find(u8, finding.message, "Trigger reaction 1 ") orelse continue;
                if (checked.len == 0) checked = finding.message[at + "Trigger reaction 1 ".len ..];
            }
            try testing.expectEqualStrings(checked, said);
        }
        // With an effect of its own, a row that names none is right.
        try stage.session.ops().setComponent(.{ .entity = exit, .component = "Trigger", .fields_json = "{\"reactions\":[{\"on\":\"enter\",\"do\":\"play_effect\"}]}" });
        try stage.session.ops().setComponent(.{ .entity = exit, .component = "Effect", .fields_json = "{\"effect\":\"fire\"}" });
        try stage.settle();
        var buffer: [reactions_editor.problem_bytes]u8 = undefined;
        try testing.expectEqualStrings("", try stage.cleanAndSaid("its own effect", &buffer));
    }
}

fn expectSays(words: []const u8, said: []const u8) !void {
    if (words.len == 0) return testing.expectEqualStrings("", said);
    if (std.mem.find(u8, said, words) != null) return;
    std.debug.print("it says \"{s}\", not \"{s}\"\n", .{ said, words });
    return error.NotSaid;
}
