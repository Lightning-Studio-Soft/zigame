//! The state graph drawn in a real dvui frame on a headless GPU: every box
//! and pill is where the layout put it, none overlaps another, and the lint
//! finds nothing in the view's own widgets, at 1.0 and 1.75.
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const view = @import("state_graph_view.zig");
const live_mod = @import("state_graph_live.zig");
const demo = @import("state_graph_demo.zig");
const graph_layout = @import("state_graph_layout.zig");
const layout = @import("layout.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The demo, laid out on its first frame and drawn in a padded column.
const Body = struct {
    machine: @import("../animation/animation.zig").Machine,
    live: live_mod.Live,
    graph: ?graph_layout.Graph = null,

    pub fn draw(self: *Body) void {
        if (self.graph == null) self.graph = view.layOut(allocator, &self.machine) catch null;
        const graph = &(self.graph orelse return);
        const picture: live_mod.Picture = .{ .machine = &self.machine, .title = demo.title, .path = demo.path, .live = &self.live };
        var column = dvui.box(@src(), .{ .dir = .vertical, .gap = layout.snap(12) }, .{
            .expand = .both,
            .padding = dvui.Rect.all(layout.snap(16)),
            .background = true,
            .color_fill = .{ .color = @import("dvui_ds").tokens.current.surface_1 },
        });
        defer column.deinit();
        view.drawCanvas(&picture, graph);
        view.drawBand(&picture);
    }

    fn deinit(self: *Body) void {
        if (self.graph) |*graph| graph.deinit(allocator);
    }
};

fn tagRect(harness: *harness_mod.Harness, tag: []const u8) ?dvui.Rect.Physical {
    const data = harness.window().tags.get(tag) orelse return null;
    return data.rect;
}

fn overlap(first: dvui.Rect.Physical, second: dvui.Rect.Physical) bool {
    return first.x < second.x + second.w and second.x < first.x + first.w and first.y < second.y + second.h and second.y < first.y + first.h;
}

test "state_graph: the demo draws every box and pill where the layout put it, with no overlap and a clean lint" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(1280 * scale), @intFromFloat(720 * scale));
        defer harness.deinit();
        harness.scale = scale;
        var body: Body = .{ .machine = try demo.machine(allocator), .live = demo.live() };
        defer body.deinit();
        try harness.settle(&body, 4);
        const graph = &body.graph.?;
        try expectEqual(@as(usize, 0), (try graph_layout.overlaps(allocator, graph)).total());

        var rects: std.ArrayList(dvui.Rect.Physical) = .empty;
        defer rects.deinit(allocator);
        const canvas = tagRect(&harness, view.canvas_tag) orelse return error.NoCanvas;
        for (graph.nodes, 0..) |node, index| {
            const rect = tagRect(&harness, view.node_tags[index]) orelse return error.NoNode;
            // On the layout's rectangle, a pixel either way for the snap.
            try std.testing.expectApproxEqAbs(node.rect.w * scale, rect.w, 1.01);
            try std.testing.expectApproxEqAbs(node.rect.h * scale, rect.h, 1.01);
            try std.testing.expectApproxEqAbs(canvas.x + (view.canvas_padding + node.rect.x) * scale, rect.x, 1.01);
            try rects.append(allocator, rect);
        }
        for (graph.edges, 0..) |_, index| try rects.append(allocator, tagRect(&harness, view.label_tags[index]) orelse return error.NoPill);
        for (rects.items, 0..) |first, index| {
            for (rects.items[index + 1 ..]) |second| try expect(!overlap(first, second));
            try expect(first.x >= canvas.x and first.y >= canvas.y);
            try expect(first.x + first.w <= canvas.x + canvas.w + 0.5 and first.y + first.h <= canvas.y + canvas.h + 0.5);
        }
        try expect(tagRect(&harness, view.parameters_tag) != null);
        try expect(tagRect(&harness, view.events_tag) != null);

        var lint = try harness.lintUi(&body, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!std.mem.endsWith(u8, finding.src_file, "state_graph_view.zig")) continue;
            std.debug.print("state graph lint @{d}: {s}:{d}: {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        try expectEqual(@as(usize, 0), ours);
    }
}
