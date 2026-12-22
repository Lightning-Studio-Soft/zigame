//! Reading what an engine's commands print, as every zigame since 1.0.0
//! prints it (`cli/test_commands.zig`, `cli/play_commands.zig`,
//! `cli/game_commands.zig`). No engine is started here.
const std = @import("std");
const builtin = @import("builtin");
const play = @import("upgrade_ops_play.zig");
const sample_save_ops = @import("sample_save_ops.zig");
const manifest_mod = @import("../project/manifest.zig");
const sample = @import("../save/sample.zig");
const upgrade = @import("../project/upgrade.zig");

const Allocator = std.mem.Allocator;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "upgrade play: a test run's answer, after anything printed before it" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\building native code…
        \\{
        \\  "ok": false,
        \\  "passed": 1,
        \\  "failed": 1,
        \\  "skipped": 0,
        \\  "duration_ms": 12.5,
        \\  "cases": [
        \\    { "name": "jumps", "file": "tests/jump.lua", "outcome": "failed", "duration_ms": 3, "message": "too low", "frame": 40, "events": [] },
        \\    { "name": "runs", "file": "tests/run.lua", "outcome": "passed", "duration_ms": 2, "message": "" }
        \\  ]
        \\}
        \\
    ;
    const cases = play.parseTests(arena, text).?;
    try expectEqual(2, cases.len);
    try expectEqual(upgrade.Outcome.failed, cases[0].outcome);
    try expectEqualStrings("too low", cases[0].message);
    try expectEqualStrings("tests/run.lua", cases[1].file);
    try expect(play.parseTests(arena, "zigame: no tests/ directory") == null);
}

test "upgrade play: an answer is found behind whatever a game's scripts print, braces and answers of their own too" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // What scripts and a build say before it, and a script once more at the end.
    const before =
        \\building native code…
        \\{ x = 0 }
        \\  {"cases":[{"name":"printed","outcome":"failed"}],"samples":[],"widgets":[],"frames":1,"ms_per_frame":9}
        \\[1, 2]
        \\{"ok":true}
        \\
    ;
    const behind =
        \\
        \\{ x = 1 }
        \\[ 3
        \\
    ;
    const Told = struct {
        fn in(own: Allocator, answer: []const u8) Allocator.Error![]const u8 {
            return std.mem.concat(own, u8, &.{ before, answer, behind });
        }
    };
    const cases = play.parseTests(arena, try Told.in(arena,
        \\{
        \\  "ok": true,
        \\  "cases": [
        \\    {
        \\      "name": "jumps",
        \\      "outcome": "passed",
        \\      "events": [{ "at": 3 }]
        \\    }
        \\  ]
        \\}
    )) orelse return error.NoTests;
    try expectEqual(1, cases.len);
    try expectEqualStrings("jumps", cases[0].name);
    const bench = play.parseBench(arena, try Told.in(arena, "{\n  \"frames\": 120,\n  \"ms_per_frame\": 1.25,\n  \"systems\": {\n    \"physics\": 0.5\n  }\n}")) orelse return error.NoBench;
    try expectEqual(@as(f64, 1.25), bench.ms_per_frame);
    const samples = play.parseSaves(arena, try Told.in(arena, "{\n  \"samples\": [\n    {\n      \"file\": \"tests/saves/v1.json\"\n    }\n  ]\n}")) orelse return error.NoSaves;
    try expectEqual(1, samples.len);
    const names = play.parseScreenNames(arena, try Told.in(arena, "[{\"name\":\"title\",\"path\":\"ui/title.json\"}]")) orelse return error.NoScreens;
    try expectEqualStrings("title", names[0]);
    const widgets = play.parseLayout(arena, try Told.in(arena, "{\"screen\":\"hud\",\"widgets\":[{\"entity\":3,\"rect\":[0,0,1,1]}]}")) orelse return error.NoLayout;
    try expectEqual(1, widgets.len);
    // Behind a word whose line did not end, and where there is none.
    try expectEqual(1, (play.parseTests(arena, "loading {\"cases\":[{\"name\":\"jumps\",\"outcome\":\"passed\"}]}") orelse return error.NoTests).len);
    try expect(play.parseTests(arena, before[0..std.mem.indexOf(u8, before, "  {\"cases\"").?]) == null);
    // A bench that only a script printed is none.
    try expect(play.parseBench(arena, "{\"ok\":true}\n") == null);
}

test "upgrade play: a scene past the most that are pictured is named, and so is why no screen was asked for" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sandbox = try @import("../package/update_engine_testing.zig").Sandbox.init();
    defer sandbox.deinit();
    const root = sandbox.path();
    for (0..play.max_scenes + 2) |index| {
        const path = try std.fmt.allocPrint(arena, "copy/scenes/s{d:0>2}.json", .{index});
        const full = try std.fs.path.join(arena, &.{ root, path });
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(full).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = "{ \"zigame_scene\": 1, \"entities\": [] }" });
    }
    const copy = try std.fs.path.join(arena, &.{ root, "copy" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ copy, "project.json" }), .data = "{ \"name\": \"Game\" }" });
    // Nothing of it can start, which is quick.
    var program: play.ProgramPlayer = .{};
    var cancelled: std.atomic.Value(bool) = .init(false);
    const record = try program.player().record(arena, io, .{
        .program = try std.fs.path.join(arena, &.{ root, "zigame" }),
        .version = "1.2.0",
        .dir = copy,
        .out = try std.fs.path.join(arena, &.{ root, "out" }),
        .trusted = true,
        .cancelled = &cancelled,
    });
    try expectEqual(play.max_scenes, record.pictures.len);
    const kept = try upgrade.recordJson(arena, record);
    for ([_][]const u8{ "scenes/s40.json", "scenes/s41.json", "\"screens_problem\": \"zigame did not start" }) |wanted| {
        if (std.mem.indexOf(u8, kept, wanted) == null) {
            std.debug.print("\"{s}\" is not in:\n{s}\n", .{ wanted, kept[kept.len -| 2000..] });
            return error.NotSaid;
        }
    }
}

test "upgrade play: a replay's digest lines and the frame it left its recording" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\note: this replay was recorded against different project bytes; it may not reproduce
        \\0 00000000000000ff
        \\1 fedcba9876543210
        \\2 0000000000000003
        \\frame 2: digest 0000000000000003, the recording says 0000000000000004
        \\replayed 3 frames of replays/a.replay; final digest 0000000000000003
        \\DIVERGED at frame 2: this run is not the recorded one
        \\
    ;
    const replay = play.parseReplay(arena, "replays/a.replay", text);
    try expectEqual(3, replay.frames);
    try expectEqual(@as(u64, 0xff), replay.digests[0]);
    try expectEqual(@as(u64, 0xfedcba9876543210), replay.digests[1]);
    try expectEqual(@as(?u64, 2), replay.left_recording);
    const clean = play.parseReplay(arena, "replays/b.replay", "0 0000000000000001\nreplayed 1 frames of replays/b.replay; final digest 0000000000000001\n");
    try expectEqual(@as(?u64, null), clean.left_recording);
    try expectEqual(1, clean.digests.len);
}

test "upgrade play: what each sample save came to, from the engines that have the command" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // What `zigame saves <dir> check --json` prints.
    const checks = [_]sample.Check{
        .{ .file = "tests/saves/v1.json", .engine = "1.0.0", .scene = "scenes/main.json", .holds = 3, .lost = &.{.{ .of = "Hero", .count = 2, .what = "Health", .why = "gone" }}, .more_lost = 1, .removed = &.{"Coin"} },
        .{ .file = "tests/saves/v2.json", .kind = .progress, .refused = "it is not JSON" },
    };
    const text = try sample_save_ops.answerJson(arena, .{ .samples = &checks, .not_whole = 2, .note = "2 of 2 samples do not load whole" });
    const read = play.parseSaves(arena, try std.mem.concat(arena, u8, &.{ "building native code…\n", text, "\n" })).?;
    try std.testing.expectEqualDeep(@as([]const sample.Check, &checks), read);
    try expect(play.parseSaves(arena, "zigame: unknown command saves") == null);

    try expect(play.hasSaves("1.1.0") and play.hasSaves("1.2.0") and play.hasSaves("2.0.0-rc.1"));
    try expect(play.hasSaves(manifest_mod.engine_version));
    try expect(!play.hasSaves("1.0.0") and !play.hasSaves("1.1.0-rc.1") and !play.hasSaves("1.0.9"));
}

test "upgrade play: a bench's frame time, and the screens and a layout" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bench = play.parseBench(arena,
        \\{
        \\  "frames": 120,
        \\  "ms_per_frame": 1.25,
        \\  "worst_frame_ms": 4.5,
        \\  "entities": 40,
        \\  "systems": { "physics": 0.5 },
        \\  "gpu": null
        \\}
    ).?;
    try expectEqual(@as(u64, 120), bench.frames);
    try expectEqual(@as(f64, 1.25), bench.ms_per_frame);

    const names = play.parseScreenNames(arena, "[{\"name\":\"title\",\"path\":\"ui/title.json\",\"shown\":false,\"show_on_start\":true,\"pauses_world\":true,\"captures_input\":true},{\"name\":\"hud\",\"path\":\"ui/hud.json\",\"shown\":false,\"show_on_start\":false,\"pauses_world\":false,\"captures_input\":false}]\n").?;
    try expectEqual(2, names.len);
    try expectEqualStrings("hud", names[1]);

    const widgets = play.parseLayout(arena, "{\"screen\":\"hud\",\"width\":1280,\"height\":720,\"widgets\":[{\"entity\":3,\"kind\":\"text\",\"name\":\"score\",\"rect\":[10,20,100,24.5],\"text\":\"0\",\"fill\":0,\"focused\":false}],\"findings\":[]}\n").?;
    try expectEqual(1, widgets.len);
    try expectEqual(@as(f64, 24.5), widgets[0].height);
    try expectEqualStrings("score", widgets[0].name);
}

test "upgrade play: the saved games it counts are the project's own, not those the game made while it was played" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    // An engine that saves a game whatever it is asked.
    try tmp.dir.writeFile(io, .{ .sub_path = "engine", .data = "#!/bin/sh\nmkdir -p \"$2/saves\" && echo '{}' > \"$2/saves/new.json\"\n", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.createDirPath(io, "copy/scenes");
    try tmp.dir.createDirPath(io, "copy/saves");
    try tmp.dir.writeFile(io, .{ .sub_path = "copy/project.json", .data = "{ \"name\": \"Game\", \"default_scene\": \"scenes/main.json\" }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "copy/scenes/main.json", .data = "{ \"zigame_scene\": 1, \"entities\": [] }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "copy/saves/mine.json", .data = "{}" });
    var program: play.ProgramPlayer = .{};
    var cancelled: std.atomic.Value(bool) = .init(false);
    const record = try program.player().record(arena, io, .{
        .program = try std.fs.path.join(arena, &.{ root, "engine" }),
        .version = "1.2.0",
        .dir = try std.fs.path.join(arena, &.{ root, "copy" }),
        .out = try std.fs.path.join(arena, &.{ root, "out" }),
        .trusted = true,
        .cancelled = &cancelled,
    });
    try tmp.dir.access(io, "copy/saves/new.json", .{});
    try std.testing.expectEqual(@as(usize, 1), record.saves.?.unkept);
}

test "upgrade play: of what a program prints the end is kept, however much it is" {
    // The same code everywhere, and a shell to print this much is on these.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ = try play.environFor(arena, false);
    const line: [1023]u8 = @splat('x');
    // 48 MB to one and 8 MB to the other.
    const ran = try play.runProgram(arena, io, &.{
        "/bin/sh",                                                                                                                                       "-c",
        "n=0; while [ $n -lt 48000 ]; do echo $1; [ $((n % 6)) -eq 0 ] && echo $1 >&2; n=$((n + 1)); done; echo the answer; echo it failed >&2; exit 3", "sh",
        &line,
    }, "/", &environ, 60, null);
    try expect(!ran.ok);
    try expectEqualStrings("it failed (exited 3)", ran.problem);
    try expect(std.mem.endsWith(u8, ran.stdout, "\nthe answer\n"));
    try expect(ran.stdout.len >= 16 << 20 and ran.stdout.len <= 33 << 20);
    try expect(ran.stderr.len <= 1 << 20);
    try expect(arena_state.queryCapacity() < 160 << 20);
}

test "upgrade play: a program that is told to stop ends at once, and so does one whose time is up" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ = try play.environFor(arena, false);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];
    // It says when it runs, and would go on for longer than the test may take.
    const forever = [_][]const u8{ "/bin/sh", "-c", ": > runs; while :; do sleep 1; done" };
    var stop: std.atomic.Value(bool) = .init(false);
    const Stopper = struct {
        fn run(dir: std.Io.Dir, flag: *std.atomic.Value(bool)) void {
            var patience: @import("../harness/patience.zig").Patience = .start(io, "the program to run");
            while (true) {
                if (dir.access(io, "runs", .{})) |_| break else |_| {}
                _ = patience.due();
                std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
            }
            flag.store(true, .release);
        }
    };
    const thread = try std.Thread.spawn(.{}, Stopper.run, .{ tmp.dir, &stop });
    const stopped = try play.runProgram(arena, io, &forever, root, &environ, std.math.maxInt(i64), &stop);
    thread.join();
    try expect(!stopped.ok);
    try expectEqualStrings("stopped", stopped.problem);
    const late = try play.runProgram(arena, io, &forever, root, &environ, 1, null);
    try expect(!late.ok);
    try expectEqualStrings("it took longer than 1 s and was stopped", late.problem);
}

test "upgrade play: a program that is not there is a problem in words, not an error" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    var sandbox = try @import("../package/update_engine_testing.zig").Sandbox.init();
    defer sandbox.deinit();
    const nothing = try std.fs.path.join(arena, &.{ sandbox.path(), "zigame" });
    const ran = try play.runProgram(arena, std.testing.io, &.{ nothing, "check" }, sandbox.path(), &environ, 5, null);
    try expect(!ran.ok);
    try expect(std.mem.indexOf(u8, ran.problem, "did not start") != null);
}
