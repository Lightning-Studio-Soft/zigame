//! **A try that stops says what stopped it, and one zigame at a time is at
//! it** (`upgrade_ops.zig`, the job and its turn).
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const upgrade_ops = @import("upgrade_ops.zig");
const common = @import("upgrade_ops_tests.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Bench = common.Bench;
const expectEqual = std.testing.expectEqual;
const expectSays = common.expectSays;
const write = common.write;

const Action = @FieldType(api.UpgradeRequest, "action");

/// The answer to `action`, in `arena`.
fn ask(arena: Allocator, bench: *Bench, action: Action) ![]const u8 {
    const said = try bench.call(.{ .action = action });
    defer allocator.free(said);
    return arena.dupe(u8, said);
}

fn setMode(path: []const u8, mode: std.posix.mode_t) void {
    Dir.cwd().setFilePermissions(io, path, .fromMode(mode), .{}) catch {};
}

test "upgrade project: a file of the project that cannot be read stops the try, which names it, and it is tried again once it can" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try bench.init(.{});
    defer bench.deinit();
    try write(arena, bench.root, "notes/plan.txt", "the plan\n");
    const locked = try std.fs.path.join(arena, &.{ bench.root, "notes/plan.txt" });
    setMode(locked, 0);
    defer setMode(locked, 0o644);
    // Nothing is kept from an administrator.
    if (Dir.cwd().access(io, locked, .{ .read = true })) |_| return error.SkipZigTest else |_| {}

    const failed = try bench.tryAndWait(.{});
    defer allocator.free(failed);
    try expectSays(failed, "\"state\": \"failed\"");
    try expectSays(failed, "the try stopped: notes/plan.txt could not be read");
    try expectSays(failed, "\"from\": \"1.0.0\"");
    try expectSays(failed, "\"copy\": \"\"");
    try expectEqual(0, bench.fake.calls.items.len);

    setMode(locked, 0o644);
    for ([_]Action{ .again, .start }) |action| {
        const reported = try bench.tryAndWait(.{ .action = action });
        defer allocator.free(reported);
        try expectSays(reported, "\"state\": \"reported\"");
        // As it was left: a try with nothing in it yet is started over by either.
        const state = upgrade_ops.tryFolder(bench.session, arena).?;
        try write(arena, state, upgrade_ops.state_file, try std.fmt.allocPrint(arena, "{{\"project\": \"{s}\", \"from\": \"1.0.0\", \"to\": \"1.2.0\"}}", .{bench.root}));
        try Dir.cwd().deleteFile(io, try std.fs.path.join(arena, &.{ state, upgrade_ops.report_file }));
    }
}

test "upgrade project: a cache folder that takes nothing stops the try, and the answer says so though no file can" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try bench.init(.{});
    defer bench.deinit();
    // A file where the folder goes: no folder is made there on any system.
    const full = try bench.fixture.sandbox.join(&.{"full"});
    defer allocator.free(full);
    try Dir.cwd().writeFile(io, .{ .sub_path = full, .data = "" });
    bench.session.upgrade_host.folder = try std.fs.path.join(arena, &.{ full, "upgrades" });
    const failed = try bench.tryAndWait(.{});
    defer allocator.free(failed);
    try expectSays(failed, "\"state\": \"failed\"");
    try expectSays(failed, "could not be written: there is a file where its folder goes");
    // It is said as often as it is asked, and a new try lets go of it.
    try expectSays(try ask(arena, &bench, .report), "\"state\": \"failed\"");
    bench.session.upgrade_host.folder = bench.folder;
    const reported = try bench.tryAndWait(.{});
    defer allocator.free(reported);
    try expectSays(reported, "\"state\": \"reported\"");
}

test "upgrade project: while one zigame plays the try, another says so and leaves it alone" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var go_on: std.atomic.Value(bool) = .init(false);
    var bench: Bench = .{};
    try bench.init(.{});
    defer bench.deinit();
    bench.fake.hold = &go_on;
    defer go_on.store(true, .release);
    const started = try ask(arena, &bench, .start);
    try expectSays(started, "\"state\": \"started\"");
    while (upgrade_ops.progress(bench.session).? != .old_engine) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};

    // A terminal beside the editor.
    const other = try ops_mod.Session.open(allocator, io, bench.root);
    defer other.deinit();
    other.engine_versions_host = bench.session.engine_versions_host;
    other.upgrade_host = .{ .folder = bench.folder, .player = bench.fake.player(), .own_program = "/opt/zigame-1.2.0/zigame" };
    const looked = try other.ops().upgradeProject(allocator, .{ .action = .report });
    defer allocator.free(looked);
    try expectSays(looked, "\"state\": \"running\"");
    try expectSays(looked, upgrade_ops.played_elsewhere);
    for ([_]Action{ .start, .again, .take, .leave }) |action| {
        const refused = try other.ops().upgradeProject(allocator, .{ .action = action });
        defer allocator.free(refused);
        try expectSays(refused, "\"state\": \"refused\"");
        try expectSays(refused, "another zigame is playing this project's try right now");
    }

    go_on.store(true, .release);
    while (upgrade_ops.progress(bench.session) != null) std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    try expectEqual(2, bench.fake.calls.items.len);
    // Played, it is anybody's.
    const reported = try other.ops().upgradeProject(allocator, .{ .action = .report });
    defer allocator.free(reported);
    try expectSays(reported, "\"state\": \"reported\"");
}

test "upgrade project: an older zigame that does not start is one side less, not no differences, and is asked again with the copy" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try bench.init(.{});
    defer bench.deinit();
    try write(arena, bench.root, "fixed.txt", "every test passes\n");
    bench.fake.dead = "1.0.0";
    const alone = try bench.tryAndWait(.{});
    defer allocator.free(alone);
    try expectSays(alone, "\"one_sided\": true");
    try expectSays(alone, "zigame 1.0.0 is on this computer, but nothing of it ran: ended by signal 4");
    // What kept it is gone.
    bench.fake.dead = "";
    const both = try bench.tryAndWait(.{ .action = .again });
    defer allocator.free(both);
    try expectSays(both, "\"one_sided\": false");
    try expectSays(both, "0 differences, the worst first");
    try expectEqual(2, bench.fake.count("1.0.0"));
}

test "upgrade project: leaving a try whose copy cannot be deleted yet says so, and there is no try all the same" {
    if (!std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bench: Bench = .{};
    try bench.init(.{});
    defer bench.deinit();
    allocator.free(try bench.tryAndWait(.{}));
    // One of the report's pictures is open in another program.
    const folder = upgrade_ops.tryFolder(bench.session, arena).?;
    const pictures = try std.fs.path.join(arena, &.{ folder, "new" });
    setMode(pictures, 0o555);
    defer setMode(pictures, 0o755);
    if (Dir.cwd().access(io, pictures, .{ .write = true })) |_| return error.SkipZigTest else |_| {}
    const left = try ask(arena, &bench, .leave);
    try expectSays(left, "\"state\": \"left\"");
    try expectSays(left, "could not be deleted yet");
    try expectSays(try ask(arena, &bench, .report), "\"state\": \"none\"");

    // The next one needs its place, and says so while it cannot have it.
    const failed = try bench.tryAndWait(.{});
    defer allocator.free(failed);
    try expectSays(failed, "\"state\": \"failed\"");
    try expectSays(failed, "could not be deleted");
    setMode(pictures, 0o755);
    const reported = try bench.tryAndWait(.{});
    defer allocator.free(reported);
    try expectSays(reported, "\"state\": \"reported\"");
}
