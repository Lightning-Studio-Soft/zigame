//! The test runner (`runner.zig`) runs one binary as shards: every test in
//! exactly one shard, in both ways a test binary is run (the `--listen=-`
//! protocol `zig build` speaks, and a plain run), each shard in a world of its
//! own. The binary is `fixture_tests.zig`, built by `build.zig` with this
//! runner; its path comes in as `runner_paths.fixture_exe`.
const std = @import("std");
const builtin = @import("builtin");
const runner_paths = @import("runner_paths");
const fileOf = @import("shard.zig").fileOf;
const Weights = @import("shard.zig").Weights;

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const Status = std.zig.Server.Message.TestResults.Status;

const allocator = testing.allocator;
const io = testing.io;

test {
    _ = @import("shard_tests.zig");
    _ = @import("environment_tests.zig");
}

/// What the fixture holds: twelve tests in three files, one failing, and one
/// skipped (two off Windows, where the one that leaves a program running
/// skips). Three files, so three shards each get one (a shard deals whole files).
const fixture_test_count = 12;
const fixture_skips: usize = if (builtin.os.tag == .windows) 1 else 2;

/// Where the runner reads what its process holds in memory (`<file>.cpu`'s
/// fifth and sixth fields): its committed bytes on Windows, its resident ones
/// on Linux.
const memory_read = builtin.os.tag == .windows or builtin.os.tag == .linux;

/// How long the runner's output may stay open after it exits. The program the
/// fixture leaves running lives about a minute.
const output_ends_within_ms = 15_000;

/// A folder for the worlds, and the environment the fixture starts with: the
/// runner's world must replace its temp folder and home and drop a settings
/// path that came in from outside.
const Rig = struct {
    tmp: testing.TmpDir,
    root: []u8,
    environ: std.process.Environ.Map,

    fn init() !Rig {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(root);
        var environ = try testing.environ.createMap(allocator);
        errdefer environ.deinit();
        try environ.put("ZIGAME_PERMISSIONS", "a settings file that is not the test's");
        return .{ .tmp = tmp, .root = root, .environ = environ };
    }

    fn deinit(rig: *Rig) void {
        rig.environ.deinit();
        allocator.free(rig.root);
        rig.tmp.cleanup();
    }

    /// `--world=<root>/<name>`, and tells the fixture's world test that its
    /// folders must lie in there. Caller frees.
    fn worldArg(rig: *Rig, name: []const u8) ![]u8 {
        const folder = try std.fs.path.join(allocator, &.{ rig.root, name });
        defer allocator.free(folder);
        try rig.environ.put("FIXTURE_WORLDS", folder);
        return std.fmt.allocPrint(allocator, "--world={s}", .{folder});
    }

    /// Whether world `name` was made and is empty again: the process removed
    /// its own folder in it when it ended its run.
    fn leftEmpty(rig: *const Rig, name: []const u8) !bool {
        var dir = try rig.tmp.dir.openDir(io, name, .{ .iterate = true });
        defer dir.close(io);
        var entries = dir.iterate();
        return try entries.next(io) == null;
    }
};

/// One shard's run over the protocol: the names it reported and each one's
/// result, in its own order.
const Served = struct {
    names: std.ArrayList([]u8) = .empty,
    statuses: std.ArrayList(Status) = .empty,

    fn deinit(served: *Served) void {
        for (served.names.items) |name| allocator.free(name);
        served.names.deinit(allocator);
        served.statuses.deinit(allocator);
    }
};

/// Runs the fixture as `zig build` does, with `options` too: asks for its tests,
/// runs each by the index it reported, and checks the result names that index.
fn serve(rig: *Rig, shard: ?[]const u8, world: []const u8, options: []const []const u8) !Served {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, runner_paths.fixture_exe);
    if (shard) |text| try argv.append(allocator, text);
    if (shard != null) try rig.environ.put("FIXTURE_SHARDED", "1") else _ = rig.environ.swapRemove("FIXTURE_SHARDED");
    const world_arg = try rig.worldArg(world);
    defer allocator.free(world_arg);
    try argv.appendSlice(allocator, &.{ world_arg, "--seed=0x2a", "--listen=-" });
    try argv.appendSlice(allocator, options);

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = &rig.environ,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    var in_buffer: [16 * 1024]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &in_buffer);
    var out_buffer: [64]u8 = undefined;
    var writer = child.stdin.?.writerStreaming(io, &out_buffer);
    const client: std.zig.Client = .{ .in = &reader.interface, .out = &writer.interface };

    var header = try client.receiveMessage();
    try expectEqual(std.zig.Server.Message.Tag.zig_version, header.tag);
    try client.in.discardAll(header.bytes_len);

    try client.serveBodylessMessage(.query_test_metadata);
    header = try client.receiveMessage();
    try expectEqual(std.zig.Server.Message.Tag.test_metadata, header.tag);
    const body = try client.in.take(header.bytes_len);
    var body_reader: std.Io.Reader = .fixed(body);
    const counts = try body_reader.takeStruct(std.zig.Server.Message.TestMetadata, .little);
    const name_offsets = try allocator.alloc(u32, counts.tests_len);
    defer allocator.free(name_offsets);
    for (name_offsets) |*offset| offset.* = try body_reader.takeInt(u32, .little);
    for (0..counts.tests_len) |_| try expectEqual(@as(u32, 0), try body_reader.takeInt(u32, .little));
    const string_bytes = try body_reader.take(counts.string_bytes_len);

    var served: Served = .{};
    errdefer served.deinit();
    for (name_offsets) |offset| {
        const name = try allocator.dupe(u8, std.mem.sliceTo(string_bytes[offset..], 0));
        served.names.append(allocator, name) catch |err| {
            allocator.free(name);
            return err;
        };
    }

    for (0..counts.tests_len) |local| {
        try client.serveRunTest(@intCast(local));
        header = try client.receiveMessage();
        try expectEqual(std.zig.Server.Message.Tag.test_started, header.tag);
        try client.in.discardAll(header.bytes_len);
        header = try client.receiveMessage();
        try expectEqual(std.zig.Server.Message.Tag.test_results, header.tag);
        const results = try client.in.takeStruct(std.zig.Server.Message.TestResults, .little);
        // The index the build runner sent, not the test's place in the binary.
        try expectEqual(@as(u32, @intCast(local)), results.index);
        try served.statuses.append(allocator, results.flags.status);
    }
    try client.serveBodylessMessage(.exit);
    // The output ends when the runner exits, whatever its tests left running.
    const asked = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    _ = try reader.interface.discardRemaining();
    try expectPromptEnd(asked);
    const term = try child.wait(io);
    try expect(term.success());
    return served;
}

/// Fails when the runner's output stayed open long past its exit: a program
/// a test left running held it (the fixture leaves one for about a minute).
fn expectPromptEnd(since_ms: i64) !void {
    const waited = std.Io.Timestamp.now(io, .awake).toMilliseconds() - since_ms;
    if (waited > output_ends_within_ms) {
        std.debug.print("the runner's output stayed open {d} ms\n", .{waited});
        return error.OutputHeldOpen;
    }
}

fn countOf(statuses: []const Status, wanted: Status) usize {
    var count: usize = 0;
    for (statuses) |status| count += @intFromBool(status == wanted);
    return count;
}

test "over zig build's protocol, three shards report and run every test of the binary exactly once" {
    var rig = try Rig.init();
    defer rig.deinit();
    var whole = try serve(&rig, null, "whole", &.{});
    defer whole.deinit();
    try expectEqual(@as(usize, fixture_test_count), whole.names.items.len);

    var seen: [fixture_test_count]u32 = @splat(0);
    var total: usize = 0;
    var passed: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;
    var world_passes: usize = 0;
    var shard_of: [fixture_test_count]usize = undefined;
    for ([_][]const u8{ "--shard=1/3", "--shard=2/3", "--shard=3/3" }, [_][]const u8{ "one", "two", "three" }, 0..) |shard, world, number| {
        var served = try serve(&rig, shard, world, &.{});
        defer served.deinit();
        // Each shard reports only its own tests, so zig build's totals add up,
        // and each has some: the fixture's three files are one a shard.
        try expect(served.names.items.len > 0);
        try expect(served.names.items.len < fixture_test_count);
        total += served.names.items.len;
        for (served.names.items) |name| {
            for (whole.names.items, 0..) |whole_name, index| {
                if (std.mem.eql(u8, name, whole_name)) {
                    seen[index] += 1;
                    shard_of[index] = number;
                }
            }
        }
        passed += countOf(served.statuses.items, .pass);
        skipped += countOf(served.statuses.items, .skip);
        failed += countOf(served.statuses.items, .fail);
        for (served.names.items, served.statuses.items) |name, status| {
            if (std.mem.indexOf(u8, name, "fixture world") != null and status == .pass) world_passes += 1;
        }
        try expect(try rig.leftEmpty(world));
    }
    try expectEqual(@as(usize, fixture_test_count), total);
    for (seen) |times| try expectEqual(@as(u32, 1), times);
    // A file's tests all ran in one shard, so a run they share is made once.
    for (whole.names.items, 0..) |name, index| {
        for (whole.names.items[0..index], shard_of[0..index]) |earlier, earlier_shard| {
            if (std.mem.eql(u8, fileOf(name), fileOf(earlier))) try expectEqual(earlier_shard, shard_of[index]);
        }
    }
    try expectEqual(countOf(whole.statuses.items, .pass), passed);
    try expectEqual(fixture_test_count - 1 - fixture_skips, passed);
    try expectEqual(fixture_skips, skipped);
    try expectEqual(@as(usize, 1), failed);
    // The world test ran in one shard and found every folder in that shard's world.
    try expectEqual(@as(usize, 1), world_passes);
}

/// `k/n fixture_tests.test.fixture one...OK`: the line a plain run prints for
/// each test (and not a line of a failing test's trace).
fn isTestLine(line: []const u8) bool {
    const space = std.mem.indexOfScalar(u8, line, ' ') orelse return false;
    const place = line[0..space];
    const slash = std.mem.indexOfScalar(u8, place, '/') orelse return false;
    _ = std.fmt.parseUnsigned(u32, place[0..slash], 10) catch return false;
    _ = std.fmt.parseUnsigned(u32, place[slash + 1 ..], 10) catch return false;
    return std.mem.indexOf(u8, line, "test.fixture ") != null and std.mem.indexOf(u8, line, "...") != null;
}

test "a plain run of one shard runs only its tests, says which shard it is, and names a failing test" {
    var rig = try Rig.init();
    defer rig.deinit();
    var lines_seen: usize = 0;
    var failing_named = false;
    var world_ok = false;
    for ([_][]const u8{ "--shard=1/2", "--shard=2/2" }, [_][]const u8{ "1/2", "2/2" }, [_][]const u8{ "a", "b" }) |shard, label, world| {
        const world_arg = try rig.worldArg(world);
        defer allocator.free(world_arg);
        try rig.environ.put("FIXTURE_SHARDED", "1");
        const started = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        const result = try std.process.run(allocator, io, .{
            .argv = &.{ runner_paths.fixture_exe, shard, world_arg },
            .environ_map = &rig.environ,
        });
        try expectPromptEnd(started);
        defer allocator.free(result.stdout);
        defer allocator.free(result.stderr);
        const header = try std.fmt.allocPrint(allocator, "shard {s}: ", .{label});
        defer allocator.free(header);
        try expect(std.mem.indexOf(u8, result.stderr, header) != null);
        // One `k/n name...` line per test the shard ran, and each shard ran
        // some: the fixture's three files go two to one shard, one to the other.
        var lines = std.mem.splitScalar(u8, result.stderr, '\n');
        const seen_before = lines_seen;
        while (lines.next()) |line| {
            if (!isTestLine(line)) continue;
            lines_seen += 1;
            if (std.mem.indexOf(u8, line, "fixture fails...FAIL") != null) failing_named = true;
            if (std.mem.indexOf(u8, line, "fixture world") != null and std.mem.endsWith(u8, line, "...OK")) world_ok = true;
        }
        try expect(lines_seen > seen_before);
        try expect(try rig.leftEmpty(world));
    }
    try expectEqual(@as(usize, fixture_test_count), lines_seen);
    try expect(failing_named);
    try expect(world_ok);
}

test "--times writes each test's wall time, and next to it what each cost: CPU time, programs started, the cleanup and the memory held, then the whole process" {
    var rig = try Rig.init();
    defer rig.deinit();
    const world_arg = try rig.worldArg("times");
    defer allocator.free(world_arg);
    const times_path = try std.fs.path.join(allocator, &.{ rig.root, "times", "all-1-of-1.tsv" });
    defer allocator.free(times_path);
    const times_arg = try std.fmt.allocPrint(allocator, "--times={s}", .{times_path});
    defer allocator.free(times_arg);
    const started = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const result = try std.process.run(allocator, io, .{
        .argv = &.{ runner_paths.fixture_exe, world_arg, times_arg },
        .environ_map = &rig.environ,
    });
    try expectPromptEnd(started);
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    // The weights' shape, unchanged: `<nanoseconds>\t<name>`, a line a test
    // (and `#` lines between them, which the next tests read).
    const times = try rig.tmp.dir.readFileAlloc(io, "times/all-1-of-1.tsv", allocator, .limited(1 << 20));
    defer allocator.free(times);
    var timed: usize = 0;
    var time_lines = std.mem.tokenizeScalar(u8, times, '\n');
    while (time_lines.next()) |line| {
        if (line[0] == '#') continue;
        var fields = std.mem.splitScalar(u8, line, '\t');
        _ = try std.fmt.parseUnsigned(u64, fields.first(), 10);
        try expect(std.mem.indexOf(u8, fields.rest(), "test.fixture ") != null);
        timed += 1;
    }
    try expectEqual(@as(usize, fixture_test_count), timed);

    // `<wall>\t<cpu>\t<programs>\t<cleanup>\t<memory>\t<peak>\t<name>`, then `(process)`.
    const costs = try rig.tmp.dir.readFileAlloc(io, "times/all-1-of-1.tsv.cpu", allocator, .limited(1 << 20));
    defer allocator.free(costs);
    var costed: usize = 0;
    var process_line = false;
    var programs_started: u64 = 0;
    var peak_so_far: u64 = 0;
    var cost_lines = std.mem.tokenizeScalar(u8, costs, '\n');
    while (cost_lines.next()) |line| {
        try expect(!process_line); // `(process)` is the last line
        var fields = std.mem.splitScalar(u8, line, '\t');
        const wall = try std.fmt.parseUnsigned(u64, fields.next().?, 10);
        const cpu = try std.fmt.parseUnsigned(u64, fields.next().?, 10);
        const programs = try std.fmt.parseUnsigned(u64, fields.next().?, 10);
        _ = try std.fmt.parseUnsigned(u64, fields.next().?, 10);
        const memory = try std.fmt.parseUnsigned(u64, fields.next().?, 10);
        const peak = try std.fmt.parseUnsigned(u64, fields.next().?, 10);
        const name = fields.rest();
        if (memory_read) {
            // What the process held: a running program holds at least its
            // own code and stack. The peak counts what it holds now, and
            // never falls.
            try expect(memory > 1 << 16);
            try expect(peak >= memory);
            try expect(peak >= peak_so_far);
            peak_so_far = peak;
        }
        if (std.mem.eql(u8, name, "(process)")) {
            process_line = true;
            try expect(wall > 0);
            try expect(cpu > 0);
            continue;
        }
        try expect(std.mem.indexOf(u8, name, "test.fixture ") != null);
        if (std.mem.indexOf(u8, name, "fixture leaves a program running") != null) programs_started = programs;
        costed += 1;
    }
    try expectEqual(@as(usize, fixture_test_count), costed);
    try expect(process_line);
    // Windows counts the programs a test started (the fixture's ping).
    if (builtin.os.tag == .windows) try expectEqual(@as(u64, 1), programs_started);
}

test "a times file names each test as it starts, so a run cut short names the test it was in, and still reads as weights" {
    var rig = try Rig.init();
    defer rig.deinit();
    const world_arg = try rig.worldArg("times");
    defer allocator.free(world_arg);
    const times_path = try std.fs.path.join(allocator, &.{ rig.root, "times.tsv" });
    defer allocator.free(times_path);
    const times_arg = try std.fmt.allocPrint(allocator, "--times={s}", .{times_path});
    defer allocator.free(times_arg);
    const result = try std.process.run(allocator, io, .{
        .argv = &.{ runner_paths.fixture_exe, world_arg, times_arg },
        .environ_map = &rig.environ,
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    const bytes = try rig.tmp.dir.readFileAlloc(io, "times.tsv", allocator, .limited(1 << 20));
    defer allocator.free(bytes);
    // `# started <name>` before each test, `<nanoseconds>\t<name>` after it.
    var started: usize = 0;
    var timed: usize = 0;
    var open: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "# started ")) {
            try expectEqual(@as(?[]const u8, null), open);
            open = line["# started ".len..];
            started += 1;
            continue;
        }
        if (std.mem.startsWith(u8, line, "# passed ") or std.mem.startsWith(u8, line, "# of ")) continue;
        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse return error.MalformedTimesLine;
        try testing.expectEqualStrings(open orelse return error.TimeBeforeStart, line[tab + 1 ..]);
        open = null;
        timed += 1;
    }
    try expectEqual(@as(usize, fixture_test_count), started);
    try expectEqual(@as(usize, fixture_test_count), timed);
    var weights = try Weights.parse(allocator, bytes);
    defer weights.deinit(allocator);
    try expectEqual(@as(u32, fixture_test_count), weights.map.count());
}

/// The rest of each line of a times file that begins with `start`, one a line. Caller frees.
fn linesWith(bytes: []const u8, start: []const u8) ![]u8 {
    var found: std.ArrayList(u8) = .empty;
    errdefer found.deinit(allocator);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| if (std.mem.startsWith(u8, line, start)) try found.print(allocator, "{s}\n", .{line[start.len..]});
    return found.toOwnedSlice(allocator);
}

test "--leave leaves out what passed in another run, not what was skipped or failed there, and the times files account for every test" {
    for ([_][]const []const u8{ &.{"--listen=-"}, &.{} }) |way| {
        const served = way.len > 0;
        errdefer std.debug.print("over the protocol: {}\n", .{served});
        var rig = try Rig.init();
        defer rig.deinit();
        var said: [2][]u8 = undefined;
        var done: usize = 0;
        defer for (said[0..done]) |bytes| allocator.free(bytes);
        const leave_path = try std.fs.path.join(allocator, &.{ rig.root, "leave.txt" });
        defer allocator.free(leave_path);
        const leave_arg = try std.fmt.allocPrint(allocator, "--leave={s}", .{leave_path});
        defer allocator.free(leave_arg);
        for ([_][]const u8{ "first", "second" }, &said) |name, *bytes| {
            const times_path = try std.fs.path.join(allocator, &.{ rig.root, name });
            defer allocator.free(times_path);
            const times_arg = try std.fmt.allocPrint(allocator, "--times={s}.tsv", .{times_path});
            defer allocator.free(times_arg);
            const options: []const []const u8 = if (done == 0) &.{times_arg} else &.{ times_arg, leave_arg };
            if (served) {
                var ran = try serve(&rig, null, name, options);
                ran.deinit();
            } else {
                const world_arg = try rig.worldArg(name);
                defer allocator.free(world_arg);
                const argv = try std.mem.concat(allocator, []const u8, &.{ &.{ runner_paths.fixture_exe, world_arg }, options });
                defer allocator.free(argv);
                const result = try std.process.run(allocator, io, .{ .argv = argv, .environ_map = &rig.environ });
                allocator.free(result.stdout);
                allocator.free(result.stderr);
            }
            var file_buffer: [32]u8 = undefined;
            bytes.* = try rig.tmp.dir.readFileAlloc(io, try std.fmt.bufPrint(&file_buffer, "{s}.tsv", .{name}), allocator, .limited(1 << 20));
            done += 1;
            if (done == 1) {
                const passed = try linesWith(bytes.*, "# passed ");
                defer allocator.free(passed);
                try rig.tmp.dir.writeFile(io, .{ .sub_path = "leave.txt", .data = passed });
            }
        }
        const passed = try linesWith(said[0], "# passed ");
        defer allocator.free(passed);
        const elsewhere = try linesWith(said[1], "# elsewhere ");
        defer allocator.free(elsewhere);
        const started = try linesWith(said[1], "# started ");
        defer allocator.free(started);
        const again = try linesWith(said[1], "# passed ");
        defer allocator.free(again);
        try expectEqual(@as(usize, fixture_test_count - 1 - fixture_skips), std.mem.count(u8, passed, "\n"));
        try testing.expectEqualStrings(passed, elsewhere);
        try expectEqual(@as(usize, 1 + fixture_skips), std.mem.count(u8, started, "\n"));
        try testing.expectEqualStrings("", again);
        try expect(std.mem.indexOf(u8, started, "fixture fails\n") != null and std.mem.indexOf(u8, started, "fixture skips\n") != null);
        var of_buffer: [32]u8 = undefined;
        for (said) |bytes| try expect(std.mem.startsWith(u8, bytes, try std.fmt.bufPrint(&of_buffer, "# of {d}\n", .{fixture_test_count})));
    }
}

/// The fixture's tests in the order `--first` asks for below: the file of the
/// world, whose last test holds on when asked, then the one of the outcomes.
const nearest_first = [_][]const u8{ "fixture world: ", "fixture leaves ", "fixture holds on ", "fixture five", "fixture six", "fixture seven", "fixture skips", "fixture fails", "fixture one", "fixture two", "fixture three", "fixture four" };

test "--seconds starts no test once its time is up, and --first says which run before that: the ones left are skipped, and the times file names each" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.tmp.dir.writeFile(io, .{ .sub_path = "first.txt", .data = "fixture holds on\nfixture_outcomes_tests.\n" });
    const first_arg = try std.fmt.allocPrint(allocator, "--first={s}{c}first.txt", .{ rig.root, std.fs.path.sep });
    defer allocator.free(first_arg);
    const times_arg = try std.fmt.allocPrint(allocator, "--times={s}{c}left.tsv", .{ rig.root, std.fs.path.sep });
    defer allocator.free(times_arg);

    // An hour is enough for all of them, in that order.
    {
        var served = try serve(&rig, null, "an-hour", &.{ first_arg, "--seconds=3600" });
        defer served.deinit();
        try expectEqual(nearest_first.len, served.names.items.len);
        for (nearest_first, served.names.items) |wanted, name| try expect(std.mem.indexOf(u8, name, wanted) != null);
        try expectEqual(fixture_skips, countOf(served.statuses.items, .skip));
        try expectEqual(@as(usize, 1), countOf(served.statuses.items, .fail));

        // Two that `--own` names come before all of them, and the others stay in that order.
        const last = served.names.items[nearest_first.len - 1];
        const fifth = served.names.items[4];
        const own = try std.fmt.allocPrint(allocator, "{s}\n{s}\n", .{ last, fifth });
        defer allocator.free(own);
        try rig.tmp.dir.writeFile(io, .{ .sub_path = "own.txt", .data = own });
        const own_arg = try std.fmt.allocPrint(allocator, "--own={s}{c}own.txt", .{ rig.root, std.fs.path.sep });
        defer allocator.free(own_arg);
        var changed = try serve(&rig, null, "own-first", &.{ own_arg, first_arg, "--seconds=3600" });
        defer changed.deinit();
        try expectEqual(nearest_first.len, changed.names.items.len);
        try testing.expectEqualStrings(last, changed.names.items[0]);
        try testing.expectEqualStrings(fifth, changed.names.items[1]);
        try testing.expectEqualStrings(served.names.items[0], changed.names.items[2]);
        try testing.expectEqualStrings(served.names.items[5], changed.names.items[6]);
    }

    // The third takes longer than the second they all have (on a machine so busy
    // that the ones before it do, fewer run): every one after it is left, the
    // failing one too.
    try rig.environ.put("FIXTURE_HOLD_MS", "1100");
    {
        // The slow one and the next are the change's own, with a second for them: the next is
        // left, and the others still have all of their time.
        var all = try serve(&rig, null, "names", &.{first_arg});
        defer all.deinit();
        const slow = all.names.items[2];
        const next = all.names.items[3];
        const own = try std.fmt.allocPrint(allocator, "{s}\n{s}\n", .{ slow, next });
        defer allocator.free(own);
        try rig.tmp.dir.writeFile(io, .{ .sub_path = "slow.txt", .data = own });
        const own_arg = try std.fmt.allocPrint(allocator, "--own={s}{c}slow.txt", .{ rig.root, std.fs.path.sep });
        defer allocator.free(own_arg);
        var changed = try serve(&rig, null, "own-second", &.{ own_arg, "--own-seconds=1", first_arg, "--seconds=3600" });
        defer changed.deinit();
        try testing.expectEqualStrings(slow, changed.names.items[0]);
        try expectEqual(Status.pass, changed.statuses.items[0]);
        try testing.expectEqualStrings(next, changed.names.items[1]);
        try expectEqual(Status.skip, changed.statuses.items[1]);
        try expectEqual(fixture_skips + 1, countOf(changed.statuses.items, .skip));
        try expectEqual(@as(usize, 1), countOf(changed.statuses.items, .fail));

        // The others' second begins when the own ones are done, the slow one of more than a second too.
        var after = try serve(&rig, null, "others-second", &.{ own_arg, first_arg, "--seconds=1" });
        defer after.deinit();
        for (after.statuses.items[0..3]) |status| try expectEqual(Status.pass, status);
    }
    var served = try serve(&rig, null, "a-second", &.{ first_arg, "--seconds=1", times_arg });
    defer served.deinit();
    try expectEqual(nearest_first.len, served.names.items.len);
    try expectEqual(@as(usize, 0), countOf(served.statuses.items, .fail));
    try expectEqual(Status.pass, served.statuses.items[0]);
    const bytes = try rig.tmp.dir.readFileAlloc(io, "left.tsv", allocator, .limited(1 << 20));
    defer allocator.free(bytes);
    var started: usize = 0;
    var left: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "# started ")) started += 1;
        if (!std.mem.startsWith(u8, line, "# left ")) continue;
        try testing.expectEqualStrings(served.names.items[started + left], line["# left ".len..]);
        try expectEqual(Status.skip, served.statuses.items[started + left]);
        left += 1;
    }
    try expect(started >= 1 and started <= 3);
    try expectEqual(nearest_first.len, started + left);

    // Run by hand it says how many had no time, and the failing test, left too,
    // fails nothing.
    const world_arg = try rig.worldArg("by-hand");
    defer allocator.free(world_arg);
    const result = try std.process.run(allocator, io, .{
        .argv = &.{ runner_paths.fixture_exe, world_arg, first_arg, "--seconds=1" },
        .environ_map = &rig.environ,
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try expect(result.term.success());
    try expect(std.mem.indexOf(u8, result.stderr, " tests had no time left: they did not run\n") != null);
    try expect(std.mem.indexOf(u8, result.stderr, " skipped; 0 failed.\n") != null);
}

test "a shard that is not i/n is refused before any test runs" {
    const result = try std.process.run(allocator, io, .{ .argv = &.{ runner_paths.fixture_exe, "--shard=4/3" } });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    try expect(!result.term.success());
    try expect(std.mem.indexOf(u8, result.stderr, "--shard=4/3") != null);
    try expect(std.mem.indexOf(u8, result.stderr, "fixture one") == null);
}

test "--words runs nothing and fails naming each word that no test has in its name, and --left hands those to the next binary" {
    var rig = try Rig.init();
    defer rig.deinit();
    const Case = struct { words: []const u8, left: []const u8 };
    for ([_]Case{
        .{ .words = "fixture one\nfixture_tests.test.fixture t\n", .left = "" },
        .{ .words = "fixture one\nfixture_one\nno_test_is_called_this\n", .left = "fixture_one\nno_test_is_called_this\n" },
    }) |case| {
        try rig.tmp.dir.writeFile(io, .{ .sub_path = "words.txt", .data = case.words });
        const words = try std.fmt.allocPrint(allocator, "--words={s}/words.txt", .{rig.root});
        defer allocator.free(words);
        const left = try std.fmt.allocPrint(allocator, "--left={s}/left.txt", .{rig.root});
        defer allocator.free(left);

        const last = try std.process.run(allocator, io, .{ .argv = &.{ runner_paths.fixture_exe, words } });
        defer allocator.free(last.stdout);
        defer allocator.free(last.stderr);
        try expectEqual(case.left.len == 0, last.term.success());
        for ([_][]const u8{ "fixture one", "fixture_one", "no_test_is_called_this" }) |word| {
            const line = try std.fmt.allocPrint(allocator, "error: -Dtest-filter={s}: ", .{word});
            defer allocator.free(line);
            try expectEqual(std.mem.indexOf(u8, case.left, word) != null, std.mem.indexOf(u8, last.stderr, line) != null);
        }
        try expect(std.mem.indexOf(u8, last.stderr, "passed") == null);

        const earlier = try std.process.run(allocator, io, .{ .argv = &.{ runner_paths.fixture_exe, words, left } });
        defer allocator.free(earlier.stdout);
        defer allocator.free(earlier.stderr);
        try expect(earlier.term.success());
        const handed = try rig.tmp.dir.readFileAlloc(io, "left.txt", allocator, .limited(1024));
        defer allocator.free(handed);
        try testing.expectEqualStrings(case.left, handed);
    }
}

/// How soon a shard must let go of a pipe it was started holding by accident.
const stray_let_go_within_ms = 10_000;

test "a shard lets go of another shard's pipe it was started holding" {
    // zig build starts a binary's shards side by side, and Windows gives a new
    // process every inheritable handle of its parent: a shard started while
    // another's pipe ends were inheritable holds them, and zig build reads the
    // other shard's output until this one ends. POSIX children get only the
    // descriptors their options name.
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const windows = std.os.windows;
    var rig = try Rig.init();
    defer rig.deinit();

    // Another shard's output, as zig build has it the moment this one starts:
    // its own end not inheritable, the shard's end inheritable.
    var read_end: windows.HANDLE = undefined;
    var write_end: windows.HANDLE = undefined;
    const inheritable: StrayPipe.Attributes = .{ .length = @sizeOf(StrayPipe.Attributes), .descriptor = null, .inherit = 1 };
    if (StrayPipe.CreatePipe(&read_end, &write_end, &inheritable, 0) == 0) return error.NoPipe;
    defer windows.CloseHandle(read_end);
    var write_open = true;
    defer if (write_open) windows.CloseHandle(write_end);
    if (StrayPipe.SetHandleInformation(read_end, StrayPipe.HANDLE_FLAG_INHERIT, 0) == 0) return error.NoPipe;

    const world_arg = try rig.worldArg("held");
    defer allocator.free(world_arg);
    try rig.environ.put("FIXTURE_HOLD_MS", "30000");
    var child = try std.process.spawn(io, .{
        .argv = &.{ runner_paths.fixture_exe, world_arg },
        .environ_map = &rig.environ,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer child.kill(io);
    windows.CloseHandle(write_end);
    write_open = false;

    // The pipe ends when its last writer lets go: the shard, at its start.
    const started = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    while (StrayPipe.PeekNamedPipe(read_end, null, 0, null, null, null) != 0) {
        const held = std.Io.Timestamp.now(io, .awake).toMilliseconds() - started;
        if (held > stray_let_go_within_ms) {
            std.debug.print("another shard's pipe stayed open {d} ms in this one\n", .{held});
            return error.StrayPipeHeld;
        }
        try std.Io.sleep(io, .fromMilliseconds(20), .awake);
    }
}

/// The Win32 calls the test above makes a pipe with.
const StrayPipe = struct {
    const HANDLE_FLAG_INHERIT: u32 = 0x1;
    const Attributes = extern struct { length: u32, descriptor: ?*anyopaque, inherit: i32 };
    extern "kernel32" fn CreatePipe(read: *std.os.windows.HANDLE, write: *std.os.windows.HANDLE, attributes: ?*const Attributes, size: u32) callconv(.winapi) i32;
    extern "kernel32" fn SetHandleInformation(handle: std.os.windows.HANDLE, mask: u32, flags: u32) callconv(.winapi) i32;
    extern "kernel32" fn PeekNamedPipe(pipe: std.os.windows.HANDLE, buffer: ?*anyopaque, size: u32, read: ?*u32, available: ?*u32, left: ?*u32) callconv(.winapi) i32;
};
