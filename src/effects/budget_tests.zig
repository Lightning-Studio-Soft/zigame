//! What effects may cost: nothing is taken from what fits, the unimportant
//! gives way first, and the guess follows the graphics card.
const std = @import("std");
const budget = @import("budget.zig");

const testing = std.testing;
const Load = budget.Load;
const Rates = budget.Rates;
const Wish = budget.Wish;

fn costOf(wishes: []const Wish, rates: *const Rates) f32 {
    var sum: f32 = 0;
    for (wishes) |*one| {
        if (one.share == 0) continue;
        const larger = budget.largerFor(one.share);
        const left: Load = .{ .pixels = one.load.pixels * one.share * larger * larger, .particles = one.load.particles * one.share };
        sum += rates.of(&left);
    }
    return sum;
}

test "effects: what fits the budget is drawn whole, and what is far away with fewer particles" {
    const rates: Rates = .{};
    var wishes = [_]Wish{ .{ .load = .{ .pixels = 1e6, .particles = 400 } }, .{ .load = .{ .pixels = 2e4, .particles = 400 }, .high = 0.075 }, .{ .load = .{ .pixels = 1e3, .particles = 400 }, .high = 0.001 } };
    try testing.expectEqual(@as(f32, 1), budget.plan(&wishes, &rates, 4e6, 1));
    try testing.expectEqual(@as(f32, 1), wishes[0].share);
    try testing.expectApproxEqAbs(@as(f32, 0.5), wishes[1].share, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.25), wishes[2].share, 1e-4);
    // A flash is one particle: it is drawn or it is not.
    try testing.expectEqual(@as(f32, 1), budget.shareOf(0.25, 1));
    try testing.expectEqual(@as(f32, 0.5), budget.shareOf(0.25, 16));
    try testing.expectEqual(@as(f32, 0.25), budget.shareOf(0.25, 400));
    try testing.expectEqual(@as(f32, 0), budget.shareOf(0, 1));
}

test "effects: too much for the budget is thinned until it fits, the unimportant first" {
    const rates: Rates = .{};
    var wishes: [30]Wish = undefined;
    for (&wishes, 0..) |*one, index| one.* = .{ .load = .{ .pixels = 3.5e6, .particles = 300 }, .importance = switch (index % 3) {
        0 => .low,
        1 => .normal,
        else => .high,
    } };
    try testing.expect(costOf(&wishes, &rates) > 10e6);
    const level = budget.plan(&wishes, &rates, 4e6, 1);
    try testing.expect(level < 0.6 and level > 0.05);
    const cost = costOf(&wishes, &rates);
    try testing.expect(cost <= 4e6 and cost > 3.6e6);
    try testing.expect(wishes[0].share < wishes[1].share and wishes[1].share < wishes[2].share);
    for (&wishes) |*one| try testing.expect(one.share >= budget.least_share);
    // It comes back slowly: never more than it is told.
    try testing.expectEqual(@as(f32, 0.02), budget.plan(&wishes, &rates, 1e12, 0.02));
}

test "effects: when the least of everything is too much, the small and unimportant are left out" {
    const rates: Rates = .{};
    var wishes: [40]Wish = undefined;
    for (&wishes, 0..) |*one, index| one.* = .{
        .load = .{ .pixels = 40e6, .particles = 300 },
        .high = if (index < 20) 1 else 0.2,
        .importance = if (index == 39) .high else .normal,
    };
    _ = budget.plan(&wishes, &rates, 4e6, 1);
    try testing.expect(costOf(&wishes, &rates) <= 4e6);
    var small: usize = 0;
    var large: usize = 0;
    for (wishes[0..20]) |*one| large += @intFromBool(one.share > 0);
    for (wishes[20..39]) |*one| small += @intFromBool(one.share > 0);
    try testing.expectEqual(@as(usize, 0), small);
    try testing.expect(large > 2 and large < 20);
    // An important one is seen even when it is small, and nothing of the rest.
    try testing.expect(wishes[39].share > 0);
}

/// What `load` takes on `card`, each kind of work by itself.
fn tookOn(card: *const Rates, load: *const Load) budget.Took {
    var drawn = card.*;
    drawn.particles.now = 0;
    drawn.air.now = 0;
    var run = card.*;
    run.drawing.now = 0;
    run.air.now = 0;
    return .{ .drawing = drawn.of(load), .particles = run.of(load), .air = card.of(&.{ .cells = load.cells, .lit = load.lit }) };
}

test "effects: the guess of what drawing takes follows the graphics card" {
    // A card four times as slow at filling and twice as fast at computing.
    const card: Rates = .{ .drawing = .{ .now = 4 }, .particles = .{ .now = 0.5 }, .air = .{ .now = 0.5 } };
    var rates: Rates = .{};
    const load: Load = .{ .pixels = 20e6, .particles = 30_000, .places = 40_000, .emitters = 30, .cells = 600_000, .lit = 300_000, .looks = 100_000 };
    try testing.expect(@abs(rates.of(&load) / card.of(&load) - 1) > 0.3);
    const took = tookOn(&card, &load);
    try testing.expectApproxEqRel(card.of(&load), took.total(), 1e-4);
    // Three pictures are enough.
    for (0..3) |_| rates.learn(&load, &took);
    try testing.expectApproxEqRel(card.of(&load), rates.of(&load), 0.01);
    // A picture with next to nothing in it teaches nothing, nor does one
    // nobody timed.
    const before = rates;
    rates.learn(&.{ .pixels = 1000, .particles = 10 }, &.{ .drawing = 90_000, .particles = 60_000 });
    rates.learn(&load, &.{});
    try testing.expectEqual(before, rates);
}

test "effects: one speed of the card explains what very different pictures took on it" {
    // A Radeon 8060S that saves power, at 1920 x 1080: the mean of up to 87
    // pictures a row, in milliseconds.
    const Row = struct { name: []const u8, load: Load, took: [3]f32 };
    const rows = [_]Row{
        .{ .name = "one column of smoke, not live", .load = .{ .pixels = 1.602e6, .particles = 25, .places = 64, .emitters = 116 }, .took = .{ 0.293, 0.140, 0 } },
        .{ .name = "a live fire, a step a picture", .load = .{ .pixels = 3.633e6, .particles = 63, .places = 151, .emitters = 117, .cells = 345_600, .lit = 345_600, .looks = 110_428 }, .took = .{ 0.771, 0.109, 1.775 } },
        .{ .name = "a live fire that catches up", .load = .{ .pixels = 2.719e6, .particles = 66, .places = 192, .emitters = 118, .cells = 3 * 345_600, .lit = 345_600 }, .took = .{ 0.386, 0.112, 4.287 } },
        .{ .name = "two live fires beside two that are not", .load = .{ .pixels = 3.066e6, .particles = 179, .places = 485, .emitters = 123, .cells = 2 * 345_600, .lit = 586_473, .looks = 122_167 }, .took = .{ 0.676, 0.201, 3.444 } },
        .{ .name = "a swarm of sparks", .load = .{ .pixels = 2.228e6, .particles = 104_781, .places = 111_680, .emitters = 116 }, .took = .{ 1.984, 0.984, 0 } },
        .{ .name = "a swarm that starts another", .load = .{ .pixels = 2.397e6, .particles = 109_589, .places = 241_003, .emitters = 117 }, .took = .{ 2.061, 1.512, 0 } },
        .{ .name = "a hundred effects", .load = .{ .pixels = 8.918e6, .particles = 8524, .places = 26_699, .emitters = 379, .cells = 345_600, .lit = 345_600 }, .took = .{ 1.719, 0.594, 1.810 } },
        .{ .name = "a hundred clouds and flames", .load = .{ .pixels = 25.371e6, .particles = 1629, .places = 12_800, .emitters = 315 }, .took = .{ 4.786, 0.381, 0 } },
    };
    const card: Rates = .{ .drawing = .{ .now = 1.7 }, .particles = .{ .now = 1.7 }, .air = .{ .now = 1.7 } };
    for (&rows) |*row| {
        const reckoned = card.of(&row.load) / 1e6;
        const took = row.took[0] + row.took[1] + row.took[2];
        errdefer std.debug.print("{s}: {d:.2} ms reckoned, {d:.2} ms taken\n", .{ row.name, reckoned, took });
        try testing.expectApproxEqRel(took, reckoned, 0.12);
        // So what one of them teaches holds for all the others.
        var rates: Rates = .{};
        for (0..3) |_| rates.learn(&row.load, &.{ .drawing = 1e6 * row.took[0], .particles = 1e6 * row.took[1], .air = 1e6 * row.took[2] });
        inline for (.{ "drawing", "particles", "air" }, 0..) |kind, index| if (row.took[index] > 0) {
            const pace = @field(rates, kind).now;
            errdefer std.debug.print("{s}: {s} is {d:.2} times a middling card's\n", .{ row.name, kind, pace });
            try testing.expect(pace > 1.25 and pace < 2.5);
        };
    }
}

test "effects: a card nothing is known of is supposed to be a small one until its passes have been timed" {
    var rates: Rates = .{};
    const load: Load = .{ .pixels = 20e6, .particles = 10_000, .cells = 500_000 };
    const middling = rates.of(&load);
    rates.suppose(budget.small_card);
    try testing.expectApproxEqRel(budget.small_card * middling, rates.of(&load), 1e-3);
    // The first times decide, and nothing is supposed any more.
    rates.learn(&load, &tookOn(&.{}, &load));
    try testing.expectApproxEqRel(middling, rates.of(&load), 1e-3);
    rates.suppose(budget.small_card);
    try testing.expectApproxEqRel(middling, rates.of(&load), 1e-3);
    // A blast is the first air of a game that has drawn effects for a while:
    // the card is held to be as fast for it as for all the others.
    rates = .{};
    const sparks: Load = .{ .pixels = 20e6, .particles = 10_000 };
    rates.suppose(budget.unknown_card);
    for (0..5) |_| rates.learn(&sparks, &tookOn(&.{ .drawing = .{ .now = 1.3 } }, &sparks));
    rates.suppose(budget.unknown_card);
    try testing.expectApproxEqRel(@as(f32, 1.3), rates.air.now, 1e-3);
}

test "effects: what another program does on the graphics card is not taken for the effects' own" {
    var rates: Rates = .{};
    const load: Load = .{ .pixels = 20e6 };
    const own = rates.of(&load);
    // One picture in four takes five times as long.
    for (0..90) |number| {
        rates.learn(&load, &.{ .drawing = if (number % 4 == 1) 5 * own else own });
        errdefer std.debug.print("after {d} times it is held to take {d} times as long\n", .{ number + 1, rates.of(&load) / own });
        try testing.expectApproxEqRel(own, rates.of(&load), 0.01);
    }
    // A card that really is slower from now on is followed, and so is one that
    // is as fast again.
    for ([_]f32{ 1.8, 9, 1 }) |slow| {
        for (0..6) |_| rates.learn(&load, &.{ .drawing = slow * own });
        try testing.expectApproxEqRel(slow * own, rates.of(&load), 0.01);
        for (0..2) |_| rates.learn(&load, &.{ .drawing = slow * own });
    }
}

test "effects: what pictures take on average is what they are held to take, however they differ" {
    var rates: Rates = .{};
    const load: Load = .{ .pixels = 20e6 };
    const own = rates.of(&load);
    var random: std.Random.DefaultPrng = .init(7);
    var reckoned: f64 = 0;
    var taken: f64 = 0;
    for (0..400) |number| {
        const took = own * (0.8 + 0.4 * random.random().float(f32));
        rates.learn(&load, &.{ .drawing = took });
        if (number < budget.Pace.kept) continue;
        reckoned += rates.of(&load);
        taken += took;
    }
    // A guess that leans to the shorter ones lets every picture take too long.
    try testing.expectApproxEqRel(taken, reckoned, 0.02);
    // Two cameras take turns, and the second sees next to nothing for a wall.
    var least: f32 = std.math.inf(f32);
    var most: f32 = 0;
    for (0..60) |number| {
        rates.learn(&load, &.{ .drawing = if (number % 2 == 0) own else 0.1 * own });
        if (number < budget.Pace.kept) continue;
        least = @min(least, rates.of(&load));
        most = @max(most, rates.of(&load));
    }
    try testing.expectApproxEqRel(0.55 * own, least, 0.01);
    try testing.expectApproxEqRel(0.55 * own, most, 0.01);
}

test "effects: what was hidden for a while is not taken to cost next to nothing from then on" {
    var rates: Rates = .{};
    const load: Load = .{ .pixels = 20e6 };
    const own = rates.of(&load);
    // Behind a wall nothing of it is drawn, and the graphics card is done at once.
    for (0..60) |_| rates.learn(&load, &.{ .drawing = 0.1 * own });
    try testing.expectApproxEqRel(0.1 * own, rates.of(&load), 0.01);
    // It comes out from behind it: all of that is known after six more.
    for (0..6) |_| rates.learn(&load, &.{ .drawing = own });
    try testing.expectApproxEqRel(own, rates.of(&load), 0.01);
}

test "effects: slow first pictures leave no effect out, and slow seconds none for good" {
    const card: Rates = .{};
    // A cloud, and what the passes take of a picture without a particle in it.
    const cloud: Load = .{ .pixels = 40e6, .particles = 400, .places = 512, .emitters = 1 };
    const base: Load = .{ .pixels = 0.6e6, .emitters = 115 };
    for ([_]usize{ 2, 100 }) |slow_pictures| {
        var rates: Rates = .{};
        var wishes = [_]Wish{.{ .load = cloud }};
        var least: f32 = 1;
        var level: f32 = 1;
        var pictures: usize = 0;
        while (pictures < slow_pictures or level < 1) : (pictures += 1) {
            if (pictures == slow_pictures + 12) return error.LeftOut;
            var work = wishes[0].drawn();
            work.add(&base);
            var took = tookOn(&card, &work);
            if (pictures < slow_pictures) inline for (@typeInfo(budget.Took).@"struct".field_names) |name| {
                @field(took, name) *= 40;
            };
            rates.learn(&work, &took);
            level = budget.plan(&wishes, &rates, 6e6, 1);
            least = @min(least, level);
        }
        if (slow_pictures == 2) try testing.expectEqual(@as(f32, 1), least) else try testing.expect(least < 0.5);
    }
}

test "effects: what boxes of air take is what their steps and the looks through them do, one step in two pictures when they are many" {
    const card: Rates = .{ .drawing = .{ .now = 2 }, .air = .{ .now = 3 } };
    var seats = card.seats(4e6);
    seats.before_turns = 500_000;
    try testing.expectEqual(@as(f32, 0), seats.cost());
    seats = seats.with(300_000, 1000);
    try testing.expectApproxEqRel(card.of(&.{ .cells = 300_000, .lit = 300_000, .looks = 1000 }), seats.cost(), 1e-4);
    seats = seats.with(150_000, 500);
    try testing.expect(!seats.crowded());
    try testing.expectApproxEqRel(card.of(&.{ .cells = 450_000, .lit = 450_000, .looks = 1500 }), seats.cost(), 1e-4);
    // One more, and all but the nearest take turns: fewer steps than before,
    // and twice as many where a picture is two steps long. All are lit.
    seats = seats.with(100_000, 0);
    try testing.expect(seats.crowded());
    try testing.expectApproxEqRel(card.of(&.{ .cells = 425_000, .lit = 550_000, .looks = 1500 }), seats.cost(), 1e-4);
    seats.steps = 2;
    try testing.expectApproxEqRel(card.of(&.{ .cells = 850_000, .lit = 550_000, .looks = 1500 }), seats.cost(), 1e-4);
    // One that has to catch up does not wait for its turn.
    try testing.expectEqual(@as(f32, 100_000), seats.stepped(100_000, true));
    try testing.expectEqual(@as(f32, 200_000), seats.stepped(100_000, false));
    // No limit is no limit.
    const free: budget.Seats = .{};
    try testing.expect(free.with(1 << 21, 1e6).fit(true));
}

test "effects: boxes of air there is no room for all at once have it when they take turns" {
    const card: Rates = .{};
    const box = 100_000;
    var seats = card.seats(card.of(&.{ .cells = 3.3 * box, .lit = 5 * box }));
    seats.at_once = budget.Seats.new_until * seats.room;
    // The nearest in every picture, three others in every second one.
    for (0..4) |number| {
        seats = seats.with(box, 0);
        errdefer std.debug.print("{d} boxes take {d} of {d}\n", .{ number + 1, seats.cost(), seats.room });
        try testing.expect(seats.fit(true));
        try testing.expectEqual(number == 3, seats.crowded());
    }
    // One more would do, had it been there before.
    seats = seats.with(box, 0);
    try testing.expect(!seats.fit(true) and seats.fit(false));
    try testing.expect(!seats.with(box, 0).fit(false));
}

/// A card that takes `slow` times as long for air as a middling one, with one
/// box that wants to be live: how often it was run in each hundred of
/// `pictures`, and whether it is live at the end of them.
const Seat = struct {
    rates: Rates = .{},
    retry: budget.Retry = .{},
    live: bool = false,

    const box: Load = .{ .cells = 345_600 };
    const may_take = 2.5e6;

    /// One picture; true when its air took a step.
    fn picture(self: *Seat, slow: f32) bool {
        const fits = if (self.live) self.rates.of(&box) <= may_take else !self.retry.closed and self.rates.of(&box) <= 0.9 * may_take;
        const runs = fits or self.retry.going();
        self.retry.next(.{ .runs = runs, .refused = !fits, .lost = self.live and !fits }, &self.rates.air);
        self.live = fits;
        if (runs) self.rates.learn(&box, &.{ .air = slow * (Rates{}).of(&box) });
        return runs;
    }
};

test "effects: a second live fire at the edge of what there is room for does not come and go all the time" {
    var rates: Rates = .{};
    var retry: budget.Retry = .{};
    const near: Load = .{ .cells = 100_000 };
    const both: Load = .{ .cells = 100_000 + 345_600 };
    // A card that is as fast as it needs to be for a second or two, and then a
    // little too slow for as long.
    const edge = Seat.may_take / (Rates{}).of(&both);
    var second = false;
    var went: [4]usize = @splat(0);
    for (&went) |*count| for (0..6000) |number| {
        const cost = rates.of(&both);
        const fits = if (second) cost <= Seat.may_take else !retry.closed and cost <= 0.9 * Seat.may_take;
        const lost = second and !fits;
        retry.next(.{ .runs = true, .refused = !fits, .lost = lost }, &rates.air);
        second = fits;
        count.* += @intFromBool(lost);
        const slow: f32 = if (number / 100 % 2 == 0) 0.8 * edge else 1.5 * edge;
        const work = if (fits) both else near;
        rates.learn(&work, &.{ .air = slow * (Rates{}).of(&work) });
    };
    errdefer std.debug.print("went {any} times in 6000 pictures each\n", .{went});
    try testing.expect(went[0] >= 2 and went[0] <= 9);
    try testing.expect(went[2] <= 2 and went[3] <= 2);
}

test "effects: a live fire sent away in a slow moment is tried again before long, and stays" {
    var seat: Seat = .{};
    // One slow picture is no reason to send it away.
    try testing.expect(seat.picture(28));
    for (0..20) |_| try testing.expect(seat.picture(1) and seat.live);
    var slow: usize = 0;
    while (seat.live) : (slow += 1) _ = seat.picture(28);
    try testing.expect(slow >= 3 and slow <= 8);
    var away: usize = 0;
    while (!seat.live or away == 0) : (away += 1) {
        if (away == 90) return error.GoneForGood;
        _ = seat.picture(1);
    }
    // Not at once: whatever held the card up may still go on.
    try testing.expect(away > 20);
    for (0..500) |_| {
        try testing.expect(seat.picture(1));
        try testing.expect(seat.live);
    }
}

test "effects: a try goes on while another camera sees no fire, and none begins while nobody looks at one" {
    var retry: budget.Retry = .{};
    var air: budget.Pace = .{};
    retry.next(.{ .refused = true, .lost = true }, &air);
    // Two cameras take turns, and only the first has the fire before it.
    var ran: usize = 0;
    for (0..400) |picture| {
        const looks = picture % 2 == 0;
        const going = retry.going();
        ran += @intFromBool(looks and going);
        retry.next(if (looks) .{ .runs = going, .refused = true } else .{}, &air);
    }
    errdefer std.debug.print("the air ran in {d} of 200 pictures\n", .{ran});
    try testing.expect(ran >= 15);
    // Then the player goes somewhere else for two minutes.
    retry = .{};
    retry.next(.{ .refused = true, .lost = true }, &air);
    for (0..7200) |_| {
        retry.next(.{}, &air);
        try testing.expect(!retry.going());
    }
    // Back at the fire, it is tried within a second or so.
    const pictures = for (0..7200) |picture| {
        if (retry.going()) break picture;
        retry.next(.{ .refused = true }, &air);
    } else return error.NeverTried;
    try testing.expect(pictures <= 60);
}

test "effects: a card too small for a live fire is asked less and less often" {
    var seat: Seat = .{};
    for (0..8) |_| _ = seat.picture(20);
    try testing.expect(!seat.live);
    var ran: [5]usize = @splat(0);
    for (&ran) |*count| for (0..4000) |_| {
        count.* += @intFromBool(seat.picture(20));
        try testing.expect(!seat.live);
    };
    errdefer std.debug.print("of each 4000 pictures {any} ran the air\n", .{ran});
    try testing.expect(ran[0] < 60);
    for (ran[2..]) |count| try testing.expect(count <= 8);
    // It gets another graphics card, or whatever kept it busy is over.
    var pictures: usize = 0;
    while (!seat.live) : (pictures += 1) {
        if (pictures > 7300) return error.GoneForGood;
        _ = seat.picture(1);
    }
    // A fire that stayed for a good while is not made to wait as long again.
    for (0..8000) |_| _ = seat.picture(1);
    while (seat.live) _ = seat.picture(28);
    var away: usize = 0;
    while (!seat.live or away == 0) : (away += 1) {
        if (away == 90) return error.WaitedTooLong;
        _ = seat.picture(1);
    }
}

test "effects: what a box of air takes takes nothing from the particles of the others" {
    const rates: Rates = .{};
    var wishes = [_]Wish{ .{ .air = .{ .cells = 2e6, .lit = 2e6, .looks = 3e5 } }, .{ .load = .{ .pixels = 1e6, .particles = 400 } } };
    try testing.expectEqual(@as(f32, 1), budget.plan(&wishes, &rates, 4e6, 1));
    try testing.expectEqual(@as(f32, 1), wishes[1].share);
    try testing.expect(wishes[0].seen());
    try testing.expectEqual(@as(f32, 2e6), wishes[0].drawn().cells);
}

test "effects: one whose particles are all left out takes what its box of air does, and no more" {
    const rates: budget.Rates = .{};
    const box: budget.Load = .{ .cells = 200_000, .lit = 200_000, .looks = 50_000 };
    const one: budget.Wish = .{ .load = .{ .pixels = 1e6, .particles = 500, .places = 640, .emitters = 3 }, .air = box, .share = 0 };
    try testing.expectEqual(box, one.drawn());
    try testing.expectEqual(rates.of(&box), one.cost(&rates));
}

test "effects: the time of a pass is counted by its name" {
    var took: budget.Took = .{};
    try testing.expect(took.count("effects", 1));
    try testing.expect(took.count("effects half", 2));
    try testing.expect(took.count("effects bend", 4));
    try testing.expect(took.count("effects simulation", 10));
    try testing.expect(took.count("effects sort", 20));
    try testing.expect(took.count("effects light", 40));
    try testing.expect(took.count("effects fluid", 100));
    try testing.expect(took.count("effects air light", 200));
    try testing.expect(took.count("effects fluid empty", 400));
    try testing.expect(!took.count("main", 1000));
    try testing.expectEqual(budget.Took{ .drawing = 7, .particles = 70, .air = 700 }, took);
}

test "effects: the dearest effects are named with what they took" {
    var costs: budget.Costs = .{ .budget_ms = 4 };
    costs.count("smoke", 0.2);
    costs.count("bonfire", 1.5);
    costs.count("smoke", 0.25);
    for ([_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h" }, 0..) |name, index| costs.count(name, 0.01 * @as(f32, @floatFromInt(index + 1)));
    costs.settle();
    try testing.expectEqual(@as(u8, budget.most_rows), costs.len);
    try testing.expectEqualStrings("bonfire", costs.rows[0].slice());
    try testing.expectEqualStrings("smoke", costs.rows[1].slice());
    try testing.expectEqual(@as(u32, 2), costs.rows[1].count);
    try testing.expectEqualStrings("h", costs.rows[2].slice());
    costs.len = 2;
    costs.level = 0.62;
    costs.left_out = 3;
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try costs.write(&writer);
    try testing.expectEqualStrings("effects 2.31 ms of 4.0: bonfire 1.50, smoke x2 0.45; drawn at 62 % to stay within it; 3 left out", writer.buffered());

    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    var json: std.json.Stringify = .{ .writer = &text.writer };
    try json.beginObject();
    try costs.writeField(&json);
    try json.endObject();
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text.written(), .{});
    defer parsed.deinit();
    const field = parsed.value.object.get("effects").?.object;
    try testing.expectEqual(@as(i64, 3), field.get("left_out").?.integer);
    try testing.expectEqual(@as(usize, 2), field.get("by_name").?.array.items.len);
    try testing.expectEqualStrings("bonfire", field.get("by_name").?.array.items[0].object.get("name").?.string);
}

test "effects: a picture without one says null, not a row of zeros" {
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    var json: std.json.Stringify = .{ .writer = &text.writer };
    try json.beginObject();
    try (budget.Costs{}).writeField(&json);
    try json.endObject();
    try testing.expectEqualStrings("{\"effects\":null}", text.written());
}
