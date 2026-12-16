//! **The example projects play** ("First hour";
//! docs/TEMPLATES.md → "Examples"): every example the welcome sheet offers,
//! opened as a fresh copy the way `zigame new --example` and the sheet's "Open
//! a copy" do, passes `check` and every one of its own `tests/*.lua` play tests
//! through the same `ops` the editor, the CLI and the agent call.
const std = @import("std");
const ops_mod = @import("ops.zig");
const project_mod = @import("../project/project.zig");
const templates = @import("../project/templates.zig");
const prompts = @import("../project/prompts.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "there are at least two example projects, each grown from a template that ships" {
    try expect(templates.examples.len >= 2);
    for (templates.examples) |example| {
        // An example is not a template: the gallery keeps the four.
        for (templates.all) |template| try expect(!std.mem.eql(u8, template.name, example.name));
        try expect(templates.find(example.based_on) != null);
        try expect(example.description.len > 0);
        // Found by name like a template, which is how `Project.create` makes it.
        try expectEqual(@as(?*const templates.Template, templates.findExample(example.name)), templates.find(example.name));
    }
}

test "every example opens as a copy that checks clean and passes its own play tests" {
    for (templates.examples) |example| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], example.name });
        defer allocator.free(root);
        var project = try project_mod.Project.createWithOptions(allocator, root, example.name, "Copy", .{ .git = false });
        project.deinit();

        const session = try Session.open(allocator, blocking_io.io(), root);
        defer session.deinit();
        try session.loadDefaultScene();

        const run = try session.ops().runTests(allocator, .{});
        defer Session.freeTestRunResult(allocator, run);
        for (run.cases) |case| {
            if (case.outcome == .failed) std.debug.print("{s}: FAIL {s} ({s}): {s}\n", .{ example.name, case.name, case.file, case.message });
        }
        try expectEqual(@as(u32, 0), run.failed);
        // Each example proves what it adds with tests of its own, not one.
        try expect(run.passed >= 5);

        const checked = try session.ops().check(allocator);
        defer Session.freeCheckResult(allocator, checked);
        for (checked.diagnostics) |diagnostic| {
            std.debug.print("{s}: check: {s}: {s}\n", .{ example.name, diagnostic.path orelse "-", diagnostic.message });
        }
        try expect(checked.ok);
        try expectEqual(@as(usize, 0), checked.diagnostics.len);

        // …and it offers three prompts of its own in the empty chat.
        const bytes = try session.project.readFile(allocator, prompts.file_name, prompts.max_file_bytes);
        defer allocator.free(bytes);
        try expectEqual(prompts.template_count, (try prompts.parse(allocator, bytes)).count);
    }
}
