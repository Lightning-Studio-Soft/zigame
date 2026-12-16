//! **The editor says which engine it is**: the F1 sheet — the
//! one place the editor talks about itself — carries `zigame <version>` in its
//! header, from `version.zig`, measured through the dump like every other
//! piece of the chrome (docs/TESTING.md → "The UI dump and lint").
//!
//! A machine with no headless GPU adapter skips, like every other pane test.
const std = @import("std");

const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const preview_pane = @import("preview_pane.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const version = @import("../version.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A throwaway sandbox project with no git (the sheet reads nothing of it).
fn makeProject(root_out: *[]u8) !void {
    var tmp = std.testing.tmpDir(.{});
    // Not cleaned up here: `tmpDir` removes the whole tree when the process ends.
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    var project = try project_mod.Project.createWithOptions(allocator, root, "sandbox3d", "About", .{ .git = false });
    project.deinit();
    root_out.* = root;
}

fn widgetTagged(dump: *const ui_dump.Dump, tag: []const u8) ?*const ui_lint.Widget {
    for (dump.frame.widgets) |*widget| {
        if (std.mem.eql(u8, widget.tag, tag)) return widget;
    }
    return null;
}

test "the F1 sheet names the engine version in its header, whole and clean at 1.0 and 1.75" {
    try expectEqualStrings("zigame " ++ version.engine, preview_pane.version_caption);

    var root: []u8 = undefined;
    try makeProject(&root);
    defer allocator.free(root);
    const session = try ops_mod.Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();

    for ([_]f32{ 1.0, 1.75 }) |scale| {
        var run = ui_dump.Run.open(allocator, session, .preview, scale, .rest) catch |err| switch (err) {
            error.SkipZigTest => return error.SkipZigTest,
            else => return err,
        };
        defer run.deinit();
        run.scene.preview.show_shortcuts = true;
        try run.settle(ui_dump.Run.settle_frames);

        var dump = try run.capture(allocator);
        defer dump.deinit();
        const sheet = widgetTagged(&dump, preview_pane.shortcut_sheet_tag) orelse return error.NoSheet;
        const caption = widgetTagged(&dump, preview_pane.version_caption_tag) orelse {
            std.debug.print("scale {d}: the F1 sheet has no widget tagged {s}\n", .{ scale, preview_pane.version_caption_tag });
            return error.NoVersionCaption;
        };
        // What it shows is the version, as dvui drew it.
        try expectEqualStrings(preview_pane.version_caption, caption.text);

        // Inside the sheet, on its first row: the header, beside the title
        // and the close button — not a line lost at the bottom of the list.
        const outer = sheet.physical;
        const inner = caption.physical;
        try expect(inner.x >= outer.x - 0.5 and inner.x + inner.w <= outer.x + outer.w + 0.5);
        try expect(inner.y >= outer.y - 0.5);
        try expect(inner.y + inner.h <= outer.y + 80 * scale);

        // And the layout rules have nothing to say about it: not clipped, not
        // overlapping the title or the close button, on the sheet's grid.
        var findings = try dump.lint(allocator, .{});
        defer findings.deinit();
        for (findings.items) |finding| {
            if (!std.mem.eql(u8, finding.widget, preview_pane.version_caption_tag)) continue;
            std.debug.print("scale {d}: {s}: {s}\n", .{ scale, @tagName(finding.rule), finding.message });
            return error.VersionCaptionLint;
        }
    }
}
