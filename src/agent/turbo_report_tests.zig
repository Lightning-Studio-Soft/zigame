//! `zigame turbo ls | check | log`: what the person reads about their own
//! policies and runs (`turbo_report.zig`), over a sandbox folder.
const std = @import("std");
const turbo = @import("turbo.zig");
const report = @import("turbo_report.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;

fn says(text: []const u8, words: []const u8) !void {
    if (std.mem.indexOf(u8, text, words) != null) return;
    std.debug.print("\"{s}\" is not in:\n{s}\n", .{ words, text });
    return error.TestMissingWords;
}

const night =
    \\{ "version": 1, "projects": ["*"], "allow": ["fetch_asset", "run_lua"], "code_as_you": ["Bash"],
    \\  "max_minutes": 45, "max_cost_usd": 3, "max_turns": 6 }
;

fn sandbox(tmp: *std.testing.TmpDir, buffer: []u8, sub: []const u8) ![]const u8 {
    try tmp.dir.createDirPath(io, sub);
    const length = try tmp.dir.realPathFile(io, sub, buffer);
    return buffer[0..length];
}

test "Turbo: ls lists the built-in policy and each file, with why a broken one does not load" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try sandbox(&tmp, &buffer, "turbo");
    try tmp.dir.writeFile(io, .{ .sub_path = "turbo/night.json", .data = night });
    try tmp.dir.writeFile(io, .{ .sub_path = "turbo/wild.json", .data = "{ \"version\": 1, \"projects\": [\"*\"], \"allow\": [\"publish\"] }" });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try report.writeList(&out.writer, allocator, io, dir);
    try says(out.written(), "safe  (built in)\nnight\nwild  (");
    try says(out.written(), "wild.json does not load: \"publish\"");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "does not load"));

    var none: std.Io.Writer.Allocating = .init(allocator);
    defer none.deinit();
    try report.writeList(&none.writer, allocator, io, null);
    try says(none.written(), "only the built-in policy");
}

test "Turbo: check says what a run under the policy may do, and fails on one that does not load" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try sandbox(&tmp, &buffer, "turbo");
    try tmp.dir.writeFile(io, .{ .sub_path = "turbo/night.json", .data = night });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try expect(try report.writeCheck(&out.writer, allocator, io, dir, "night"));
    try says(out.written(), "allowed without asking: fetch_asset, run_lua");
    try says(out.written(), "code that runs as you: Bash");
    try says(out.written(), "limits: 45 min, $3.00");
    try says(out.written(), "6 turns");
    // What becomes of the money under the CLIs that report none, as Settings says it.
    try says(out.written(), "  money: $3.00 is Claude Code's own count. Codex and Antigravity CLI report no money, so it cannot apply there: a run ends after 45 min");
    try says(out.written(), "never, whatever a policy says: publishing");

    var safe: std.Io.Writer.Allocating = .init(allocator);
    defer safe.deinit();
    try expect(try report.writeCheck(&safe.writer, allocator, io, null, "safe"));
    try says(safe.written(), "safe (built in)");

    var missing: std.Io.Writer.Allocating = .init(allocator);
    defer missing.deinit();
    try expect(!try report.writeCheck(&missing.writer, allocator, io, dir, "nobody"));
    try says(missing.written(), "there is no policy \"nobody\"");

    // One that does not load says so once, with its file and why (the
    // Permissions page shows the same words).
    try tmp.dir.writeFile(io, .{ .sub_path = "turbo/wild.json", .data = "{ \"version\": 1, \"projects\": [\"*\"], \"allow\": [\"publish\"] }" });
    var wild: std.Io.Writer.Allocating = .init(allocator);
    defer wild.deinit();
    try expect(!try report.writeCheck(&wild.writer, allocator, io, dir, "wild"));
    try says(wild.written(), "wild.json does not load: \"publish\" can never be granted");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, wild.written(), "does not load"));
}

test "Turbo: new makes a copy of safe under a name and says where it is to edit; a taken name is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try sandbox(&tmp, &buffer, "turbo");
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try expect(try report.writeNew(&out.writer, allocator, io, dir, "night"));
    try says(out.written(), "night.json");
    try says(out.written(), "zigame turbo check night");
    var check: std.Io.Writer.Allocating = .init(allocator);
    defer check.deinit();
    try expect(try report.writeCheck(&check.writer, allocator, io, dir, "night"));
    try says(check.written(), "allowed without asking: run_lua");

    var again: std.Io.Writer.Allocating = .init(allocator);
    defer again.deinit();
    try expect(!try report.writeNew(&again.writer, allocator, io, dir, "night"));
    try says(again.written(), "already");
}

test "Turbo: log lists each run with how it ended, prints one run, and refuses a name that is not a run's" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dir = try sandbox(&tmp, &buffer, "state");
    try tmp.dir.writeFile(io, .{ .sub_path = "state/20261210-141502-game.jsonl", .data = "{\"start\":\"2026-12-10T14:15:02Z\",\"policy\":\"night\"}\n{\"end\":\"2026-12-10T14:40:02Z\",\"reason\":\"done\",\"minutes\":25,\"turns\":3,\"cost_usd\":1.25,\"tokens\":4000,\"allowed\":2,\"refused\":1,\"questions_decided\":1}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "state/20261210-150000-game.jsonl", .data = "{\"start\":\"2026-12-10T15:00:00Z\",\"policy\":\"night\"}\n" });
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try expect(try report.writeLogs(&out.writer, allocator, io, dir, null));
    try says(out.written(), "20261210-141502-game  ended: done, 25.0 min, $1.25, 4000 tokens, 3 turn(s), 2 allowed, 1 refused, 1 question(s) decided\n");
    try says(out.written(), "20261210-150000-game  no summary: still going");
    try says(out.written(), "2 run(s) in ");

    var one: std.Io.Writer.Allocating = .init(allocator);
    defer one.deinit();
    try expect(try report.writeLogs(&one.writer, allocator, io, dir, "20261210-141502-game"));
    try says(one.written(), "\"reason\":\"done\"");

    var stray: std.Io.Writer.Allocating = .init(allocator);
    defer stray.deinit();
    try expect(!try report.writeLogs(&stray.writer, allocator, io, dir, "../../etc/passwd"));
    try expect(!try report.writeLogs(&stray.writer, allocator, io, dir, "20261210-999999-none"));
    try says(stray.written(), "no Turbo run is called");
}
