const std = @import("std");
const motions_mod = @import("motions.zig");
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;
const Motion = motions_mod.Motion;
const Move = motions_mod.Move;
const Shift = motions_mod.Shift;

/// One widget of a screen that is laid out every frame.
const Stage = struct {
    world: World,
    motions: motions_mod.Motions = .{},
    entity: u32,
    facts: [motions_mod.max_moves]motions_mod.Fact = @splat(.{}),

    fn init(moves: []const Move) !Stage {
        var world = World.init(allocator);
        errdefer world.deinit();
        const entity = try world.createEntity();
        var motion = Motion{};
        for (moves) |move| try expect(motion.add(move));
        try world.setComponent(entity, Motion, motion);
        return .{ .world = world, .entity = entity };
    }

    fn deinit(self: *Stage) void {
        self.motions.deinit(allocator);
        self.world.deinit();
    }

    fn own(self: *Stage) *const Motion {
        return self.world.getComponent(self.entity, Motion).?;
    }

    /// A layout that has the widget in it.
    fn lay(self: *Stage) !void {
        self.motions.begin();
        _ = try self.motions.meet(allocator, .{ .key = .{ .entity = self.entity } }, self.own(), &self.facts);
        self.motions.finish();
    }

    /// One that has not.
    fn layWithout(self: *Stage) void {
        self.motions.begin();
        self.motions.finish();
    }

    fn step(self: *Stage, frames: usize) void {
        for (0..frames) |_| _ = self.motions.step(&self.world);
    }

    /// The pointer comes to it, or goes.
    fn point(self: *Stage, is_pointed: bool) void {
        self.motions.trackOf(.{ .entity = self.entity }).?.is_pointed = is_pointed;
    }

    fn shift(self: *Stage, place: ?u32) Shift {
        return self.motions.shiftOf(self.motions.trackOf(.{ .entity = self.entity }).?, self.own(), place);
    }

    /// A line in the widget that says `number`.
    fn says(self: *Stage, number: f64) ?f64 {
        const counter = motions_mod.Counter{ .motions = &self.motions, .track = self.motions.trackOf(.{ .entity = self.entity }).?, .motion = self.own() };
        return counter.said("gold", number);
    }
};

test "ui.motions: what comes into sight comes from where it says, and stands where it stands at the end" {
    var stage = try Stage.init(&.{ .{ .seconds = 0.5 }, .{ .kind = .slide, .by = .{ 0, 80, 0, 0 }, .seconds = 0.5 }, .{ .kind = .grow, .amount = 0.5, .seconds = 0.5 } });
    defer stage.deinit();
    try stage.lay();
    try expect(stage.motions.is_moving);
    try expectEqual(Shift{ .seen = 0, .size = 0.5, .by = .{ 0, 80 } }, stage.shift(null));
    var before = stage.shift(null);
    for (0..30) |_| {
        stage.step(1);
        try stage.lay();
        const now = stage.shift(null);
        try expect(now.seen > before.seen and now.size > before.size and now.by[1] < before.by[1]);
        before = now;
    }
    try expect(before.isRest());
    try expect(!stage.motions.is_moving);
    // It is there: another layout begins nothing.
    try stage.lay();
    try expect(!stage.motions.is_moving);
    // Out of sight and back, it comes again.
    stage.layWithout();
    try stage.lay();
    try expectEqual(@as(f32, 0), stage.shift(null).seen);
}

test "ui.motions: one after the other: what waits for its turn is not there yet" {
    var stage = try Stage.init(&.{.{ .each = 0.1, .seconds = 0.2, .delay = 0.1 }});
    defer stage.deinit();
    try stage.lay();
    stage.motions.trackOf(.{ .entity = stage.entity }).?.many = 4;
    // The widget itself is where it is.
    try expect(stage.shift(null).isRest());
    stage.step(12);
    try expect(stage.shift(0).seen > 0 and stage.shift(0).seen < 1);
    try expectEqual(@as(f32, 0), stage.shift(1).seen);
    stage.step(12);
    try expect(stage.shift(0).isRest());
    try expect(stage.shift(2).seen > stage.shift(3).seen or stage.shift(3).seen == 0);
    try expect(stage.motions.is_moving);
    stage.step(12);
    try expect(stage.shift(3).isRest() and !stage.motions.is_moving);
}

test "ui.motions: a shake for what fell, a pulse for what rose, and nothing for what is as it was" {
    var stage = try Stage.init(&.{ .{ .on = .fall, .kind = .shake, .seconds = 0.4 }, .{ .on = .rise, .kind = .pulse, .amount = 1.5, .seconds = 0.4 }, .{ .on = .change, .kind = .blink, .amount = 0.5, .seconds = 0.4 } });
    defer stage.deinit();
    const says = struct {
        fn call(on: *Stage, number: f64) void {
            for (&on.facts) |*fact| fact.seen = .{ .hash = @bitCast(number), .number = number };
        }
    }.call;
    says(&stage, 100);
    try stage.lay();
    try stage.lay();
    try expect(!stage.motions.is_moving);

    says(&stage, 60);
    try stage.lay();
    stage.step(2);
    const hurt = stage.shift(null);
    try expect(hurt.by[0] != 0 and hurt.size == 1 and hurt.seen < 1);
    // It goes one way and the other.
    var least: f32 = 0;
    var most: f32 = 0;
    for (0..22) |_| {
        stage.step(1);
        least = @min(least, stage.shift(null).by[0]);
        most = @max(most, stage.shift(null).by[0]);
    }
    try expect(least < -1 and most > 1);
    try expect(stage.shift(null).isRest() and !stage.motions.is_moving);

    says(&stage, 80);
    try stage.lay();
    stage.step(3);
    try expect(stage.shift(null).size > 1.1 and stage.shift(null).by[0] == 0);
}

test "ui.motions: under a hand it goes there and stays, and comes back from where it is" {
    var stage = try Stage.init(&.{.{ .on = .hover, .kind = .grow, .amount = 1.2, .seconds = 0.2, .ease = .linear }});
    defer stage.deinit();
    try stage.lay();
    stage.step(30);
    try expect(stage.shift(null).isRest());
    stage.point(true);
    stage.step(6);
    try expectApprox(@as(f32, 1.1), stage.shift(null).size, 0.001);
    stage.step(60);
    try expectApprox(@as(f32, 1.2), stage.shift(null).size, 0.001);
    stage.point(false);
    stage.step(3);
    try expectApprox(@as(f32, 1.15), stage.shift(null).size, 0.001);
    stage.step(9);
    try expect(stage.shift(null).isRest() and !stage.motions.is_moving);

    // What its `when` does not let move stands still under the pointer too.
    stage.facts[0].is_on = false;
    try stage.lay();
    stage.point(true);
    stage.step(30);
    try expect(stage.shift(null).isRest());
}

test "ui.motions: a hand that only passes over moves nothing that waits a little, and leaving never waits" {
    var stage = try Stage.init(&.{.{ .on = .hover, .kind = .grow, .amount = 1.2, .seconds = 0.2, .delay = 0.1, .ease = .linear }});
    defer stage.deinit();
    try stage.lay();
    stage.point(true);
    stage.step(5);
    try expect(stage.shift(null).isRest());
    stage.point(false);
    stage.step(1);
    try expect(stage.shift(null).isRest() and !stage.motions.is_moving);
    // Back again it waits as long as the first time.
    stage.point(true);
    stage.step(5);
    try expect(stage.shift(null).isRest());
    stage.step(30);
    try expectApprox(@as(f32, 1.2), stage.shift(null).size, 0.001);
    stage.point(false);
    stage.step(1);
    try expect(stage.shift(null).size < 1.199);
    stage.step(11);
    try expect(stage.shift(null).isRest() and !stage.motions.is_moving);
}

test "ui.motions: what goes on and on ends at the end of a turn once nobody waits for it" {
    var stage = try Stage.init(&.{.{ .on = .always, .kind = .blink, .amount = 0, .seconds = 1 }});
    defer stage.deinit();
    try stage.lay();
    stage.step(30);
    try expectApprox(@as(f32, 0), stage.shift(null).seen, 0.001);
    stage.step(30);
    try expectApprox(@as(f32, 1), stage.shift(null).seen, 0.001);
    stage.step(20);
    stage.facts[0].is_on = false;
    try stage.lay();
    stage.step(20);
    try expect(stage.shift(null).seen < 0.9);
    stage.step(20);
    try expect(stage.shift(null).isRest() and !stage.motions.is_moving);
}

test "ui.motions: what goes is drawn until it has gone, and comes back from where it was" {
    var stage = try Stage.init(&.{ .{ .seconds = 0.5, .ease = .linear }, .{ .on = .hide, .seconds = 0.5, .ease = .linear } });
    defer stage.deinit();
    try stage.lay();
    stage.step(30);
    try stage.lay();
    try expect(stage.motions.lingers(stage.entity, stage.own()));
    stage.step(10);
    try expectApprox(@as(f32, 2.0 / 3.0), stage.shift(null).seen, 0.001);
    // It is still on its way, and goes no other way for being asked again.
    try expect(stage.motions.lingers(stage.entity, stage.own()));
    try expectApprox(@as(f32, 2.0 / 3.0), stage.shift(null).seen, 0.001);

    stage.motions.stays(stage.entity, stage.own());
    try expectApprox(@as(f32, 2.0 / 3.0), stage.shift(null).seen, 0.001);
    stage.step(5);
    try expectApprox(@as(f32, 5.0 / 6.0), stage.shift(null).seen, 0.001);
    stage.step(5);
    try expect(stage.shift(null).isRest());

    try expect(stage.motions.lingers(stage.entity, stage.own()));
    var lays_out = false;
    for (0..30) |_| lays_out = stage.motions.step(&stage.world);
    try expect(lays_out);
    try expect(!stage.motions.lingers(stage.entity, stage.own()));
    // What says nothing about going goes.
    var plain = try Stage.init(&.{.{}});
    defer plain.deinit();
    try plain.lay();
    try expect(!plain.motions.lingers(plain.entity, plain.own()));
}

test "ui.motions: a screen waits for the last of its widgets to go, and for none that does not say how" {
    var stage = try Stage.init(&.{.{ .on = .hide, .seconds = 0.2 }});
    defer stage.deinit();
    const other = try stage.world.createEntity();
    var slow = Motion{};
    try expect(slow.add(.{ .on = .hide, .kind = .slide, .seconds = 0.5, .delay = 0.1 }));
    try stage.world.setComponent(other, Motion, slow);
    stage.motions.begin();
    for ([_]u32{ stage.entity, other }) |entity| {
        _ = try stage.motions.meet(allocator, .{ .key = .{ .entity = entity } }, stage.world.getComponent(entity, Motion).?, &stage.facts);
    }
    stage.motions.finish();
    try expect(stage.motions.leaveAll(&stage.world));
    stage.step(35);
    try expect(!stage.motions.isGone(&stage.world));
    stage.step(1);
    try expect(stage.motions.isGone(&stage.world));

    var plain = try Stage.init(&.{.{ .on = .show }});
    defer plain.deinit();
    try plain.lay();
    try expect(!plain.motions.leaveAll(&plain.world));
}

test "ui.motions: a screen that is shown again half way out comes back from there, as the widget of that name" {
    var stage = try Stage.init(&.{ .{ .seconds = 0.5, .ease = .linear }, .{ .on = .hide, .seconds = 0.5, .ease = .linear } });
    defer stage.deinit();
    try stage.world.setName(stage.entity, "Card");
    try stage.lay();
    stage.step(30);
    try expect(stage.motions.leaveAll(&stage.world));
    stage.step(21);
    try expectApprox(@as(f32, 0.3), stage.shift(null).seen, 0.001);

    // Its file is read again, and the widget is another entity in it.
    var again = World.init(allocator);
    defer again.deinit();
    _ = try again.createEntity();
    const card = try again.createNamedEntity("Card");
    try again.setComponent(card, Motion, stage.own().*);
    stage.motions.comeBack(allocator, &stage.world, &again);
    std.mem.swap(World, &stage.world, &again);
    stage.entity = card;
    try expect(!stage.motions.is_leaving);
    try expectApprox(@as(f32, 0.3), stage.shift(null).seen, 0.001);
    stage.step(1);
    try stage.lay();
    try expectApprox(@as(f32, 0.3 + 1.0 / 30.0), stage.shift(null).seen, 0.001);
    stage.step(21);
    try expect(stage.shift(null).isRest());
}

test "ui.motions: when no more frames come nothing moves, nothing has a way to go, and the next time it comes anew" {
    var stage = try Stage.init(&.{ .{ .kind = .slide, .seconds = 1 }, .{ .on = .hover, .kind = .grow, .amount = 2, .seconds = 1 }, .{ .on = .hide, .seconds = 1 } });
    defer stage.deinit();
    try stage.lay();
    stage.point(true);
    stage.step(20);
    const halfway = stage.shift(null);
    try expect(halfway.by[1] != 0 and halfway.size != 1);
    try expect(stage.motions.lingers(stage.entity, stage.own()));
    stage.motions.forget();
    try expect(stage.motions.isEmpty() and !stage.motions.is_moving);
    try expect(!stage.motions.lingers(stage.entity, stage.own()));
    try expect(!stage.motions.leaveAll(&stage.world));

    try stage.lay();
    try expect(stage.motions.is_moving);
    try expect(stage.shift(null).by[1] != 0 and stage.shift(null).size == 1);
    stage.step(61);
    try expect(stage.shift(null).isRest());
}

test "ui.motions: a number runs from what it was to what it is, whole when both ends are" {
    var stage = try Stage.init(&.{.{ .on = .change, .kind = .count, .seconds = 0.5 }});
    defer stage.deinit();
    try stage.lay();
    try expectEqual(null, stage.says(100));
    stage.step(1);
    try stage.lay();
    try expectEqual(@as(?f64, 100), stage.says(300));
    try expect(stage.motions.is_counting);
    var before: f64 = 100;
    for (0..29) |_| {
        try expect(stage.motions.step(&stage.world));
        try stage.lay();
        const now = stage.says(300).?;
        try expectEqual(@round(now), now);
        try expect(now >= before and now <= 300);
        before = now;
    }
    try expect(before > 290);
    // One more, for the words as they are written at rest.
    try expect(stage.motions.step(&stage.world));
    try stage.lay();
    try expectEqual(null, stage.says(300));
    try expect(!stage.motions.is_counting and !stage.motions.step(&stage.world));

    // What is measured runs too, and not in whole steps.
    const counter = motions_mod.Counter{ .motions = &stage.motions, .track = stage.motions.trackOf(.{ .entity = stage.entity }).?, .motion = stage.own() };
    try expectEqual(null, counter.running("bar", 3));
    try expectEqual(@as(?f64, 3), counter.running("bar", 2));
    stage.step(3);
    const half_way = counter.running("bar", 2).?;
    try expect(half_way > 2 and half_way < 3);
    stage.step(60);

    // From where it is when it is another again before it got there.
    try expectEqual(@as(?f64, 300), stage.says(200));
    stage.step(5);
    const on_the_way = stage.says(200).?;
    try expect(on_the_way < 300 and on_the_way > 200);
    try expectEqual(@as(?f64, on_the_way), stage.says(1000));

    // A box may swing past where it stops; a number never says more than there is.
    var swings = try Stage.init(&.{.{ .on = .change, .kind = .count, .seconds = 0.5, .ease = .back }});
    defer swings.deinit();
    try swings.lay();
    try expectEqual(null, swings.says(0));
    _ = swings.says(100);
    for (0..29) |_| {
        swings.step(1);
        try expect(swings.says(100).? <= 100);
    }
}

test "ui.motions: a number that comes into sight counts from what it says, and one that only rises falls at once" {
    var stage = try Stage.init(&.{ .{ .on = .show, .kind = .count, .amount = 50, .seconds = 1 }, .{ .on = .rise, .kind = .count, .seconds = 1 } });
    defer stage.deinit();
    stage.motions.begin();
    _ = try stage.motions.meet(allocator, .{ .key = .{ .entity = stage.entity } }, stage.own(), &stage.facts);
    try expectEqual(@as(?f64, 50), stage.says(99.5));
    stage.motions.finish();
    stage.step(7);
    const part = stage.says(99.5).?;
    try expect(part > 50 and part < 99.5);
    try expectApprox(@as(f64, 0), part * 10 - @round(part * 10), 1e-6);
    stage.step(60);
    try expectEqual(null, stage.says(99.5));
    try expectEqual(null, stage.says(20));
    try expectEqual(@as(?f64, 20), stage.says(40));
}

test "ui.motions: rows that are new come in, the ones that are scrolled to are there, and a kept row goes on" {
    var stage = try Stage.init(&.{.{ .seconds = 0.5 }});
    defer stage.deinit();
    const list = try stage.world.createEntity();
    const lay = struct {
        fn call(on: *Stage, of: u32, next: u32, laid: []const u32, kept: []const u32) !void {
            const motions = &on.motions;
            motions.begin();
            try motions.meetList(allocator, of, next);
            for (laid) |row| {
                _ = try motions.meet(allocator, .{ .key = .{ .entity = on.entity, .row = row }, .list = of, .comes = motions.isNewRow(of, row) }, on.own(), &on.facts);
                try motions.meetRow(allocator, of, row, true);
            }
            for (kept) |row| try motions.meetRow(allocator, of, row, false);
            motions.finish();
        }
    }.call;
    const seen = struct {
        fn call(on: *Stage, row: u32) f32 {
            return on.motions.shiftOf(on.motions.trackOf(.{ .entity = on.entity, .row = row }).?, on.own(), null).seen;
        }
    }.call;
    // The list comes up: every row in sight comes in.
    try lay(&stage, list, 10, &.{ 1, 2 }, &.{});
    try expectEqual(@as(f32, 0), seen(&stage, 1));
    stage.step(10);
    // A row that is kept as it was goes on where it is; one that is scrolled to is there.
    const before = seen(&stage, 2);
    try lay(&stage, list, 10, &.{3}, &.{2});
    try expect(before > 0 and before < 1);
    try expectEqual(before, seen(&stage, 2));
    try expectEqual(@as(f32, 1), seen(&stage, 3));
    try expectEqual(null, stage.motions.trackOf(.{ .entity = stage.entity, .row = 1 }));
    // What is new in the table comes in.
    stage.step(1);
    try lay(&stage, list, 11, &.{10}, &.{ 2, 3 });
    try expectEqual(@as(f32, 0), seen(&stage, 10));

    // A row nobody knows anything of is laid out again, and one with a number that runs.
    try expectEqual(@as(u32, 0), stage.motions.rowStamp(list, 10));
    try expect(stage.motions.rowStamp(list, 1) != 0);
}

test "ui.motions: whoever wants things still sees them come and go, and nothing else move" {
    var stage = try Stage.init(&.{ .{ .seconds = 0.5 }, .{ .kind = .slide, .seconds = 0.5 }, .{ .on = .always, .kind = .pulse }, .{ .on = .hide, .kind = .slide } });
    defer stage.deinit();
    stage.motions.is_calm = true;
    try stage.lay();
    stage.step(10);
    const shift = stage.shift(null);
    try expect(shift.seen > 0 and shift.seen < 1);
    try expect(shift.size == 1 and shift.by[1] == 0);
    // Nobody waits for a slide that is not seen.
    try expect(!stage.motions.lingers(stage.entity, stage.own()));
}

test "ui.motions: a script plays what waits for it" {
    var stage = try Stage.init(&.{ .{ .on = .call, .kind = .shake, .seconds = 0.5 }, .{ .on = .show, .kind = .slide } });
    defer stage.deinit();
    try stage.lay();
    stage.step(60);
    try expect(stage.motions.play(&stage.world, stage.entity));
    stage.step(2);
    try expect(stage.shift(null).by[0] != 0 and stage.shift(null).by[1] == 0);
    try expect(!stage.motions.play(&stage.world, stage.entity + 1));

    // What it waits for is not so, and a script is told that nothing came of it.
    stage.step(60);
    stage.facts[0].is_on = false;
    try stage.lay();
    try expect(!stage.motions.play(&stage.world, stage.entity));
    stage.step(2);
    try expect(stage.shift(null).isRest());
}

test "ui.motions: no number in a file makes a widget be nowhere" {
    const wild = [_]f32{ std.math.nan(f32), std.math.inf(f32), -std.math.inf(f32), -5, 0, 1e30 };
    for (wild) |number| {
        var stage = try Stage.init(&.{ .{ .seconds = number, .delay = 0 }, .{ .kind = .slide, .seconds = 0.1, .delay = number, .each = 0 }, .{ .on = .always, .kind = .pulse, .seconds = number } });
        defer stage.deinit();
        try stage.lay();
        for (0..200) |_| {
            stage.step(1);
            const shift = stage.shift(null);
            try expect(std.math.isFinite(shift.seen) and std.math.isFinite(shift.size) and std.math.isFinite(shift.by[1]));
            try expect(shift.seen >= 0 and shift.seen <= 1);
        }
    }
    for (std.enums.values(@TypeOf((Move{}).ease))) |ease| {
        try expectApprox(@as(f32, 0), motions_mod.eased(ease, 0), 1e-5);
        try expectApprox(@as(f32, 1), motions_mod.eased(ease, 1), 1e-5);
        try expectApprox(@as(f32, 1), motions_mod.eased(ease, 7), 1e-5);
    }
}
