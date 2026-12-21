//! The `AnimationStates` card in the real shell: its State line's words start
//! where the Machine field's do, and its Graph button opens the state graph
//! on that character over the preview, lint-clean, and Esc closes it.
const std = @import("std");
const dvui = @import("dvui");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const states_tests = @import("../animation/states_tests.zig");
const sheet_mod = @import("state_graph_sheet.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The inspector's Graph button on the State line.
const graph_button = "states.graph";

/// An empty project with the hero machine and one `Hero` that runs it.
const Project = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    hero: @import("../ops/api.zig").Entity,

    fn init() !Project {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "graph" });
        errdefer allocator.free(root);
        {
            var project = try project_mod.Project.createWithOptions(allocator, root, "empty", "Graph", .{ .git = false });
            defer project.deinit();
            try project.writeFile(states_tests.hero_path, states_tests.hero_json);
        }
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const hero = try session.ops().spawn(.{
            .name = "Hero",
            .components_json =
            \\{"AnimationStates":{"machine":"assets/animations/hero.states.json"}}
            ,
        });
        return .{ .tmp = tmp, .root = root, .session = session, .hero = hero };
    }

    fn deinit(self: *Project) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// The shell with the drawer open on the hero, settled.
    fn run(self: *Project, scale: f32) !ui_dump.Run {
        var opened = try ui_dump.Run.open(allocator, self.session, .drawer, scale, .rest);
        errdefer opened.deinit();
        opened.scene.preview.drawer.state.selection.set(self.hero);
        try opened.settle(ui_dump.Run.settle_frames);
        return opened;
    }
};

/// The deepest widget showing exactly `text` (a text entry's words are on its
/// inner text layout), or one whose text starts with it.
fn widgetWith(widgets: []const ui_lint.Widget, text: []const u8, prefix: bool) ?*const ui_lint.Widget {
    var found: ?*const ui_lint.Widget = null;
    for (widgets) |*widget| {
        if (!widget.visible) continue;
        const matches = if (prefix) std.mem.startsWith(u8, widget.text, text) else std.mem.eql(u8, widget.text, text);
        if (!matches) continue;
        if (found == null or widget.depth > found.?.depth) found = widget;
    }
    return found;
}

test "state_graph: the State line's words start on the Machine field's text edge, at 1.0 and 1.75" {
    var project = try Project.init();
    defer project.deinit();
    for ([_]f32{ 1, 1.75 }) |scale| {
        var run = try project.run(scale);
        defer run.deinit();
        var dump = try run.capture(allocator);
        defer dump.deinit();
        const widgets = dump.frame.widgets;
        const machine = widgetWith(widgets, states_tests.hero_path, false) orelse return error.NoMachineField;
        const state = widgetWith(widgets, "starts in Idle", true) orelse return error.NoStateLine;
        if (@abs(machine.content.x - state.content.x) > 0.5) {
            std.debug.print("@{d}: the Machine field's text starts at {d:.2}, the State line's at {d:.2}\n", .{ scale, machine.content.x, state.content.x });
        }
        try std.testing.expectApproxEqAbs(machine.content.x, state.content.x, 0.5);
    }
}

/// Press and release on a tagged widget, a frame each, then settle.
fn click(run: *ui_dump.Run, tag: []const u8) !void {
    const harness = &run.harness;
    try harness.open();
    errdefer if (harness.encoder != null) harness.close() catch {};
    try harness.moveToTag(tag);
    try harness.press();
    run.drawBody();
    try harness.close();
    try harness.open();
    try harness.release();
    run.drawBody();
    try harness.close();
    try run.settle(ui_dump.Run.settle_frames);
}

test "state_graph: the State line's Graph button opens the graph on that character, lint-clean, and Esc closes it" {
    var project = try Project.init();
    defer project.deinit();
    for ([_]f32{ 1, 1.75 }) |scale| {
        var run = try project.run(scale);
        defer run.deinit();
        try click(&run, graph_button);
        const sheet = &run.scene.preview.state_graph_sheet;
        try expect(sheet.open);
        try expectEqual(project.hero, sheet.entity.?);
        try expect(run.harness.window().tags.get(sheet_mod.sheet_tag) != null);
        const graph = sheet.graph orelse return error.NoGraph;
        try expectEqual(@as(usize, 7), graph.nodes.len);

        var lint = try run.harness.lintUi(&run.scene, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        const subject = widgetWith(lint.dump.frame.widgets, "Hero · assets/animations/hero.states.json", false) orelse return error.NoSubject;
        _ = subject;
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!std.mem.startsWith(u8, finding.src_file, "state_graph")) continue;
            std.debug.print("state graph sheet lint @{d}: {s}:{d}: {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        try expectEqual(@as(usize, 0), ours);

        try run.harness.open();
        try run.harness.pressKey(.escape);
        run.drawBody();
        try run.harness.close();
        try run.settle(4);
        try expect(!sheet.open);
    }
}
