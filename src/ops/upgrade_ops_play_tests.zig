//! Reading what an engine's commands print, as every zigame since 1.0.0
//! prints it (`cli/test_commands.zig`, `cli/play_commands.zig`,
//! `cli/game_commands.zig`). No engine is started here.
const std = @import("std");
const play = @import("upgrade_ops_play.zig");
const upgrade = @import("../project/upgrade.zig");

const allocator = std.testing.allocator;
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

test "upgrade play: a program that is not there is a problem in words, not an error" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var environ: std.process.Environ.Map = .init(arena);
    var sandbox = try @import("../package/update_engine_testing.zig").Sandbox.init();
    defer sandbox.deinit();
    const nothing = try std.fs.path.join(arena, &.{ sandbox.path(), "zigame" });
    const ran = try play.runProgram(arena, std.testing.io, &.{ nothing, "check" }, sandbox.path(), &environ, 5);
    try expect(!ran.ok);
    try expect(std.mem.indexOf(u8, ran.problem, "did not start") != null);
}
