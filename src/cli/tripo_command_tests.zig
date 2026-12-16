//! `zigame tripo …` (`tripo_command.zig`): the words it takes, the key kept
//! and never printed, and generate asking at a terminal — against the fake
//! Tripo, in a temporary project and a temporary key file.
const std = @import("std");
const args = @import("args.zig");
const command = @import("tripo_command.zig");
const ops_mod = @import("../ops/ops.zig");
const tripo = @import("../tripo/mod.zig");
const fake = @import("../tripo/fake_tripo.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("expected \"{s}\" in: {s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

/// A terminal that answers `typed`.
fn terminal(reader: *std.Io.Reader, interactive: bool) command.Terminal {
    return .{ .reader = reader, .interactive = interactive };
}

test "tripo command words: key actions take no project, a job's actions take one" {
    const status = try args.parse(&.{ "tripo", "key", "status" });
    try expectEqual(args.Command.tripo, status.command);
    try expectEqual(args.TripoKeyAction.status, status.tripo_key_action.?);
    try expect(status.dir == null);
    try std.testing.expectError(error.TooManyArguments, args.parse(&.{ "tripo", "key", "set", "tsk_on_the_command_line" }));

    const check = try args.parse(&.{ "tripo", ".", "check", "prop", "art/refs/crate.png", "--name", "crate" });
    try expectEqual(args.TripoAction.check, check.tripo_action.?);
    try expectEqualStrings(".", check.dir.?);
    try expectEqual(@as(usize, 2), check.rest().len);
    try expectEqualStrings("crate", check.name.?);

    const imported = try args.parse(&.{ "tripo", ".", "import", "crate", "--into", "props", "--fit-height", "0.5" });
    try expectEqual(args.TripoAction.import, imported.tripo_action.?);
    try expectEqualStrings("props", imported.into.?);

    const cleaned = try args.parse(&.{ "tripo", ".", "clean", "dealer", "--fit-height", "1.8", "--turn", "-90" });
    try expectEqual(args.TripoAction.clean, cleaned.tripo_action.?);
    try expectEqual(@as(?f32, 1.8), cleaned.fit_height);
    try expectEqual(@as(?f32, -90), cleaned.turn_degrees);
    try std.testing.expectError(error.InvalidOptionValue, args.parse(&.{ "tripo", ".", "clean", "dealer", "--turn", "left" }));

    try std.testing.expectError(error.UnknownTripoAction, args.parse(&.{ "tripo", ".", "spend" }));
    try std.testing.expectError(error.MissingArgument, args.parse(&.{ "tripo", "." }));
    try std.testing.expectError(error.MissingArgument, args.parse(&.{ "tripo", ".", "check", "prop" }));

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try args.usage(&out.writer);
    try expectContains(out.written(), "zigame tripo key set|clear|status");
    try expectContains(out.written(), args.toolDescription("tripo_poll"));
    try expectContains(out.written(), "zigame tripo <dir> clean <job>");
}

test "tripo command pictures: a prop takes one, a views preset one sheet or two to four views in Tripo's order" {
    const prop = command.picturesOf(.{ .action = .check, .words = &.{ "prop", "a.png" }, .name = "crate" }).?;
    try expectEqualStrings("a.png", prop.image);
    try expectEqualStrings("crate", prop.job);
    try expect(command.picturesOf(.{ .action = .check, .words = &.{ "prop", "a.png", "b.png" } }) == null);
    const sheet = command.picturesOf(.{ .action = .check, .words = &.{ "character", "sheet.png" } }).?;
    try expectEqualStrings("sheet.png", sheet.sheet);
    const views = command.picturesOf(.{ .action = .check, .words = &.{ "character_part", "f.png", "l.png", "b.png" } }).?;
    try expectEqualStrings("f.png", views.front);
    try expectEqualStrings("l.png", views.left);
    try expectEqualStrings("b.png", views.back);
    try expectEqualStrings("", views.right);
}

test "tripo key set reads the key at a terminal, status never prints it, clear forgets it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const path = try std.fs.path.join(allocator, &.{ buffer[0..length], "zigame", tripo.key.file_name });
    defer allocator.free(path);
    const io = blocking_io.io();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();

    // A pipe is never asked: the key would sit in a script.
    var piped: std.Io.Reader = .fixed("tsk_from_a_pipe\n");
    try expectEqual(command.exit_failure, try command.key(allocator, io, .set, path, terminal(&piped, false), &out.writer));
    try expectContains(out.written(), "run it in one");

    // A terminal's buffer is writable, and `set` wipes the key out of it after saving. A
    // reader over a string literal is not: macOS keeps literals in read-only pages, where
    // that wipe was a bus error.
    var typed_bytes = "  tsk_secret_value_123  \n".*;
    var typed: std.Io.Reader = .fixed(&typed_bytes);
    try expectEqual(command.exit_ok, try command.key(allocator, io, .set, path, terminal(&typed, true), &out.writer));
    try expect(std.mem.indexOf(u8, &typed_bytes, "tsk_secret") == null);
    const saved = (try tripo.key.load(allocator, io, path)).?;
    defer allocator.free(saved);
    try expectEqualStrings("tsk_secret_value_123", saved);

    var none: std.Io.Reader = .fixed("");
    try expectEqual(command.exit_ok, try command.key(allocator, io, .status, path, terminal(&none, false), &out.writer));
    try expectContains(out.written(), "Tripo key: set");
    try expectEqual(command.exit_ok, try command.key(allocator, io, .clear, path, terminal(&none, false), &out.writer));
    try expectContains(out.written(), "forgot the Tripo key");
    try expectEqual(command.exit_ok, try command.key(allocator, io, .status, path, terminal(&none, false), &out.writer));
    try expectContains(out.written(), "Tripo key: not set");
    try expect(std.mem.indexOf(u8, out.written(), "tsk_secret_value_123") == null);

    try expectEqual(command.exit_failure, try command.key(allocator, io, .status, null, terminal(&none, false), &out.writer));
    try expectContains(out.written(), "nowhere to keep a Tripo key");
}

test "tripo generate from the terminal asks yes, refuses without one, and sets and reads the budget" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    const key_file = try std.fs.path.join(allocator, &.{ buffer[0..length], "config", tripo.key.file_name });
    defer allocator.free(key_file);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Tripo CLI", .{ .git = true });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    var server: fake.FakeTripo = .{};
    session.asset_host.fetcher = server.fetcher();
    session.tripo_host.key_file = key_file;
    session.tripo_host.now = 1_794_477_845;
    try tripo.key.save(allocator, blocking_io.io(), key_file, "tsk_test_key");

    const pixels = try allocator.alloc(u8, 1024 * 1024 * 4);
    defer allocator.free(pixels);
    @memset(pixels, 0);
    for (200..900) |y| for (300..700) |x| {
        pixels[(y * 1024 + x) * 4 + 1] = 160;
        pixels[(y * 1024 + x) * 4 + 3] = 255;
    };
    const picture = try png.encodeRgba(allocator, 1024, 1024, pixels);
    defer allocator.free(picture);
    try session.project.writeFile("art/refs/crate.png", picture);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const words: []const []const u8 = &.{ "prop", "art/refs/crate.png" };

    var none: std.Io.Reader = .fixed("");
    try expectEqual(command.exit_ok, try command.project(arena, session, .{ .action = .check, .words = words }, terminal(&none, false), &out.writer));
    try expectContains(out.written(), "summary: Tripo prop from crate.png: about 60 credits (budget left 500)");

    var piped: std.Io.Reader = .fixed("yes\n");
    try expectEqual(command.exit_failure, try command.project(arena, session, .{ .action = .generate, .words = words }, terminal(&piped, false), &out.writer));
    try expectContains(out.written(), "asked at a terminal");
    var declined: std.Io.Reader = .fixed("no\n");
    try expectEqual(command.exit_failure, try command.project(arena, session, .{ .action = .generate, .words = words }, terminal(&declined, true), &out.writer));
    try expectContains(out.written(), "not sent");
    try expectEqual(@as(u32, 0), server.uploads + server.creates);

    var agreed: std.Io.Reader = .fixed("yes\n");
    try expectEqual(command.exit_ok, try command.project(arena, session, .{ .action = .generate, .words = words }, terminal(&agreed, true), &out.writer));
    try expectContains(out.written(), "spend about 60 credits? Type yes");
    // Each step is said as it starts, as the editor's Tripo card shows it.
    try expectContains(out.written(), "  uploading art/refs/crate.png (1 of 1)\n  creating the task\n");
    try expectContains(out.written(), "sent: Tripo task task_1, recorded in art/tripo/crate/job.json");
    try expectEqual(@as(u32, 1), server.creates);

    try expectEqual(command.exit_ok, try command.project(arena, session, .{ .action = .poll, .words = &.{"crate"} }, terminal(&none, false), &out.writer));
    try expectContains(out.written(), "job crate: queued (40 %)");

    try expectEqual(command.exit_ok, try command.project(arena, session, .{ .action = .budget, .words = &.{"200"} }, terminal(&none, false), &out.writer));
    try expectEqual(command.exit_ok, try command.project(arena, session, .{ .action = .budget, .words = &.{} }, terminal(&none, false), &out.writer));
    try expectContains(out.written(), "Tripo budget: 200 credits; the jobs have spent or hold 60, so 140 are left");
    try expectEqual(command.exit_ok, try command.project(arena, session, .{ .action = .jobs, .words = &.{} }, terminal(&none, false), &out.writer));
    try expectContains(out.written(), "crate: prop queued, task task_1");
    try expect(std.mem.indexOf(u8, out.written(), "tsk_test_key") == null);
}
