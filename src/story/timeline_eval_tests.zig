//! Tests for what a time line is at a moment (`timeline_eval.zig`).
const std = @import("std");
const testing = std.testing;
const file_mod = @import("timeline_file.zig");
const plan_mod = @import("timeline_plan.zig");
const eval = @import("timeline_eval.zig");
const camera_rig = @import("camera_rig.zig");
const Shelf = @import("timeline_plan_tests.zig").Shelf;

fn planOf(shelf: *Shelf, text: []const u8) !*plan_mod.Plan {
    try shelf.put("t", text);
    return shelf.plan("t");
}

test "a track holds its first key before it, its last after, and never passes a key between them" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    const plan = try planOf(&shelf,
        \\{ "length": 10, "keys": [
        \\  { "at": 2, "entity": "Lamp", "field": "Light.intensity", "value": 1 },
        \\  { "at": 4, "entity": "Lamp", "field": "Light.intensity", "value": 3 },
        \\  { "at": 5, "entity": "Lamp", "field": "Light.intensity", "value": 3.5 },
        \\  { "at": 8, "entity": "Lamp", "field": "Light.intensity", "value": 0 } ] }
    );
    defer plan.deinit();
    const track = &plan.tracks[0];
    try testing.expectEqual(@as(f64, 1), eval.valueAt(track, 0, false).?.number);
    try testing.expectEqual(@as(f64, 0), eval.valueAt(track, 9.5, false).?.number);
    try testing.expectEqual(@as(f64, 3), eval.valueAt(track, 4, false).?.number);
    var before: f64 = 1;
    for (0..301) |step| {
        const now = eval.valueAt(track, 2 + @as(f64, @floatFromInt(step)) / 100, false).?.number;
        // Up all the way to 3.5, and never above it.
        try testing.expect(now >= before - 1e-12 and now <= 3.5 + 1e-12);
        before = now;
    }
    // It flows through the middle key: no stop there.
    const slope = (eval.valueAt(track, 4.01, false).?.number - eval.valueAt(track, 3.99, false).?.number) / 0.02;
    try testing.expect(slope > 0.5);
}

test "an ease, a drawn curve, a step and a jump each do what they say" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    const plan = try planOf(&shelf,
        \\{ "length": 10, "keys": [
        \\  { "at": 0, "entity": "A", "field": "X.linear", "value": 0 }, { "at": 4, "entity": "A", "field": "X.linear", "value": 8, "ease": "linear" },
        \\  { "at": 0, "entity": "A", "field": "X.step", "value": 0 }, { "at": 4, "entity": "A", "field": "X.step", "value": 8, "ease": "step" },
        \\  { "at": 0, "entity": "A", "field": "X.drawn", "value": 0 }, { "at": 4, "entity": "A", "field": "X.drawn", "value": 8, "curve": [0, 1, 0, 1] },
        \\  { "at": 0, "entity": "A", "field": "X.jump", "value": 0 }, { "at": 2, "entity": "A", "field": "X.jump", "value": 1, "ease": "linear" }, { "at": 2, "entity": "A", "field": "X.jump", "value": 5 }, { "at": 4, "entity": "A", "field": "X.jump", "value": 6, "ease": "linear" },
        \\  { "at": 0, "entity": "A", "field": "X.flag", "value": true }, { "at": 3, "entity": "A", "field": "X.flag", "value": false },
        \\  { "at": 0, "entity": "A", "field": "X.name", "value": "red" }, { "at": 3, "entity": "A", "field": "X.name", "value": "blue" } ] }
    );
    defer plan.deinit();
    const Named = struct {
        fn at(tracks: []const plan_mod.Track, field: []const u8, time: f64) file_mod.KeyValue {
            for (tracks) |*track| if (std.mem.eql(u8, track.field, field)) return eval.valueAt(track, time, false).?;
            unreachable;
        }
    };
    try testing.expectEqual(@as(f64, 2), Named.at(plan.tracks, "linear", 1).number);
    try testing.expectEqual(@as(f64, 0), Named.at(plan.tracks, "step", 3.99).number);
    try testing.expectEqual(@as(f64, 8), Named.at(plan.tracks, "step", 4).number);
    try testing.expect(Named.at(plan.tracks, "drawn", 1).number > 5);
    try testing.expectApproxEqAbs(@as(f64, 1), Named.at(plan.tracks, "jump", 1.9999).number, 1e-3);
    try testing.expectEqual(@as(f64, 5), Named.at(plan.tracks, "jump", 2).number);
    try testing.expectEqual(true, Named.at(plan.tracks, "flag", 2.9).flag);
    try testing.expectEqual(false, Named.at(plan.tracks, "flag", 3).flag);
    try testing.expectEqualStrings("blue", Named.at(plan.tracks, "name", 7).text);
}

test "a rotation in degrees may go round more than once, and a quaternion goes the short way" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    const plan = try planOf(&shelf,
        \\{ "length": 4, "keys": [
        \\  { "at": 0, "entity": "Wheel", "field": "Transform.rotation", "value": [0, 0, 0] },
        \\  { "at": 4, "entity": "Wheel", "field": "Transform.rotation", "value": [0, 720, 0], "ease": "linear" },
        \\  { "at": 0, "entity": "Head", "field": "Transform.rotation", "value": [0, 0, 0, 1] },
        \\  { "at": 4, "entity": "Head", "field": "Transform.rotation", "value": [0, -0.7071068, 0, -0.7071068], "ease": "linear" } ] }
    );
    defer plan.deinit();
    const quarter = eval.valueAt(&plan.tracks[0], 0.5, true).?.lanes;
    try testing.expectEqual(@as(u8, 4), quarter.count);
    // A quarter of a turn: 90 degrees about Y.
    try testing.expectApproxEqAbs(@as(f32, 0.70710), quarter.values[1], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.70710), quarter.values[3], 1e-4);
    const head = eval.valueAt(&plan.tracks[1], 2, true).?.lanes;
    // Half of 90 degrees, whichever sign the file wrote.
    try testing.expectApproxEqAbs(@as(f32, 0.38268), @abs(head.values[1]), 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0.92388), @abs(head.values[3]), 1e-3);
}

test "a step of the clock tells each row once, forwards and backwards, and the end with the last" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    const plan = try planOf(&shelf,
        \\{ "length": 1, "events": [ { "at": 0, "event": "start" }, { "at": 0.5, "event": "a" }, { "at": 0.5, "event": "b" }, { "at": 0.75, "event": "c" }, { "at": 1, "event": "end" } ] }
    );
    defer plan.deinit();
    var told: usize = 0;
    var frame: usize = 0;
    while (frame < 60) : (frame += 1) {
        const from = eval.snap(@as(f64, @floatFromInt(frame)) / 60, 1);
        const to = eval.snap(@as(f64, @floatFromInt(frame + 1)) / 60, 1);
        const rows = eval.crossed(file_mod.Event, plan.events, .{ .from = from, .to = to, .last = frame == 59 });
        for (rows) |row| {
            const names = [_][]const u8{ "start", "a", "b", "c", "end" };
            try testing.expectEqualStrings(names[told], row.row.event);
            told += 1;
        }
    }
    try testing.expectEqual(@as(usize, 5), told);
    // Backwards: the same five, the other way.
    told = 0;
    frame = 60;
    while (frame > 0) : (frame -= 1) {
        const from = eval.snap(@as(f64, @floatFromInt(frame)) / 60, 1);
        const to = eval.snap(@as(f64, @floatFromInt(frame - 1)) / 60, 1);
        told += eval.crossed(file_mod.Event, plan.events, .{ .from = from, .to = to, .first = frame == 60 }).len;
    }
    try testing.expectEqual(@as(usize, 5), told);
    // One long step, as a skip takes, goes over everything.
    try testing.expectEqual(@as(usize, 5), eval.crossed(file_mod.Event, plan.events, .{ .from = 0, .to = 1, .last = true }).len);
    try testing.expectEqual(@as(usize, 0), eval.crossed(file_mod.Event, plan.events, .{ .from = 0.6, .to = 0.6 }).len);
}

test "the clock's grid: a hundred seconds of ticks and a jump there are the same number" {
    var time: f64 = 0;
    for (0..6000) |_| time = eval.snap(time + 1.0 / 60.0, 200);
    try testing.expectEqual(eval.snap(100, 200), time);
    // Half speed too.
    time = 0;
    for (0..6000) |_| time = eval.snap(time + 0.5 / 60.0, 200);
    try testing.expectEqual(eval.snap(50, 200), time);
    try testing.expectEqual(@as(f64, 200), eval.snap(1000, 200));
    try testing.expectEqual(@as(f64, 0), eval.snap(-1, 200));
    try testing.expectEqual(@as(f64, 0), eval.snap(std.math.nan(f64), 200));
}

/// A stage with a player's camera and two people.
const Set = struct {
    fn body(_: *const anyopaque, name: []const u8) ?camera_rig.Body {
        if (std.mem.eql(u8, name, "Guard")) return .{ .position = .{ 0, 0.9, 0 }, .feet = 0, .height = 1.8, .character = true };
        return null;
    }
    fn camera(_: *const anyopaque, name: []const u8) ?camera_rig.View {
        if (std.mem.eql(u8, name, "game")) return .{ .position = .{ 1, 2, 9 }, .rotation = .{ 0, 0, 0, 1 }, .fov = 60 };
        return null;
    }
};
const nothing: u8 = 0;
const stage: eval.Stage = .{ .ctx = &nothing, .body = Set.body, .camera = Set.camera };

test "a glide ends exactly on the shot, and the player's camera comes back without a jump" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    const plan = try planOf(&shelf,
        \\{ "length": 10, "shots": [
        \\  { "at": 1, "name": "in", "position": [5, 2, 0], "look_at": "Guard", "blend": 1, "fov": 40 },
        \\  { "at": 4, "name": "close", "frame": ["Guard"], "size": "close" },
        \\  { "at": 7, "camera": "game", "blend": 2 } ] }
    );
    defer plan.deinit();
    // Before the first shot the picture is the player's.
    try testing.expectEqual(@as(?eval.View, null), eval.pictureAt(plan, 0.5, stage));
    // The glide starts at the player's camera.
    const first = eval.pictureAt(plan, 1, stage).?;
    try testing.expectEqual([3]f32{ 1, 2, 9 }, first.position);
    try testing.expectEqual(@as(f32, 60), first.fov);
    const arrived = eval.pictureAt(plan, 2, stage).?;
    try testing.expectEqual([3]f32{ 5, 2, 0 }, arrived.position);
    try testing.expectEqual(@as(f32, 40), arrived.fov);
    // A cut is a cut.
    try testing.expect(eval.cutsBetween(plan, 3.99, 4.0));
    try testing.expect(!eval.cutsBetween(plan, 0.99, 1.0));
    try testing.expect(!eval.cutsBetween(plan, 4.0, 4.02));
    // The way back: the last frame before the end is a hair from the player's
    // camera, and from then on there is no film camera at all.
    const nearly = eval.pictureAt(plan, 9 - 1.0 / 60.0, stage).?;
    for (nearly.position, [3]f32{ 1, 2, 9 }) |lane, wanted| try testing.expectApproxEqAbs(wanted, lane, 0.003);
    try testing.expectApproxEqAbs(@as(f32, 60), nearly.fov, 0.01);
    try testing.expectEqual(@as(?eval.View, null), eval.pictureAt(plan, 9, stage));
    try testing.expectEqual(@as(?eval.View, null), eval.pictureAt(plan, 10, stage));
    try testing.expect(!eval.cutsBetween(plan, 9.9, 10.0));
}

test "a flash is what covers the picture and is gone again at once, not the dark between two places" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    const plan = try planOf(&shelf,
        \\{ "length": 10, "fades": [
        \\  { "at": 0, "for": 0.3, "from": 1, "to": 0 },
        \\  { "at": 2, "for": 0.2, "from": 0.9, "to": 0, "color": [1, 1, 1] },
        \\  { "at": 3, "for": 0.1, "from": 0, "to": 1, "color": [1, 1, 1] }, { "at": 3.1, "for": 0.2, "from": 1, "to": 0, "color": [1, 1, 1] },
        \\  { "at": 5, "for": 0.2, "from": 0, "to": 1 }, { "at": 6, "for": 0.2, "from": 1, "to": 0 },
        \\  { "at": 9.8, "for": 0.2, "from": 0, "to": 1 } ] }
    );
    defer plan.deinit();
    for ([_]f64{ 2, 2.1, 3.05, 3.1, 3.2 }) |time| try testing.expect(eval.isFlashAt(plan, time));
    for ([_]f64{ 0, 0.1, 5.1, 5.5, 6.1, 9.9 }) |time| try testing.expect(!eval.isFlashAt(plan, time));
}

test "bars come in with the film and go with it, and a fade stays where it ended" {
    var shelf: Shelf = .init(testing.allocator);
    defer shelf.deinit();
    const plan = try planOf(&shelf,
        \\{ "length": 10, "bars": 2.39, "shots": [ { "at": 0, "position": [0, 1, 0] }, { "at": 8, "camera": "game", "blend": 2 } ],
        \\  "fades": [ { "at": 1, "for": 2, "from": 1, "to": 0.25, "color": [1, 0, 0] } ] }
    );
    defer plan.deinit();
    try testing.expectEqual(@as(f32, 0), eval.barsAt(plan, 0));
    try testing.expectEqual(@as(f32, 1), eval.barsAt(plan, 4));
    try testing.expectApproxEqAbs(@as(f32, 0.5), eval.barsAt(plan, 8.25), 1e-5);
    try testing.expectEqual(@as(f32, 0), eval.barsAt(plan, 9));
    try testing.expectEqual(@as(f32, 0), eval.coverAt(plan, 0.5).amount);
    try testing.expectEqual(@as(f32, 1), eval.coverAt(plan, 1).amount);
    try testing.expectApproxEqAbs(@as(f32, 0.625), eval.coverAt(plan, 2).amount, 1e-5);
    try testing.expectEqual(@as(f32, 0.25), eval.coverAt(plan, 9).amount);
    try testing.expectEqual([3]f32{ 1, 0, 0 }, eval.coverAt(plan, 9).color);
}
