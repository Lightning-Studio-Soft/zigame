//! `test_children.zig` without starting a process: what a helper takes, what
//! the run keeps, how a report becomes results, and what is never shared.
const std = @import("std");
const test_children = @import("test_children.zig");
const Patience = @import("../harness/patience.zig").Patience;
const steady_memory = @import("../util/steady_memory.zig");

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;

const report_text =
    \\{
    \\  "ok": false, "passed": 1, "failed": 1, "skipped": 3, "duration_ms": 12.5,
    \\  "cases": [
    \\    {"name": "walks", "file": "a.lua", "outcome": "passed", "duration_ms": 4.5, "message": "", "frame": 0, "events": []},
    \\    {"name": "falls", "file": "a.lua", "outcome": "failed", "duration_ms": 8, "message": "it \"fell\"", "frame": 91, "events": [{"frame": 90, "kind": "jump"}]}
    \\  ]
    \\}
;

test "a child's report is the run's own results, and anything else is none" {
    var result = (try test_children.parseReport(allocator, report_text)).?;
    defer result.deinit(allocator);
    try testing.expectEqual(@as(u32, 1), result.passed);
    try testing.expectEqual(@as(u32, 1), result.failed);
    try testing.expectEqual(@as(u32, 3), result.skipped);
    try testing.expectEqual(@as(usize, 2), result.cases.len);
    try testing.expectEqualStrings("walks", result.cases[0].name);
    try testing.expectEqualStrings("it \"fell\"", result.cases[1].message);
    try testing.expectEqual(@as(u64, 91), result.cases[1].frame);
    try testing.expectEqualStrings("[{\"frame\":90,\"kind\":\"jump\"}]", result.cases[1].events_json);
    try testing.expect(try test_children.parseReport(allocator, "zigame: not a zigame project: x\n") == null);
    try testing.expect(try test_children.parseReport(allocator, "") == null);
    try testing.expect(try test_children.parseReport(allocator, "{\"cases\": []}") == null);
}

test "running out of memory on a report leaks nothing" {
    const Check = struct {
        fn run(alloc: std.mem.Allocator) !void {
            var result = (try test_children.parseReport(alloc, report_text)).?;
            result.deinit(alloc);
        }
    };
    try testing.checkAllAllocationFailures(steady_memory.allocator, Check.run, .{});
}

/// Stands in for the child processes: which files it was given, and how many
/// ran at once.
var launched: std.atomic.Value(u32) = .init(0);
var at_once: std.atomic.Value(u32) = .init(0);
var most_at_once: std.atomic.Value(u32) = .init(0);

fn fakeLaunch(gpa: std.mem.Allocator, child_io: std.Io, asked: test_children.Command, file: []const u8) anyerror![]u8 {
    _ = launched.fetchAdd(1, .acq_rel);
    const now = at_once.fetchAdd(1, .acq_rel) + 1;
    defer _ = at_once.fetchSub(1, .acq_rel);
    _ = most_at_once.fetchMax(now, .acq_rel);
    // Hold each until three run together: no deadline, since the helpers
    // are threads a busy machine starts late.
    var patience: Patience = .start(child_io, "three helpers at work at once");
    while (most_at_once.load(.acquire) < 3) {
        _ = patience.due();
        std.Io.sleep(child_io, .fromMilliseconds(1), .awake) catch {};
    }
    if (std.mem.eql(u8, file, "dies.lua")) return error.Crashed;
    return std.fmt.allocPrint(gpa, "{{\"passed\":1,\"failed\":0,\"skipped\":0,\"cases\":[{{\"name\":\"{s}\",\"file\":\"{s}\",\"outcome\":\"passed\",\"duration_ms\":1,\"message\":\"\",\"frame\":0,\"events\":[]}}]}}", .{ asked.filter, file });
}

fn resetFake() void {
    launched.store(0, .release);
    at_once.store(0, .release);
    most_at_once.store(0, .release);
}

const command: test_children.Command = .{ .exe_path = "/nowhere/zigame", .root = "/nowhere", .dir = "tests", .filter = "f" };

test "the helpers take the files the run has not, several at once" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    resetFake();
    var children: test_children.Children = .{ .io = io, .command = command, .launch = fakeLaunch, .helpers = 3, .patience_ms = 0 };
    defer children.deinit();
    const helper = children.helper();
    const names = [_][]const u8{ "a.lua", "b.lua", "dies.lua", "d.lua" };
    try testing.expect(helper.vtable.start(helper.ctx, &names));
    // The run's first file takes until the three helpers are all at work.
    var patience: Patience = .start(io, "the three helpers to be at work");
    while (most_at_once.load(.acquire) < 3) {
        _ = patience.due();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    var own: u32 = 0;
    var given: u32 = 0;
    var died: u32 = 0;
    for (names, 0..) |name, index| {
        if (helper.vtable.claim(helper.ctx, index)) {
            own += 1;
            continue;
        }
        if (try helper.vtable.collect(helper.ctx, allocator, index)) |report| {
            var result = report;
            defer result.deinit(allocator);
            try testing.expectEqualStrings(name, result.cases[0].file);
            try testing.expectEqualStrings("f", result.cases[0].name);
            given += 1;
        } else {
            try testing.expectEqualStrings("dies.lua", name);
            died += 1;
        }
    }
    // Every file exactly once, and three of them side by side.
    try testing.expectEqual(@as(u32, names.len), own + given + died);
    try testing.expectEqual(given + died, launched.load(.acquire));
    try testing.expectEqual(@as(u32, 3), most_at_once.load(.acquire));
}

test "a run that is over before the helpers' patience starts no process" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    resetFake();
    {
        var children: test_children.Children = .{ .io = io, .command = command, .launch = fakeLaunch, .helpers = 3, .patience_ms = std.math.maxInt(u32) };
        defer children.deinit();
        const helper = children.helper();
        try testing.expect(helper.vtable.start(helper.ctx, &.{ "a.lua", "b.lua" }));
        try testing.expect(helper.vtable.claim(helper.ctx, 0));
        try testing.expect(helper.vtable.claim(helper.ctx, 1));
    }
    try testing.expectEqual(@as(u32, 0), launched.load(.acquire));
}

test "how many helpers a machine gets" {
    try testing.expectEqual(@as(usize, 0), test_children.helpersFor(1));
    try testing.expectEqual(@as(usize, 0), test_children.helpersFor(2));
    try testing.expectEqual(@as(usize, 1), test_children.helpersFor(4));
    try testing.expectEqual(@as(usize, 3), test_children.helpersFor(8));
    try testing.expectEqual(@as(usize, test_children.max_helpers), test_children.helpersFor(32));
}

test "a project whose scripts save is not shared out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    try tmp.dir.createDirPath(io, "scripts/deep");
    try tmp.dir.createDirPath(io, ".zigame/old");
    try tmp.dir.writeFile(io, .{ .sub_path = "scripts/deep/player.lua", .data = "function on_update(self) end" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zigame/old/kept.lua", .data = "zigame.save(\"one\", {})" });
    try testing.expect(!test_children.projectSaves(allocator, io, root));
    try tmp.dir.writeFile(io, .{ .sub_path = "scripts/deep/menu.lua", .data = "zigame.save(\"one\", {})" });
    try testing.expect(test_children.projectSaves(allocator, io, root));
}

test "a helper's log lines keep their level, a message's next lines too" {
    var level: std.log.Level = .info;
    try testing.expectEqualStrings("(scripts): low fuel", test_children.splitLevel(&level, "warning(scripts): low fuel"));
    try testing.expectEqual(std.log.Level.warn, level);
    try testing.expectEqualStrings("  stack traceback:", test_children.splitLevel(&level, "  stack traceback:"));
    try testing.expectEqual(std.log.Level.warn, level);
    try testing.expectEqualStrings("the door opens", test_children.splitLevel(&level, "info: the door opens"));
    try testing.expectEqual(std.log.Level.info, level);
    try testing.expectEqualStrings("(ops): broken", test_children.splitLevel(&level, "error(ops): broken"));
    try testing.expectEqual(std.log.Level.err, level);
    try testing.expectEqualStrings("errors are fun", test_children.splitLevel(&level, "errors are fun"));
}
