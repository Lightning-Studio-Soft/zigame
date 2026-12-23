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
const components = @import("../components/mod.zig");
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

test "every example has a menu on a key and on a controller, with the player's controls and accessibility on it" {
    var without: std.ArrayList([]const u8) = .empty;
    defer without.deinit(allocator);
    for (templates.examples) |example| {
        if (!try leadsToSettings(example.name)) try without.append(allocator, example.name);
    }
    for (without.items) |name| std.debug.print("{s}: no way to the player's own controls\n", .{name});
    try expectEqual(@as(usize, 0), without.items.len);
}

/// Pressed as a player would: the menu opens over the running game, each of
/// the two pages from its button, back to the menu, and back to the game.
fn leadsToSettings(name: []const u8) !bool {
    errdefer std.debug.print("{s}\n", .{name});
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = try std.fs.path.join(allocator, &.{ buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)], name });
    defer allocator.free(root);
    var project = try project_mod.Project.createWithOptions(allocator, root, name, "Copy", .{ .git = false });
    project.deinit();
    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();

    const opens = session.input_map.find("pause") orelse return false;
    var key, var button = .{ false, false };
    for (opens.slice()) |*binding| {
        key = key or binding.source == .key;
        button = button or binding.source == .button;
    }
    try expect(key and button);
    try session.ops().setPlayState(.playing);
    try session.ops().step(3);
    try tap(session, "pause");
    for ([_][]const u8{ "controls", "accessibility" }) |page| {
        if (!try walkTo(session, page)) return false;
        try tap(session, "ui_accept");
        try std.testing.expectEqualStrings(page, session.screens.front().?.name());
        try tap(session, "ui_back");
        try std.testing.expectEqualStrings("pause", session.screens.front().?.name());
    }
    try tap(session, "ui_back");
    try expect(session.screens.front() == null);
    return true;
}

fn tap(session: *Session, action: []const u8) !void {
    try session.ops().injectInput(.{ .kind = .action, .name = action, .frames = 2 });
    try session.ops().step(4);
}

/// Down the menu that is up, to the button that shows `page`.
fn walkTo(session: *Session, page: []const u8) !bool {
    for (0..8) |_| {
        const menu = session.screens.front() orelse return false;
        if (menu.world.getComponent(menu.focus, components.Button)) |button| {
            for (&button.reactions) |*row| {
                if (row.do == .show_screen and std.mem.eql(u8, row.getTarget(), page)) return true;
            }
        }
        try tap(session, "ui_down");
    }
    return false;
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
