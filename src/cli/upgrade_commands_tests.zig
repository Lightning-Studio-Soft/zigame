//! `zigame upgrade`: its words on the command line, and a try through the
//! command with step 1's fake engines and a player that starts nothing.
const std = @import("std");
const args = @import("args.zig");
const upgrade_commands = @import("upgrade_commands.zig");
const upgrade_ops = @import("../ops/upgrade_ops.zig");
const engine_handover = @import("engine_handover.zig");
const ops_tests = @import("../ops/upgrade_ops_tests.zig");
const Bench = ops_tests.Bench;

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn expectSays(text: []const u8, wanted: []const u8) !void {
    if (std.mem.indexOf(u8, text, wanted) != null) return;
    std.debug.print("\"{s}\" is not in:\n{s}\n", .{ wanted, text });
    return error.NotSaid;
}

test "upgrade command: its folder, its step, --to and --try, and it is this zigame's own" {
    const tried = try args.parse(&.{ "upgrade", "./my game", "--to", "1.1.0", "--try", "--json" });
    try expectEqual(args.Command.upgrade, tried.command);
    try expectEqualStrings("./my game", tried.dir.?);
    try expectEqual(args.UpgradeAction.start, tried.upgrade_action.?);
    try expectEqualStrings("1.1.0", tried.to.?);
    try expect(tried.try_only);
    try expect(tried.json);
    // Never handed to the project's own version, which has no such command.
    try expect(engine_handover.projectOf(tried) == null);

    const taken = try args.parse(&.{ "upgrade", ".", "take" });
    try expectEqual(args.UpgradeAction.take, taken.upgrade_action.?);
    try std.testing.expectError(error.UnknownUpgradeAction, args.parse(&.{ "upgrade", ".", "now" }));
    try std.testing.expectError(error.MissingArgument, args.parse(&.{"upgrade"}));
}

test "upgrade command: --try prints the report worst first and how to take it, and takes nothing" {
    var bench: Bench = .{};
    try bench.init(.{});
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var words: std.Io.Writer.Allocating = .init(arena);
    const invocation = try args.parse(&.{ "upgrade", bench.root, "--try" });
    const code = try upgrade_commands.runWith(arena, io, bench.session, invocation, &words.writer);
    try expectEqual(0, code);
    const text = words.written();
    try expectSays(text, "zigame 1.0.0 → 1.2.0, tried on a copy");
    try expectSays(text, "1 difference, the worst first:");
    try expectSays(text, "  broken    test jumps: passed on 1.0.0, fails on 1.2.0");
    try expectSays(text, "Take it: `zigame upgrade ");
    try expectEqualStrings("1.0.0", try bench.engineOnDisk(arena));

    var left: std.Io.Writer.Allocating = .init(arena);
    const leave = try args.parse(&.{ "upgrade", bench.root, "leave" });
    try expectEqual(0, try upgrade_commands.runWith(arena, io, bench.session, leave, &left.writer));
    try expectSays(left.written(), "the copy is deleted");
}

test "upgrade command: without --try the result is taken, and a refusal exits 1" {
    var bench: Bench = .{};
    try bench.init(.{ .git = true });
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var words: std.Io.Writer.Allocating = .init(arena);
    const invocation = try args.parse(&.{ "upgrade", bench.root });
    try expectEqual(0, try upgrade_commands.runWith(arena, io, bench.session, invocation, &words.writer));
    try expectSays(words.written(), "the project runs on zigame 1.2.0 now, as one checkpoint");
    try expectSays(words.written(), "Undo it with `zigame undo ");
    try expectEqualStrings("1.2.0", try bench.engineOnDisk(arena));

    var again: std.Io.Writer.Allocating = .init(arena);
    try expectEqual(1, try upgrade_commands.runWith(arena, io, bench.session, invocation, &again.writer));
    try expectSays(again.written(), "zigame: the project is already on zigame 1.2.0");
}

/// What `zigame upgrade <the project> <more>` prints, and how it exits.
fn said(arena: std.mem.Allocator, bench: *Bench, more: []const []const u8, code: u8) ![]const u8 {
    const words = try std.mem.concat(arena, []const u8, &.{ &.{ "upgrade", bench.root }, more });
    var out: std.Io.Writer.Allocating = .init(arena);
    const ended = try upgrade_commands.runWith(arena, io, bench.session, try args.parse(words), &out.writer);
    if (ended != code) std.debug.print("exit {d} and not {d}:\n{s}\n", .{ ended, code, out.written() });
    try expectEqual(code, ended);
    return out.written();
}

test "upgrade command: taking a try, or playing it again, exits 1 when there is none, for the script that goes on after it" {
    var bench: Bench = .{};
    try bench.init(.{});
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "take", "again" }) |step| {
        try expectEqualStrings("zigame: no upgrade of this project is being tried: start one first\n", try said(arena, &bench, &.{step}, 1));
        try expectSays(try said(arena, &bench, &.{ step, "--json" }, 1), "\"state\": \"none\"");
    }
    // Nothing to show and nothing to throw away are answers.
    _ = try said(arena, &bench, &.{"report"}, 0);
    _ = try said(arena, &bench, &.{"leave"}, 0);
    try expectEqualStrings("1.0.0", try bench.engineOnDisk(arena));
}

test "upgrade command: a try that could not go on names what stopped it and what to do next, and exits 1" {
    var bench: Bench = .{};
    try bench.init(.{});
    defer bench.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A file where the folder of every try goes: no folder is made there on
    // any system.
    const full = try bench.fixture.sandbox.join(&.{"full"});
    defer allocator.free(full);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = "" });
    bench.session.upgrade_host.folder = try std.fs.path.join(arena, &.{ full, "upgrades" });
    for ([_][]const []const u8{ &.{}, &.{"--try"} }) |more| {
        const words = try said(arena, &bench, more, 1);
        try expectSays(words, "\nzigame: the try stopped: ");
        try expectSays(words, full);
        try expectSays(words, "could not be written: there is a file where its folder goes\n");
        try expectSays(words, "The project is as it was. Once that is seen to, give the same command again.\n");
    }
    const json = try said(arena, &bench, &.{"--json"}, 1);
    try expectSays(json, "\"state\": \"failed\"");
    try expectSays(json, "there is a file where its folder goes");
    try expectEqualStrings("1.0.0", try bench.engineOnDisk(arena));

    // One that had its copy goes on from there.
    bench.session.upgrade_host.folder = bench.folder;
    _ = try said(arena, &bench, &.{"--try"}, 0);
    const folder = upgrade_ops.tryFolder(bench.session, arena).?;
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(arena, &.{ folder, upgrade_ops.report_file }));
    const stopped = try said(arena, &bench, &.{"report"}, 1);
    try expectSays(stopped, "The project is as it was. Try again: `zigame upgrade ");
    try expectSays(stopped, " again`. Leave it: `zigame upgrade ");
    try expectSays(try said(arena, &bench, &.{"again"}, 0), "Take it: `zigame upgrade ");
}

test "upgrade command: what a zigame that was ended left half taken is put back and named before anything else, as words and as JSON" {
    const put_back = "zigame was closed while it was writing this upgrade into the project. Put back as before the upgrade: project.json.";
    const Case = struct { more: []const []const u8, state: []const u8, code: u8 = 0 };
    for ([_]Case{
        .{ .more = &.{"report"}, .state = "reported" },
        .{ .more = &.{"again"}, .state = "reported" },
        // Two steps, and the second has nothing to put back.
        .{ .more = &.{ "again", "--json" }, .state = "reported" },
        .{ .more = &.{ "take", "--json" }, .state = "taken" },
        // There is a try already, so a new one is refused.
        .{ .more = &.{"--try"}, .state = "refused", .code = 1 },
        .{ .more = &.{"--json"}, .state = "refused", .code = 1 },
    }) |case| {
        errdefer std.debug.print("in the case {s}\n", .{case.more[0]});
        var bench: Bench = .{};
        try bench.init(.{ .git = true });
        defer bench.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        allocator.free(try bench.tryAndWait(.{}));
        try ops_tests.cutShort(arena, &bench, &.{"project.json"});
        try expectEqualStrings("1.2.0", try bench.engineOnDisk(arena));

        const words = try said(arena, &bench, case.more, case.code);
        if (std.mem.eql(u8, case.more[case.more.len - 1], "--json")) {
            const answer = try std.json.parseFromSliceLeaky(std.json.Value, arena, words, .{});
            try expectEqualStrings(case.state, answer.object.get("state").?.string);
            try expectEqualStrings(put_back, answer.object.get("put_back").?.string);
        } else {
            try expect(std.mem.startsWith(u8, words, put_back ++ "\n"));
            try expectSays(words, if (case.code == 0) "Take it: `zigame upgrade " else "zigame: an upgrade of this project was tried already: ");
        }
        const taken = std.mem.eql(u8, case.state, "taken");
        try expectEqualStrings(if (taken) "1.2.0" else "1.0.0", try bench.engineOnDisk(arena));
    }
}
