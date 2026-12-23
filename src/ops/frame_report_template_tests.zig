//! **Every template and every example, just made and asked once** (docs/
//! TESTING.md → "Why is it slow?"): nobody has added anything to it, so the
//! answer has to be that it is fast enough, however cold the first pictures
//! were. Here on a graphics card whose times are written down; on the real
//! one it is `gpu/frame_report_template_tests.zig`.
const std = @import("std");
const ops_mod = @import("ops.zig");
const templates = @import("../project/templates.zig");
const Card = @import("frame_report_fixture.zig").Card;

const Session = ops_mod.Session;
const testing = std.testing;
const allocator = std.testing.allocator;

test "every template is fast enough, asked once right after the start" {
    for (&(templates.all ++ templates.examples)) |*template| {
        errdefer std.debug.print("of the template {s}\n", .{template.name});
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], template.name });
        defer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, template.name, "Copy", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, testing.io, root);
        defer session.deinit();
        try session.loadDefaultScene();
        // Two milliseconds a picture, once it is warm.
        var card = Card{ .plain_ns = 2 * std.time.ns_per_ms, .cold_ns = &.{ 86 * std.time.ns_per_ms, 30 * std.time.ns_per_ms } };
        defer card.leave();
        session.setPerfClock(card.clock());
        defer session.setPerfClock(null);
        session.setRenderer(card.renderer());
        card.session = session;
        for ([_]u32{ 2, 90 }) |frames| {
            card.pictures = 0;
            try session.ops().setPlayState(.playing);
            try session.ops().step(frames);
            const answer = try session.ops().perfReport(allocator, .{});
            defer answer.deinit();
            errdefer std.debug.print("after {d} frames: {s} {s}\n", .{ frames, answer.report.verdict, if (answer.report.culprit()) |found| found.what else "" });
            try testing.expect(std.mem.startsWith(u8, answer.report.verdict, "Fast enough: "));
            try testing.expect(!answer.report.over);
            try testing.expectApproxEqAbs(2, answer.report.gpu_ms.?, 0.001);
            try session.ops().setPlayState(.stopped);
        }
    }
}
