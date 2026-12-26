//! What of a scene that moves shortens the memory of the fog, where, and for
//! how long (`air_moves.zig`).
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const culling = @import("culling.zig");
const air_moves = @import("air_moves.zig");
const GpuLight = @import("../scene/light/light.zig").GpuLight;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Moves = air_moves.Moves;
const Told = [air_moves.most]air_moves.GpuMove;

const sun = GpuLight{ .dir_x = 0, .dir_y = -1, .dir_z = 0, .param_z = 1 };
const eye = [3]f32{ 0, 2, 40 };

/// From `eye` along -Z, 40 m to either side at the boxes.
fn sight() math.Mat {
    return zm.mul(
        zm.lookToRh(math.vec4(eye[0], eye[1], eye[2], 1), math.vec3(0, 0, -1), math.vec3(0, 1, 0)),
        zm.perspectiveFovRh(math.toRadians(60), 16.0 / 9.0, 0.1, 200),
    );
}

fn boxAt(x: f32) culling.Box {
    return .{ .min = .{ x, 0, 0 }, .max = .{ x + 1, 2, 1 } };
}

/// The box of an arm, `half` a length to either side of its pivot 8 m up, after a turn.
fn armAt(half: f32, turn: f32) culling.Box {
    const across = 0.1 + half * @abs(@cos(turn));
    const up = 0.1 + half * @abs(@sin(turn));
    return .{ .min = .{ -across, 8 - up, 0 }, .max = .{ across, 8 + up, 0.1 } };
}

const Hall = struct {
    moves: Moves = .{},
    told: Told = undefined,

    fn deinit(self: *Hall) void {
        self.moves.deinit(allocator);
    }

    /// One more frame, of which a fog will ask.
    fn frame(self: *Hall) void {
        self.moves.listen();
        self.moves.next();
    }

    fn move(self: *Hall, row: u32, from: culling.Box, to: culling.Box) void {
        self.moves.moved(allocator, row, from, to);
    }

    /// The arm of `row` goes on from `turn` by `step`.
    fn swing(self: *Hall, row: u32, half: f32, turn: f32, step: f32) void {
        self.move(row, armAt(half, turn), armAt(half, turn + step));
    }

    fn ask(self: *Hall, lights: []const GpuLight) []const air_moves.GpuMove {
        return self.told[0..self.moves.behind(lights, sight(), eye, &self.told)];
    }
};

test "a box is known for a while after it last moved, and then no more" {
    var hall = Hall{};
    defer hall.deinit();
    hall.frame();
    hall.move(0, boxAt(0), boxAt(0));
    for (0..air_moves.held_frames) |_| {
        try expectEqual(1, hall.ask(&.{sun}).len);
        hall.frame();
    }
    for (0..air_moves.held_frames) |_| hall.frame();
    try expectEqual(0, hall.ask(&.{sun}).len);
    // Three seconds later there is nothing left of it.
    for (0..air_moves.known_frames) |_| hall.frame();
    try expectEqual(0, hall.moves.places.items.len);
}

test "one that walks on is one box, and no longer than its last steps" {
    var hall = Hall{};
    defer hall.deinit();
    for (0..400) |index| {
        const at = @as(f32, @floatFromInt(index)) * 0.1 - 20;
        hall.frame();
        hall.move(3, boxAt(at - 0.1), boxAt(at));
        const told = hall.ask(&.{sun});
        try expectEqual(1, told.len);
        // Two spells of frames at most, a tenth of a metre each.
        try expect(told[0].high[0] - told[0].low[0] < 1.2 + 0.2 * @as(f32, air_moves.held_frames));
    }
}

test "a mill, a crane and a machine that stops and goes are let go of for good, and a door that opens again is new" {
    var hall = Hall{};
    defer hall.deinit();
    const Goes = enum { mill, crane, machine };
    for ([_]Goes{ .mill, .crane, .machine }, 0..) |goes, row| {
        var asked: usize = 0;
        var last: usize = 0;
        var turn: f32 = 0;
        for (0..2400) |frame| {
            hall.frame();
            const step: f32 = switch (goes) {
                .mill => 0.05,
                // Nine degrees a second: it is a quarter round, and its box the largest, after ten.
                .crane => math.toRadians(0.15),
                // A third of a second of every four thirds.
                .machine => if (frame % 80 < 20) math.toRadians(4.5) else 0,
            };
            if (step > 0) hall.swing(@intCast(row), if (goes == .crane) 7 else 2, turn, step);
            turn += step;
            if (hall.ask(&.{sun}).len > 0) {
                asked += 1;
                last = frame;
            }
        }
        // From its first frame on, but no longer than some seconds: the machine for three of its starts.
        const at_most: usize = if (goes == .machine) 3 * 80 else air_moves.busy_frames + 2 * air_moves.held_frames;
        try expect(asked > 60 and last < at_most);
        for (0..2 * air_moves.known_frames) |_| hall.frame();
    }
    for (0..3) |_| {
        hall.frame();
        hall.move(9, boxAt(0), boxAt(0.5));
        try expectEqual(1, hall.ask(&.{sun}).len);
        for (0..2 * air_moves.known_frames) |_| hall.frame();
    }
}

test "one of which only every third frame tells is let go of as soon as any other" {
    var last: [2]usize = @splat(0);
    for (&last, [_]usize{ 1, 3 }) |*asked, every| {
        var hall = Hall{};
        defer hall.deinit();
        var turn: f32 = 0;
        for (0..600) |frame| {
            hall.frame();
            if (frame % every == 0) {
                const step = math.toRadians(0.15) * @as(f32, @floatFromInt(every));
                hall.swing(0, 7, turn, step);
                turn += step;
            }
            if (hall.ask(&.{sun}).len > 0) asked.* = frame;
        }
    }
    try expect(last[0] > 100 and last[0] <= last[1] and last[1] < last[0] + 5);
}

test "a mill stays let go of over a cut of the camera, and where the origin moves nothing has moved" {
    var hall = Hall{};
    defer hall.deinit();
    var turn: f32 = 0;
    for (0..300) |frame| {
        hall.frame();
        hall.swing(0, 2, turn, 0.05);
        turn += 0.05;
        // One comes that was never seen to move, in the frame of the cut: it was not there for the fog.
        if (frame % 100 == 50) {
            if (frame > 200) hall.move(1, boxAt(10), boxAt(11));
            hall.moves.cut();
        }
        if (frame > 70 + air_moves.round_frames) try expectEqual(0, hall.ask(&.{sun}).len);
    }
    // One who walks, and then everybody is ten metres farther on, those who stood too, and the camera with them.
    for (0..60) |frame| {
        const at = @as(f32, @floatFromInt(frame)) * 0.1 - 20;
        hall.frame();
        hall.swing(0, 2, turn, 0.05);
        turn += 0.05;
        hall.move(2, boxAt(at - 0.1), boxAt(at));
    }
    hall.frame();
    var there = armAt(2, turn + 0.05);
    there.min[0] += 10;
    there.max[0] += 10;
    hall.move(0, armAt(2, turn), there);
    hall.move(2, boxAt(-14.1), boxAt(-4));
    for (3..200) |row| hall.move(@intCast(row), boxAt(-10), boxAt(0));
    hall.moves.cut();
    const told = hall.ask(&.{sun});
    try expectEqual(1, told.len);
    try expectEqual(@as(f32, -4), told[0].low[0]);
    try expectEqual(2, hall.moves.places.items.len);
    for (0..60) |_| {
        turn += 0.05;
        hall.frame();
        var from = armAt(2, turn);
        var to = armAt(2, turn + 0.05);
        for ([_]*culling.Box{ &from, &to }) |box| {
            box.min[0] += 10;
            box.max[0] += 10;
        }
        hall.move(0, from, to);
        for (hall.ask(&.{sun})) |*one| try expect(one.low[0] == -4);
    }
}

test "a door that is used again and again is let go of, and has its place again once it has rested" {
    var hall = Hall{};
    defer hall.deinit();
    const swings = 20;
    for ([_]usize{ 1, 2, 3, 4, 5, 1 }, 0..) |times, use| {
        for (0..swings) |frame| {
            hall.frame();
            const there = @as(f32, @floatFromInt(if (use % 2 == 0) frame else swings - 1 - frame)) * 0.05;
            hall.move(0, boxAt(there), boxAt(there + 0.05));
            try expectEqual(@as(usize, if (times <= air_moves.most_starts) 1 else 0), hall.ask(&.{sun}).len);
        }
        // A second between two uses, and three before the last.
        for (0..if (times == 5) air_moves.known_frames + air_moves.held_frames else 60) |_| hall.frame();
    }
}

test "what jumps is where it was and where it is, not all that lies between" {
    var hall = Hall{};
    defer hall.deinit();
    hall.frame();
    hall.move(0, boxAt(-15), boxAt(15));
    const told = hall.ask(&.{sun});
    try expectEqual(2, told.len);
    for (told) |*one| try expectEqual(1, one.high[0] - one.low[0]);
    // To and fro for ever: let go of, as a machine is.
    for (0..100) |frame| {
        const far = frame % 2 == 0;
        hall.frame();
        hall.move(0, boxAt(if (far) 15 else -15), boxAt(if (far) -15 else 15));
        // Where it was at first is known for as long as of any other.
        if (frame > air_moves.most_starts + 2 * air_moves.held_frames) try expectEqual(0, hall.ask(&.{sun}).len);
    }
}

test "what goes leaves its box for a while, and another caster of its row is another" {
    var hall = Hall{};
    defer hall.deinit();
    hall.frame();
    hall.moves.gone(allocator, 5, boxAt(-10));
    hall.move(5, boxAt(10), boxAt(10));
    const told = hall.ask(&.{sun});
    try expectEqual(2, told.len);
    for (told) |*one| try expectEqual(1, one.high[0] - one.low[0]);
    for (0..4 * air_moves.held_frames) |_| hall.frame();
    try expectEqual(1, hall.moves.places.items.len);
}

test "a box is told with the sun and the lamps that throw its shadow into the picture, and with no others" {
    var hall = Hall{};
    defer hall.deinit();
    hall.frame();
    hall.move(0, boxAt(0), boxAt(0));
    // The sun above throws the shadow of this one behind the camera.
    hall.move(1, .{ .min = .{ -9, 0, 60 }, .max = .{ 9, 20, 61 } }, .{ .min = .{ -9, 0, 60 }, .max = .{ 9, 20, 61 } });
    const near = GpuLight{ .dir_w = 1, .pos_x = 5, .pos_y = 1, .pos_z = 0, .pos_w = 8, .param_z = 1 };
    var far = near;
    far.pos_x = 50;
    var plain = near;
    plain.param_z = 0;
    const told = hall.ask(&.{ far, near, plain, sun });
    try expectEqual(2, told.len);
    try expectEqual([4]f32{ 0, 1, 0, 0 }, told[0].light);
    try expectEqual([4]f32{ 5, 1, 0, 1 }, told[1].light);
}

test "a car among eight lamps leaves room for a door" {
    var hall = Hall{};
    defer hall.deinit();
    var lamps: [8]GpuLight = undefined;
    for (&lamps, 0..) |*lamp, index| lamp.* = .{ .dir_w = 1, .pos_x = @as(f32, @floatFromInt(index)) * 2 - 7, .pos_y = 5, .pos_z = 1, .pos_w = 30, .param_z = 1 };
    for (0..100) |frame| {
        const at = @as(f32, @floatFromInt(frame)) * 0.1 - 5;
        hall.frame();
        hall.move(0, .{ .min = .{ at, 0, 0 }, .max = .{ at + 4.5, 1.5, 2 } }, .{ .min = .{ at + 0.1, 0, 0 }, .max = .{ at + 4.6, 1.5, 2 } });
        if (frame >= 80) {
            const open = @as(f32, @floatFromInt(frame - 80)) * 0.05;
            hall.move(1, .{ .min = .{ -8, 0, -4 }, .max = .{ -7, 2, -3.95 + open } }, .{ .min = .{ -8, 0, -4 }, .max = .{ -7, 2, -3.9 + open } });
        }
        const told = hall.ask(&lamps);
        try expectEqual(air_moves.most, told.len);
        var doors: usize = 0;
        for (told) |*one| {
            if (one.low[2] == -4) doors += 1;
        }
        // While it is new, the door is asked about with some of them, and so is the car.
        if (frame > 90) try expect(doors >= 2 and doors < air_moves.most);
    }
}

test "a scene that was made anew, a box without an end, and a scene without fog tell of nothing" {
    var hall = Hall{};
    defer hall.deinit();
    for (0..300) |frame| {
        hall.moves.next();
        hall.move(@intCast(frame), boxAt(0), boxAt(1));
        try expectEqual(0, hall.ask(&.{sun}).len);
    }
    // Nor does it take any memory.
    try expectEqual(0, hall.moves.places.capacity + hall.moves.of_row.capacity + hall.moves.order.capacity);
    hall.frame();
    const endless = culling.Box{ .min = @splat(-std.math.inf(f32)), .max = @splat(std.math.inf(f32)) };
    hall.move(0, endless, endless);
    try expectEqual(0, hall.ask(&.{sun}).len);
    hall.move(0, boxAt(0), boxAt(1));
    try expectEqual(1, hall.ask(&.{sun}).len);
    hall.moves.forget();
    try expectEqual(0, hall.ask(&.{sun}).len);
    // The fog is gone, and after a while what moves is not written down any more.
    for (0..200) |_| {
        hall.moves.next();
        hall.move(0, boxAt(0), boxAt(1));
    }
    try expectEqual(0, hall.moves.places.items.len);
}

test "a door that opens has its place among fifty who walk and a wood that sways, and none of them is a box over the hall" {
    var hall = Hall{};
    defer hall.deinit();
    const walkers = 50;
    const trees = 300;
    // Up and down the hall at a step of 1.5 m a second, each in a lane and at a pace of their own; some meet.
    const at = struct {
        fn at(index: usize, frame: usize) culling.Box {
            const n: f32 = @floatFromInt(index);
            const seconds = @as(f32, @floatFromInt(frame)) / 60;
            const z = 14 * @sin(n * 1.7 + seconds * 1.5 / 14) + 10;
            const x = @mod(n * 7.3, 30) - 15;
            return .{ .min = .{ x - 0.25, 0, z - 0.25 }, .max = .{ x + 0.25, 1.9, z + 0.25 } };
        }
    }.at;
    const tree = struct {
        fn tree(index: usize, frame: usize) culling.Box {
            const n: f32 = @floatFromInt(index);
            const sway = 0.2 * @sin(n + @as(f32, @floatFromInt(frame)) * 0.04);
            return .{ .min = .{ n * 0.2 - 30 + sway, 0, -30 }, .max = .{ n * 0.2 - 26 + sway, 9, -26 } };
        }
    }.tree;
    const leaf = struct {
        /// A door 1.2 m wide in the wall at the end, that swings on its hinge.
        fn leaf(open: f32) culling.Box {
            const angle = open * std.math.pi / 2;
            return .{ .min = .{ 0, 0, -20 }, .max = .{ 1.2 * @cos(angle) + 0.06, 2.3, -19.94 + 1.2 * @sin(angle) } };
        }
    }.leaf;
    const opens = 400;
    var before: Told = undefined;
    var before_count: usize = 0;
    var changes: usize = 0;
    for (0..700) |frame| {
        hall.frame();
        for (0..trees) |index| hall.move(@intCast(walkers + index), tree(index, frame), tree(index, frame + 1));
        for (0..walkers) |index| hall.move(@intCast(index), at(index, frame), at(index, frame + 1));
        if (frame >= opens and frame < opens + 30) {
            hall.move(walkers + trees, leaf(@as(f32, @floatFromInt(frame - opens)) / 30), leaf(@as(f32, @floatFromInt(frame - opens + 1)) / 30));
        }
        const told = hall.ask(&.{sun});
        // The wood is let go of after some seconds, as a mill is.
        if (frame < 300) continue;
        try expectEqual(air_moves.most, told.len);
        var door = false;
        for (told) |*one| {
            door = door or one.low[2] == -20;
            // Their last two thirds of a second, and never two of them in one.
            if (one.low[2] != -20) try expect(one.high[0] - one.low[0] < 0.51 and one.high[2] - one.low[2] < 0.5 + 1.1);
        }
        // From a third of its way on, and until it is forgotten.
        if (frame >= opens + 10 and frame < opens + 30 + air_moves.held_frames) try expect(door);
        // The choice stays: who is asked about is known by the lane.
        if (frame > 300) for (told) |*one| {
            for (before[0..before_count]) |*old| {
                if (old.low[0] == one.low[0]) break;
            } else changes += 1;
        };
        before = hall.told;
        before_count = told.len;
    }
    std.debug.print("the air asks about {d} others in 400 frames\n", .{changes});
    try expect(changes < 40);
}
