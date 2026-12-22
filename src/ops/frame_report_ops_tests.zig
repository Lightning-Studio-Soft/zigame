//! **"Why is it slow?" over a real `Session`** (docs/TESTING.md → "Why is it
//! slow?"), on a graphics card whose times are exact and a clock that moves
//! with the Lua that ran (`frame_report_fixture.zig`): one scene slow for one
//! reason at a time, and the report names that reason first, with its entity
//! and its line. The same on the real card is `gpu/frame_report_scene_tests.zig`.
const std = @import("std");
const api = @import("api.zig");
const harness = @import("../harness/harness.zig");
const fixture_mod = @import("frame_report_fixture.zig");
const Session = @import("ops.zig").Session;

const Fixture = fixture_mod.Fixture;
const testing = std.testing;
const allocator = std.testing.allocator;

/// About twenty milliseconds of Lua a frame, on line 4, from the frame
/// `from` to the frame `until`.
fn busySource(comptime from: []const u8, comptime until: []const u8) []const u8 {
    return "local frame = 0\n" ++
        "local function search()\n" ++
        "  local best = 0\n" ++
        "  for step = 1, 200000 do best = best + step end\n" ++
        "  return best\n" ++
        "end\n" ++
        "function on_update(self, dt)\n" ++
        "  frame = frame + 1\n" ++
        "  if frame >= " ++ from ++ " and frame <= " ++ until ++ " then search() end\n" ++
        "end\n";
}

const idle_source = "function on_update(self, dt) self.state.time = (self.state.time or 0) + dt end\n";

test "a run of a game with a slow script names the script, its entity and its line first" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("scripts/tower.lua", comptime busySource("1", "100000"));
    try fixture.write("scripts/coin.lua", idle_source);
    _ = try fixture.spawn("Coin 1", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/coin.lua\"}}");
    const tower = try fixture.spawn("Tower", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/tower.lua\"}}");
    try fixture.save();
    const world_before = fixture.session.stateDigest();
    const frame_before = fixture.session.frame;

    const answer = try fixture.ask(.{ .frames = 90, .width = 320, .height = 200 });
    defer answer.deinit();
    const found = &answer.report;
    const first = found.culprit().?;
    try testing.expect(found.over);
    try testing.expectEqual(harness.frame_report.Kind.script, first.kind);
    try testing.expectEqual(@as(?u32, tower), first.entity);
    try testing.expectEqualStrings("scripts/tower.lua", first.name);
    try testing.expect(std.mem.indexOf(u8, first.what, "The script scripts/tower.lua on Tower takes ") != null);
    try testing.expect(std.mem.indexOf(u8, first.what, "of it is on line 4.") != null);
    try testing.expect(std.mem.startsWith(u8, first.next, "Open scripts/tower.lua:4 and do less there every frame"));
    try testing.expectEqual(320, found.width);

    // The game a person has open did not move.
    try testing.expectEqual(world_before, fixture.session.stateDigest());
    try testing.expectEqual(frame_before, fixture.session.frame);
    try testing.expectEqual(api.PlayState.stopped, fixture.session.play_state);
}

test "a run goes back to its slowest second and measures that" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.write("scripts/wave.lua", comptime busySource("101", "160"));
    _ = try fixture.spawn("Wave", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/wave.lua\"}}");
    try fixture.save();
    const answer = try fixture.ask(.{ .frames = 300 });
    defer answer.deinit();
    const found = &answer.report;
    try testing.expectEqual(harness.frame_report.Stretch{ .first = 100, .last = 159, .of = 300 }, found.stretch.?);
    try testing.expect(found.over);
    try testing.expectEqualStrings("scripts/wave.lua", found.culprit().?.name);

    // A game as fast in one second as in the next is measured at its end.
    try fixture.write("scripts/wave.lua", idle_source);
    const steady = try fixture.ask(.{ .frames = 200 });
    defer steady.deinit();
    try testing.expectEqual(harness.frame_report.Stretch{ .first = 140, .last = 199, .of = 200 }, steady.report.stretch.?);
    try testing.expect(!steady.report.over);
}

test "a run of a game with a dear light, a dear texture or dear glass names it first" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "Crate 1", "Crate 2", "Crate 3", "Crate 4" }) |name| {
        _ = try fixture.spawn(name, "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"}}");
    }
    const lamp = try fixture.spawn("Lamp", "{\"Transform\":{},\"Light\":{\"kind\":\"point\",\"cast_shadows\":true}}");
    try fixture.save();
    {
        const answer = try fixture.ask(.{ .frames = 70 });
        defer answer.deinit();
        const first = answer.report.culprit().?;
        try testing.expectEqual(harness.frame_report.Kind.light, first.kind);
        try testing.expectEqual(@as(?u32, lamp), first.entity);
        // Six pictures of four crates, and what it lights.
        try testing.expectApproxEqAbs(4.85, first.ms, 0.001);
        try testing.expect(std.mem.startsWith(u8, first.next, "Turn `cast_shadows` off on Lamp's Light"));
    }
    const floor = try fixture.spawn("Floor", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\",\"cast_shadows\":false},\"Material\":{\"base_color_texture\":\"assets/noise.png\"}}");
    try fixture.save();
    {
        const answer = try fixture.ask(.{ .frames = 70 });
        defer answer.deinit();
        const first = answer.report.culprit().?;
        try testing.expectEqual(harness.frame_report.Kind.texture, first.kind);
        try testing.expectEqual(@as(?u32, floor), first.entity);
        try testing.expectEqualStrings("assets/noise.png", first.name);
        try testing.expectApproxEqAbs(6, first.ms, 0.001);
    }
    try fixture.session.ops().setComponent(.{ .entity = floor, .component = "Material", .fields_json = "{\"base_color_texture\":\"\",\"alpha\":0.5}" });
    try fixture.session.ops().destroy(lamp);
    try fixture.save();
    {
        const answer = try fixture.ask(.{ .frames = 70 });
        defer answer.deinit();
        const first = answer.report.culprit().?;
        try testing.expectEqual(harness.frame_report.Kind.material, first.kind);
        try testing.expectEqualStrings("Floor", first.name);
        try testing.expectApproxEqAbs(3, first.ms, 0.001);
    }
}

fn expectSays(found: *const harness.frame_report.Report, part: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try harness.frame_report.writeText(&out.writer, found);
    if (std.mem.indexOf(u8, out.written(), part) != null) return;
    std.debug.print("\"{s}\" is not in:\n{s}\n", .{ part, out.written() });
    return error.NotSaid;
}

test "a run on a busy computer names what is dear in the game, and says that other programs were there" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "Crate 1", "Crate 2", "Crate 3", "Crate 4" }) |name| {
        _ = try fixture.spawn(name, "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"}}");
    }
    _ = try fixture.spawn("Lamp", "{\"Transform\":{},\"Light\":{\"kind\":\"point\",\"cast_shadows\":true}}");
    try fixture.save();
    // Each picture stands in line for longer than a frame may take.
    fixture.card.held_ns = 22 * std.time.ns_per_ms;
    {
        const answer = try fixture.ask(.{ .frames = 70 });
        defer answer.deinit();
        const found = &answer.report;
        try testing.expectEqualStrings("Lamp", found.culprit().?.name);
        try testing.expect(!found.over);
        try testing.expectApproxEqAbs(0.5, found.cpu_ms, 0.01);
        try testing.expectApproxEqAbs(0.5, found.findings[2].ms, 0.01);
        try testing.expectApproxEqAbs(22, found.others_ms, 0.01);
        try expectSays(found, "\nOther programs had the processor for 22.0 ms of each frame meanwhile. None of these times has that in it.\n");
    }
    // A script on a third of the processor takes what it takes on a whole one.
    try fixture.write("scripts/tower.lua", comptime busySource("1", "100000"));
    _ = try fixture.spawn("Tower", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/tower.lua\"}}");
    try fixture.save();
    fixture.card.held_ns = 0;
    const alone = try fixture.ask(.{ .frames = 70 });
    defer alone.deinit();
    try testing.expectEqual(0, alone.report.others_ms);
    fixture.card.sharing = 3;
    const shared = try fixture.ask(.{ .frames = 70 });
    defer shared.deinit();
    try testing.expectEqualStrings("scripts/tower.lua", shared.report.culprit().?.name);
    try testing.expectApproxEqAbs(alone.report.culprit().?.ms, shared.report.culprit().?.ms, 0.1);
    try testing.expectApproxEqAbs(alone.report.cpu_ms, shared.report.cpu_ms, 0.1);
    try testing.expectApproxEqAbs(alone.report.worst_ms, shared.report.worst_ms, 0.1);
    try testing.expectApproxEqAbs(2 * alone.report.culprit().?.ms, shared.report.others_ms, 0.2);
}

test "as it plays, a game that other programs slow down is told so, with its own part of a frame" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    _ = try fixture.spawn("Crate", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"}}");
    try session.keepFrames();
    fixture.card.session = session;
    try session.ops().setPlayState(.playing);
    for (0..70) |_| {
        session.pictureBegins();
        fixture.card.holdUp(20 * std.time.ns_per_ms);
        session.noteRender(.{ .ns = 24 * std.time.ns_per_ms, .draw_calls = 1 });
        try session.ops().step(1);
    }
    const answer = try session.ops().perfReport(allocator, .{ .only_look = true });
    defer answer.deinit();
    const found = &answer.report;
    try testing.expect(found.over);
    try expectSays(found,
        \\Slowed down by other programs: a frame takes 24.0 ms on the CPU, and 60 pictures a second leave 16.6 ms.
        \\Other programs had the processor for 20.0 ms of a frame while the game was ready to go on: its own part is 4.0 ms.
        \\Next: Nothing in the game: close what else is working on this computer
    );
    // Not one of those frames is a stutter: the game is that slow all along.
    try testing.expectEqual(1, found.hitches.list.len);
    try testing.expect(found.hitches.list[0].at_start);
    // And no warning names a part of the game for it.
    const watched = try session.ops().getPerf(allocator);
    defer Session.freePerfResult(allocator, watched);
    try testing.expectEqual(60, watched.over_budget_frames);
    try testing.expectEqual(0, watched.warnings.len);

    // A step stands in line too: a script that has a third of the processor.
    try fixture.write("scripts/tower.lua", comptime busySource("1", "100000"));
    _ = try fixture.spawn("Tower", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/tower.lua\"}}");
    fixture.card.sharing = 3;
    for (0..70) |_| {
        session.noteRender(.{ .ns = std.time.ns_per_ms, .draw_calls = 1 });
        try session.ops().step(1);
    }
    const shared = try session.ops().perfReport(allocator, .{ .only_look = true });
    defer shared.deinit();
    const scripts_ms = for (shared.report.systems) |*row| {
        if (std.mem.eql(u8, row.name, "scripts")) break row.ms.?;
    } else return error.NotThere;
    try testing.expect(scripts_ms > 3);
    try testing.expectApproxEqAbs(scripts_ms * 2 / 3, shared.report.others_ms, 0.05);
}

test "a graphics card that changes its clock between two timings still has the texture named" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    _ = try fixture.spawn("Floor", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"material\":\"white\"},\"Material\":{\"base_color_texture\":\"assets/noise.png\"}}");
    try fixture.save();
    fixture.card.asleep = true;
    const answer = try fixture.ask(.{ .frames = 70 });
    defer answer.deinit();
    const first = answer.report.culprit().?;
    try testing.expectEqual(harness.frame_report.Kind.texture, first.kind);
    // As slow as the card was when the whole floor was timed.
    try testing.expectApproxEqAbs(12, first.ms, 0.001);
}

/// The tower's script over a lamp, played for half a second.
fn playSlow(fixture: *Fixture) !void {
    try fixture.write("scripts/tower.lua", comptime busySource("1", "100000"));
    _ = try fixture.spawn("Tower", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/tower.lua\"}}");
    _ = try fixture.spawn("Lamp", "{\"Transform\":{},\"Light\":{\"kind\":\"point\",\"cast_shadows\":true}}");
    _ = try fixture.spawn("Crate", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"}}");
    fixture.card.session = fixture.session;
    try fixture.session.ops().setPlayState(.playing);
    try fixture.session.ops().step(30);
}

test "as it plays, the report has the picture timed and the game not moved, and names the line when asked again" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    {
        const nothing = try session.ops().perfReport(allocator, .{});
        defer nothing.deinit();
        try testing.expectEqual(null, nothing.report.culprit());
        try testing.expectEqualStrings("Nothing was measured yet.", nothing.report.verdict);
        try testing.expectEqual(0, fixture.card.pictures);
    }
    try playSlow(&fixture);
    const frame = session.frame;
    const world = session.stateDigest();
    {
        const answer = try session.ops().perfReport(allocator, .{});
        defer answer.deinit();
        const found = &answer.report;
        try testing.expect(found.over);
        try testing.expectEqualStrings("scripts/tower.lua", found.culprit().?.name);
        try testing.expect(std.mem.indexOf(u8, found.culprit().?.what, "on line") == null);
        try testing.expectEqual(30, found.frames);
        try testing.expectEqual(null, found.stretch);
        // The card's side of this moment: the lamp's six pictures of a crate.
        try testing.expect(found.gpu_ms.? > 0);
        const lamp = for (found.findings) |*finding| {
            if (finding.kind == .light) break finding;
        } else return error.NoLamp;
        try testing.expectEqualStrings("Lamp", lamp.name);
        try testing.expectApproxEqAbs(1.2, lamp.ms, 0.001);
        // The quickest of twelve.
        try testing.expectEqual(12, fixture.card.pictures);
    }
    try testing.expectEqual(frame, session.frame);
    try testing.expectEqual(world, session.stateDigest());
    // Its lines were watched in the frames after it.
    try session.ops().step(2);
    const again = try session.ops().perfReport(allocator, .{});
    defer again.deinit();
    try testing.expect(std.mem.indexOf(u8, again.report.culprit().?.what, "of it is on line 4.") != null);
}

test "asking a playing game why it is slow is in nothing it is told next, and the line is looked for until it is known" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try @import("frame_history_ops.zig").keep(session);
    // With its lines watched, a script takes several times as long.
    fixture.card.look_ns = 200;
    try fixture.write("scripts/tower.lua", comptime busySource("1", "100000"));
    _ = try fixture.spawn("Tower", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/tower.lua\"}}");
    fixture.card.session = session;
    try session.ops().setPlayState(.playing);
    try session.ops().step(90);
    for (0..4) |asked| {
        const answer = try session.ops().perfReport(allocator, .{});
        defer answer.deinit();
        const found = &answer.report;
        const first = found.culprit().?;
        errdefer std.debug.print("asked {d} times before: {s}\n{s}\n", .{ asked, found.verdict, first.what });
        try testing.expectEqualStrings("scripts/tower.lua", first.name);
        try testing.expectApproxEqAbs(20, first.ms, 0.5);
        try testing.expectApproxEqAbs(20, found.cpu_ms, 0.5);
        try testing.expectApproxEqAbs(20, found.worst_ms, 0.5);
        // The first frame after Play may stand out: nobody asked yet.
        for (found.hitches.list) |*hitch| {
            errdefer std.debug.print("frame {d}: {s}\n", .{ hitch.frame, hitch.cause });
            try testing.expect(hitch.at_start);
        }
        try testing.expectEqual(asked != 0, std.mem.indexOf(u8, first.what, "of it is on line 4.") != null);
        // The frames after it: only the first question has the lines watched.
        const looks = fixture.card.looks;
        try session.ops().step(60);
        try testing.expectEqual(asked == 0, fixture.card.looks - looks > 100_000);
    }
    // Nor is it in what `get_timings` says of the frames since Play.
    const timings = try session.ops().getTimings(allocator);
    defer Session.freeBenchResult(allocator, timings);
    try testing.expectApproxEqAbs(20, timings.worst_frame_ms, 0.5);
}

test "a report that only looks draws nothing, and nor does one while the host times its pictures" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try playSlow(&fixture);
    {
        const answer = try session.ops().perfReport(allocator, .{ .only_look = true });
        defer answer.deinit();
        try testing.expectEqualStrings("scripts/tower.lua", answer.report.culprit().?.name);
        try testing.expectEqual(null, answer.report.gpu_ms);
        try testing.expectEqual(0, fixture.card.pictures);
        try testing.expectEqual(null, session.scripts.?.finder);
    }
    // The editor's panel is open: every picture it draws is timed. The first
    // ones may be drawn cold, and are no answer.
    const renderer = fixture.card.renderer();
    session.noteRender(try renderer.renderFrame(session, 64, 64));
    {
        const answer = try session.ops().perfReport(allocator, .{ .only_look = true });
        defer answer.deinit();
        try testing.expectEqual(null, answer.report.gpu_ms);
    }
    for (0..6) |_| session.noteRender(try renderer.renderFrame(session, 64, 64));
    for ([_]bool{ true, false }) |only_look| {
        const answer = try session.ops().perfReport(allocator, .{ .only_look = only_look });
        defer answer.deinit();
        try testing.expect(answer.report.gpu_ms.? > 0);
        try testing.expectEqual(7, fixture.card.pictures);
    }
    // And closed again: what it timed is old.
    session.noteRender(.{});
    const answer = try session.ops().perfReport(allocator, .{});
    defer answer.deinit();
    try testing.expectEqual(7 + 12, fixture.card.pictures);
    try testing.expectEqual(1, session.gpu_timings.frames);
}

test "a run without a picture tells the CPU's side and says the GPU was not timed" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.session.setRenderer(null);
    const answer = try fixture.ask(.{ .frames = 20 });
    defer answer.deinit();
    try testing.expectEqual(null, answer.report.gpu_ms);
    try testing.expectEqual(0, answer.report.width);
    try testing.expect(std.mem.endsWith(u8, answer.report.verdict, "The GPU was not timed."));
}

test "a report refuses a run or a picture that is too large, and a replay that is not there" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try testing.expectError(error.InvalidField, fixture.ask(.{ .frames = 40_000 }));
    try testing.expectError(error.InvalidField, fixture.ask(.{ .frames = 10, .width = 9000, .height = 10 }));
    try testing.expectError(error.NotFound, fixture.ask(.{ .replay = "replays/none.replay" }));
    try testing.expectError(error.IoFailed, fixture.ask(.{ .replay = "../outside.replay" }));
}

/// A fifth of a second of Lua as the script starts, or in the frame `at`.
fn heavyOnce(comptime at: []const u8) []const u8 {
    return "local frame = 0\n" ++
        "local function load() local sum = 0 for step = 1, 1000000 do sum = sum + step end end\n" ++
        "function on_start(self) if " ++ at ++ " == 0 then load() end end\n" ++
        "function on_update(self, dt)\n" ++
        "  frame = frame + 1\n" ++
        "  if frame == " ++ at ++ " then load() end\n" ++
        "end\n";
}

test "asked once, right after the start, a fast game is fast: its first step and its first pictures are no measure of it" {
    for ([_]u32{ 2, 3, 12, 90 }) |frames| {
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const session = fixture.session;
        try fixture.write("scripts/level.lua", heavyOnce("0"));
        _ = try fixture.spawn("Level", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/level.lua\"}}");
        _ = try fixture.spawn("Crate", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"material\":\"gold\"}}");
        fixture.card.session = session;
        // The shaders are made for the first picture, the textures sent for
        // the second, and the card was asleep.
        fixture.card.cold_ns = &.{ 88 * std.time.ns_per_ms, 40 * std.time.ns_per_ms, 15 * std.time.ns_per_ms };
        try session.ops().setPlayState(.playing);
        try session.ops().step(frames);
        const answer = try session.ops().perfReport(allocator, .{});
        defer answer.deinit();
        const found = &answer.report;
        errdefer std.debug.print("after {d} frames: {s}\n", .{ frames, found.verdict });
        try testing.expect(std.mem.startsWith(u8, found.verdict, "Fast enough: "));
        try testing.expect(!found.over);
        // The crate, and the sun's one picture of its shadow.
        try testing.expectApproxEqAbs(1.35, found.gpu_ms.?, 0.001);
        try testing.expect(found.cpu_ms < 1);
    }
}

test "as it plays, one long frame is a stutter and does not make the game slow" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try @import("frame_history_ops.zig").keep(session);
    try fixture.write("scripts/door.lua", heavyOnce("100"));
    _ = try fixture.spawn("Door", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/door.lua\"}}");
    fixture.card.session = session;
    try session.ops().setPlayState(.playing);
    try session.ops().step(103);
    const answer = try session.ops().perfReport(allocator, .{});
    defer answer.deinit();
    const found = &answer.report;
    errdefer std.debug.print("{s}\n", .{found.verdict});
    try testing.expect(!found.over);
    try testing.expect(found.cpu_ms < 1);
    for (found.findings) |*finding| {
        errdefer std.debug.print("{s}: {s}\n", .{ @tagName(finding.kind), finding.what });
        if (finding.kind == .script) try testing.expect(finding.ms < 1);
    }
    // It is told all the same, as what it was.
    try testing.expectEqual(1, found.hitches.list.len);
    try testing.expectEqual(99, found.hitches.list[0].frame);
}

test "a run's slowest second is one that is slow, not one a single long frame is in" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // One frame of 1.6 seconds, all the doors together: 27 ms for each of its
    // second's. The tower's own second has 20 ms in every frame.
    try fixture.write("scripts/door.lua", "local frame = 0\nfunction on_update(self, dt)\n  frame = frame + 1\n" ++
        "  if frame == 70 then local sum = 0 for step = 1, 2000000 do sum = sum + step end end\nend\n");
    try fixture.write("scripts/tower.lua", busySource("200", "290"));
    inline for (1..9) |number| {
        _ = try fixture.spawn(std.fmt.comptimePrint("Door {d}", .{number}), "{\"Transform\":{},\"Script\":{\"path\":\"scripts/door.lua\"}}");
    }
    _ = try fixture.spawn("Tower", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/tower.lua\"}}");
    try fixture.save();
    const answer = try fixture.ask(.{ .frames = 300 });
    defer answer.deinit();
    const found = &answer.report;
    errdefer std.debug.print("{s}\n", .{found.verdict});
    try testing.expectEqualStrings("scripts/tower.lua", found.culprit().?.name);
    try testing.expect(found.stretch.?.first >= 190);
    const long = for (found.hitches.list) |*hitch| {
        if (hitch.frame == 69) break hitch;
    } else return error.LongFrameNotTold;
    try testing.expect(long.ms > 500);
}
