//! The transcript's scroll as numbers (`transcript_scroll.zig`): the place kept
//! while rows change height, the hand on the thumb, the states and what moves
//! between them, and a property test over random sequences of all of it. The
//! same through real dvui passes: `chat_scroll_hand_tests.zig`.
const std = @import("std");
const transcript_scroll = @import("transcript_scroll.zig");
const transcript_window = @import("transcript_window.zig");
const chat_motion = @import("chat_motion.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

const gap: f32 = 8;

const Rows = struct {
    pub fn canSkip(_: Rows, _: usize) bool {
        return true;
    }
};

/// A transcript of numbers: rows of given heights, a view over them, and the
/// owner placing it pass by pass.
const Sim = struct {
    heights: transcript_window.Heights = .{},
    scroll: transcript_scroll.Scroll = .{},
    motion: chat_motion.Motion = .{ .arrived = true },
    following: bool = true,
    hold_until: f64 = 0,
    viewport: f32 = 400,
    width: f32 = 300,
    reduced: bool = false,
    /// What dvui holds between passes: the offset, and the bar's.
    offset: f32 = 0,
    bar: f32 = 0,
    held: bool = false,
    /// What is about to leave at the bottom.
    returning: f32 = 0,
    /// Rows that arrive on the next pass, all at once, each a guess of 40.
    arriving: usize = 0,

    fn init(count: usize, height: f32) !Sim {
        var self: Sim = .{};
        for (0..count) |_| try self.add(height);
        for (0..60) |_| self.pass();
        return self;
    }

    fn deinit(self: *Sim) void {
        self.heights.deinit(allocator);
    }

    fn add(self: *Sim, height: f32) !void {
        const index = self.heights.slice().len;
        try expect(self.heights.sync(allocator, index + 1, self.width, 1));
        self.set(index, height);
    }

    /// Row `index` is measured, `height` tall.
    fn set(self: *Sim, index: usize, height: f32) void {
        self.heights.drew(index, true, 0);
        self.heights.drew(index, false, 0);
        self.heights.note(index, height);
    }

    /// A command answers: rows `tall` high that come at once, not measured on
    /// their first pass, and a pane that follows. Returns the first of them.
    fn answer(self: *Sim, tall: []const f32) !usize {
        const first = self.heights.slice().len;
        try expect(self.heights.sync(allocator, first + tall.len, self.width, 1));
        self.following = true;
        self.scroll.readFrom(first, first + tall.len);
        self.pass();
        for (tall, first..) |height, index| self.set(index, height);
        return first;
    }

    fn content(self: *const Sim) f32 {
        var total: f32 = 0;
        for (self.heights.slice()) |height| total += height + gap;
        return total;
    }

    fn max(self: *const Sim) f32 {
        return @max(0, self.content() - self.viewport);
    }

    /// One frame of one pass.
    fn pass(self: *Sim) void {
        _ = self.motion.tick(self.motion.now + 1.0 / 60.0);
        self.motion.scroll.viewport = self.viewport;
        const had = self.heights.slice().len;
        _ = self.heights.sync(allocator, had + self.arriving, self.width, 1);
        for (had..had + self.arriving) |index| self.heights.guess(index, 40);
        self.arriving = 0;
        _ = self.heights.lay(0, gap, Rows{});
        const input: transcript_scroll.Input = .{
            .offset = self.offset,
            .max = self.max(),
            .viewport = self.viewport,
            .heights = &self.heights,
            .gap = gap,
            .returning = self.returning,
            .reduced = self.reduced,
        };
        self.offset = self.scroll.place(input, Rows{}, &self.motion, &self.following, &self.hold_until, self.bar, self.held);
        self.scroll.showBar(input, self.following, self.motion.dt());
        self.bar = self.scroll.bar_wrote;
    }

    /// Where row `index` is on screen.
    fn screenTop(self: *const Sim, index: usize) f32 {
        return self.heights.tops.items[index] - self.offset;
    }

    /// The first row in view that a person can read.
    fn firstInView(self: *const Sim) usize {
        return self.heights.rowAt(self.scroll.at + transcript_scroll.sliver, 0, Rows{}).?;
    }

    /// The pointer on the thumb at `fraction` of the track.
    fn drag(self: *Sim, fraction: f32) void {
        self.held = true;
        self.bar = fraction * (self.scroll.bar.height - self.scroll.bar.viewport);
        self.pass();
    }
};

test "a row that changes above the view moves the offset and not what is read" {
    var sim = try Sim.init(60, 40);
    defer sim.deinit();
    // Up a good way: held, in the middle of a row.
    sim.offset -= 1015;
    sim.pass();
    try expect(!sim.following);
    const row = sim.firstInView();
    const at = sim.screenTop(row);
    try expect(at < 0);
    for ([_]f32{ 200, 12, 40, 0.5, 90 }) |height| {
        sim.set(3, height);
        for (0..3) |_| {
            sim.pass();
            try expectApprox(at, sim.screenTop(row), 0.6);
        }
    }
    // Rows below come and change: nothing.
    const offset = sim.offset;
    for (0..20) |_| {
        try sim.add(70);
        sim.pass();
        try expectEqual(offset, sim.offset);
    }
}

test "the row at the top of the view: grown, its top stays; shrunk, what is under it stays; there and back, nothing moved" {
    var sim = try Sim.init(60, 100);
    defer sim.deinit();
    sim.offset -= 1000;
    sim.pass();
    sim.offset -= 60 - @mod(sim.offset, 108);
    sim.pass();
    const row = sim.firstInView();
    const top = sim.screenTop(row);
    const under = sim.screenTop(row + 1);
    try expect(top < 0);
    // Words stream into it: what is read of it stays.
    sim.set(row, 260);
    sim.pass();
    try expectApprox(top, sim.screenTop(row), 0.6);
    sim.set(row, 100);
    sim.pass();
    try expectApprox(top, sim.screenTop(row), 0.6);
    // It folds to its summary line: what is under it stays.
    sim.set(row, 24);
    sim.pass();
    try expectApprox(under, sim.screenTop(row + 1), 0.6);
    sim.set(row, 100);
    sim.pass();
    try expectApprox(top, sim.screenTop(row), 0.6);
}

test "a row that folded and opens again later opens downward: what is read above it stays" {
    var sim = try Sim.init(60, 100);
    defer sim.deinit();
    sim.offset = 1000;
    sim.pass();
    const row = sim.firstInView();
    sim.set(row, 20);
    for (0..20) |_| sim.pass();
    const above = sim.firstInView();
    try expect(above < row);
    const top = sim.screenTop(above);
    sim.set(row, 100);
    for (0..20) |_| {
        sim.pass();
        try expectApprox(top, sim.screenTop(above), 0.6);
    }
}

test "a guessed row above the view, measured, moves nothing; another width keeps the same share of the row above the view" {
    var sim = try Sim.init(40, 50);
    defer sim.deinit();
    sim.offset = 700;
    sim.pass();
    const row = sim.firstInView();
    const top = sim.screenTop(row);
    try expect(sim.heights.sync(allocator, 40, 200, 1));
    sim.width = 200;
    sim.pass();
    try expectApprox(top, sim.screenTop(row), 0.6);
    // Measured in the new column, every row twice as tall, one by one.
    for (0..40) |step| {
        sim.set((step * 7) % 40, 100);
        sim.pass();
        const share: f32 = if (sim.heights.sure(row)) 2 else 1;
        try expectApprox(top * share, sim.screenTop(row), 0.6);
    }
    try expect(!sim.following);
}

test "following: a new row is glided to, never past and never back; a hand that moves up stops it, down to the end starts it" {
    var sim = try Sim.init(30, 40);
    defer sim.deinit();
    try expectEqual(sim.max(), sim.offset);
    try sim.add(120);
    var last = sim.offset;
    var steps: usize = 0;
    while (sim.offset < sim.max()) : (steps += 1) {
        sim.pass();
        try expect(sim.offset >= last and sim.offset <= sim.max());
        last = sim.offset;
        try expect(steps < 60);
    }
    try expect(steps >= 4);
    for (0..20) |_| sim.pass();
    // A touchpad's first step up is a fraction of a pixel, and is kept.
    sim.offset -= 0.4;
    sim.pass();
    try expect(!sim.following);
    for (0..20) |_| {
        sim.offset -= 0.4;
        sim.pass();
    }
    try expectApprox(sim.max() - 8.4, sim.scroll.at, 0.01);
    try sim.add(40);
    const held_at = sim.offset;
    for (0..60) |_| sim.pass();
    try expectEqual(held_at, sim.offset);
    // Down, by more than there is.
    sim.offset += 200;
    sim.pass();
    try expect(sim.following);
    try expectEqual(sim.max(), sim.offset);
}

test "a step up of a pixel or two that ends there follows again after a moment" {
    var sim = try Sim.init(30, 40);
    defer sim.deinit();
    sim.offset -= 1;
    sim.pass();
    try expect(!sim.following);
    var passes: usize = 0;
    while (!sim.following) : (passes += 1) sim.pass();
    try expect(passes > 20 and passes < 40);
}

test "a hand on the thumb: the same pointer is the same place whatever arrives, and both ends of the track are the ends" {
    var sim = try Sim.init(100, 40);
    defer sim.deinit();
    sim.drag(1);
    const end = sim.offset;
    // Held at the end: what arrives does not move it.
    for (0..30) |step| {
        try sim.add(60);
        sim.drag(if (step % 2 == 0) 1 else 0.9999);
        try expectApprox(end, sim.offset, 1.0);
    }
    // Up and down again: monotone, and back at the end it had.
    var last = sim.offset;
    for (1..11) |step| {
        sim.drag(1 - @as(f32, @floatFromInt(step)) / 10);
        try expect(sim.offset < last);
        last = sim.offset;
        try sim.add(20);
    }
    try expectEqual(@as(f32, 0), sim.offset);
    for (1..11) |step| {
        sim.drag(@as(f32, @floatFromInt(step)) / 10);
        try expect(sim.offset > last);
        last = sim.offset;
    }
    try expectEqual(end, sim.offset);
    // Let go there: it goes on to the real end.
    try expect(sim.scroll.state(sim.following) == .dragging);
    sim.held = false;
    for (0..60) |_| {
        sim.pass();
        try expect(sim.offset >= last);
        last = sim.offset;
    }
    try expect(sim.scroll.state(sim.following) == .following);
    try expectEqual(sim.max(), sim.offset);
}

test "a thumb pressed and not moved holds a following transcript, and lets it go on" {
    var sim = try Sim.init(50, 40);
    defer sim.deinit();
    sim.held = true;
    sim.pass();
    const at = sim.offset;
    for (0..20) |_| {
        try sim.add(50);
        sim.pass();
        try expectEqual(at, sim.offset);
    }
    sim.held = false;
    for (0..60) |_| sim.pass();
    try expectEqual(sim.max(), sim.offset);
}

test "the thumb let go away from the end leaves the reader there" {
    var sim = try Sim.init(100, 40);
    defer sim.deinit();
    sim.drag(0.5);
    sim.held = false;
    sim.pass();
    try expect(sim.scroll.state(sim.following) == .held);
    const at = sim.offset;
    for (0..60) |_| {
        try sim.add(50);
        sim.pass();
        try expectEqual(at, sim.offset);
    }
}

test "the thumb of a following transcript stays at the end of its track and only gets shorter as rows arrive" {
    var sim = try Sim.init(40, 40);
    defer sim.deinit();
    var length = sim.viewport / sim.scroll.bar.height;
    for (0..200) |step| {
        if (step % 5 == 0) try sim.add(90);
        sim.pass();
        try expectEqual(@as(f32, 1), sim.scroll.bar.fraction);
        const now = sim.viewport / sim.scroll.bar.height;
        // Never longer, and no jump in length either.
        try expect(now <= length + 0.0001);
        try expect(length - now < 0.02);
        length = now;
    }
}

test "Home and End: the top, held; the end, followed" {
    var sim = try Sim.init(40, 40);
    defer sim.deinit();
    sim.scroll.asked = .top;
    sim.pass();
    try expectEqual(@as(f32, 0), sim.offset);
    try expect(!sim.following);
    sim.scroll.asked = .end;
    sim.pass();
    try expectEqual(sim.max(), sim.offset);
    try expect(sim.following);
}

test "a window that changes size keeps a transcript at its end there without a glide" {
    var sim = try Sim.init(40, 40);
    defer sim.deinit();
    for ([_]f32{ 300, 520, 200, 380 }) |height| {
        sim.viewport = height;
        sim.pass();
        try expectEqual(sim.max(), sim.offset);
    }
}

test "a reader the end came up under stays where that left them: the next rows arrive below" {
    var sim = try Sim.init(60, 40);
    defer sim.deinit();
    sim.offset -= 30;
    sim.pass();
    try expect(!sim.following);
    sim.viewport += 200;
    sim.pass();
    const offset = sim.offset;
    try expectEqual(sim.max(), offset);
    // Within the grace: not following yet, so nothing may move.
    for (0..10) |_| {
        try sim.add(40);
        sim.pass();
        try expectEqual(offset, sim.offset);
    }
}

test "a cleared chat starts over at its end" {
    var sim = try Sim.init(40, 40);
    defer sim.deinit();
    sim.offset = 300;
    sim.pass();
    try expect(sim.heights.sync(allocator, 0, sim.width, 1));
    sim.pass();
    try expectEqual(@as(f32, 0), sim.offset);
    for (0..40) |_| sim.pass();
    for (0..30) |_| try sim.add(40);
    for (0..60) |_| sim.pass();
    try expect(sim.following);
    try expectEqual(sim.max(), sim.offset);
    // Cleared with an answer on its way: no row of the next chat is stopped at for it.
    _ = try sim.answer(&.{900});
    try expect(sim.heights.sync(allocator, 0, sim.width, 1));
    sim.pass();
    for (0..60) |_| try sim.add(40);
    for (0..60) |_| sim.pass();
    try expectEqual(sim.max(), sim.offset);
}

test "an answer longer than the view is read from its first row: never past it, and what comes after moves nothing" {
    for ([_]bool{ false, true }) |reduced| for ([_]usize{ 0, 1, 20 }) |rows| {
        var sim = try Sim.init(rows, 50);
        defer sim.deinit();
        sim.reduced = reduced;
        // A result, and the checkpoint under it.
        const first = try sim.answer(&.{ 900, 60 });
        // The chat's first row has nothing over it: its view is the chat's top.
        const place: f32 = if (first == 0) 0 else gap;
        var before = sim.offset;
        for (0..30) |pass| {
            sim.pass();
            try expect(sim.offset >= before);
            try expect(sim.screenTop(first) >= place - 0.01);
            before = sim.offset;
            // The thumb leaves the end of its track with it, not after it.
            if (pass == 8) try expect(sim.scroll.bar.fraction < 0.9);
        }
        try expectApprox(place, sim.screenTop(first), 0.01);
        try expectEqual(.held, sim.scroll.state(sim.following));
        // The thumb is where that is in the whole of it.
        try expectApprox(sim.offset / sim.max(), sim.scroll.bar.fraction, 0.01);
        // News waits below it.
        for (0..5) |_| {
            try sim.add(120);
            sim.pass();
            try expectApprox(place, sim.screenTop(first), 0.01);
        }
        // A person who goes on to the end follows it again.
        sim.offset = sim.max();
        sim.pass();
        try expect(sim.following);
        try sim.add(120);
        for (0..30) |_| sim.pass();
        try expectApprox(sim.max(), sim.offset, 0.01);
    };
}

test "an answer the view has room for is followed to the end, and so is what comes after it" {
    for ([_]bool{ false, true }) |reduced| {
        var sim = try Sim.init(20, 50);
        defer sim.deinit();
        sim.reduced = reduced;
        _ = try sim.answer(&.{ 200, 60 });
        // News that comes while the chat still glides there is no part of the answer.
        for (0..2) |_| sim.pass();
        for (0..3) |_| try sim.add(300);
        for (0..30) |_| sim.pass();
        try expectApprox(sim.max(), sim.offset, 0.01);
        try expect(sim.following);
    }
}

test "a hand that moves the chat on its way to an answer leaves it where the hand put it" {
    for ([_]f32{ -60, 60 }) |by| {
        var sim = try Sim.init(20, 50);
        defer sim.deinit();
        _ = try sim.answer(&.{900});
        for (0..3) |_| sim.pass();
        sim.offset += by;
        sim.pass();
        const rest = sim.offset;
        for (0..40) |_| sim.pass();
        try expectEqual(rest, sim.offset);
        try expect(!sim.following);
    }
}

const property_seeds = 60;
/// Long enough for a changed row to be the reader's new place.
const quiet_passes = 12;

test "property: over random news, hands and windows, a follow never turns back and a reader is never moved" {
    for (0..property_seeds) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var sim = try Sim.init(40, 50);
        defer sim.deinit();
        sim.reduced = random.boolean();
        for (0..400) |step| {
            const offset_before = sim.offset;
            const row = sim.firstInView();
            const top_before = sim.screenTop(row);
            const height_before = sim.heights.slice()[row];
            const state_before = sim.scroll.state(sim.following);
            const count = sim.heights.slice().len;
            var hand = false;
            var window = false;
            var shrank = false;
            switch (random.uintLessThan(u8, 13)) {
                0, 1, 2 => try sim.add(@floatFromInt(random.intRangeAtMost(u16, 10, 300))),
                3 => {
                    const index = random.uintLessThan(usize, count);
                    const height: f32 = @floatFromInt(random.intRangeAtMost(u16, 10, 300));
                    shrank = height < sim.heights.slice()[index];
                    sim.set(index, height);
                },
                4 => {
                    // The last row streams.
                    sim.set(count - 1, sim.heights.slice()[count - 1] + 20);
                },
                5 => {
                    hand = true;
                    sim.offset = std.math.clamp(sim.offset + @as(f32, @floatFromInt(random.intRangeAtMost(i16, -400, 400))) / 3, 0, sim.max());
                },
                6 => {
                    hand = true;
                    sim.held = true;
                    sim.bar = random.float(f32) * (sim.scroll.bar.height - sim.scroll.bar.viewport);
                },
                7 => {
                    hand = sim.held;
                    sim.held = false;
                },
                8 => {
                    window = true;
                    sim.viewport = @floatFromInt(random.intRangeAtMost(u16, 150, 600));
                },
                9 => if (!sim.held) {
                    // A command, typed: its answer is gone to from wherever the chat was.
                    hand = true;
                    _ = try sim.answer(&.{@floatFromInt(random.intRangeAtMost(u16, 10, 1200))});
                },
                else => {},
            }
            sim.pass();
            const state = sim.scroll.state(sim.following);
            errdefer std.debug.print("seed {d} step {d}: {s} to {s}, offset {d:.2} to {d:.2} of {d:.2}, row {d} at {d:.2} then {d:.2}\n", .{ seed, step, @tagName(state_before), @tagName(state), offset_before, sim.offset, sim.max(), row, top_before, sim.screenTop(row) });
            try expect(sim.offset >= 0 and sim.offset <= sim.max() + 0.01);
            const clamped = sim.offset >= sim.max() - 1;
            if (hand) {
                // Wherever the hand took it.
            } else if (state_before == .following) {
                // Still following, or at the first row of a long answer.
                // What is on screen only ever moves up (toward the end), unless
                // the end itself came up under it.
                if (!shrank and !window) try expect(sim.screenTop(row) <= top_before + 1.01);
            } else if (!clamped) {
                // Held, or under the hand: the row in view is where it was.
                // When it is the one that changed, its top is (it grew) or
                // what is under it is (it shrank, or there was not that much
                // above it: the top).
                const change = sim.heights.slice()[row] - height_before;
                const up = sim.screenTop(row) - top_before;
                const same = @abs(up) < 1.01;
                const under = @abs(up + change) < 1.01;
                try expect(same or (change < 0 and (under or sim.offset == 0)));
            }
            // Then nothing happens for a while: a follow goes on to the end,
            // and nothing else moves.
            for (0..quiet_passes) |_| {
                const before = sim.offset;
                const followed = sim.scroll.state(sim.following) == .following;
                sim.pass();
                if (followed) try expect(sim.offset >= before) else try expectEqual(before, sim.offset);
            }
        }
    }
}

test "a hand that trembles on the thumb stays on its line, however much leaves above it" {
    var grab: transcript_scroll.Grab = .{ .fraction = 1, .end = 3800 };
    var at: f32 = 3800;
    // Dragged up to 55 % of the track.
    for (1..10) |step| at = grab.move(at, 1 - 0.05 * @as(f32, @floatFromInt(step)));
    const line = at;
    // Each pass a line of 20 px leaves at the top and the pointer is a pixel of
    // an 80 px track lower, or back.
    var gone: f32 = 0;
    for (0..30) |index| {
        gone += 20;
        at -= 20;
        grab.shift(-20, 3800);
        at = grab.move(at, if (index % 2 == 0) 0.55 + 1.0 / 80.0 else 0.55);
    }
    try std.testing.expectApproxEqAbs(line - gone, at, 0.01);
    // Both ends of the track are still the ends.
    try std.testing.expectApproxEqAbs(@as(f32, 0), grab.move(at, 0), 0.01);
    try std.testing.expectApproxEqAbs(3800 - gone, grab.move(0, 1), 0.01);
}

test "a reply still writing over the calls it made sends none of them down while the end is followed" {
    var sim = try Sim.init(40, 40);
    defer sim.deinit();
    try expect(sim.following);
    const reply: usize = 34;
    for (0..6) |line| {
        var tops: [40]f32 = undefined;
        for (&tops, 0..) |*top, index| top.* = sim.screenTop(index);
        sim.set(reply, 40 + 20 * @as(f32, @floatFromInt(line + 1)));
        for (0..12) |_| {
            sim.pass();
            for (&tops, 0..) |*top, index| {
                const now = sim.screenTop(index);
                if (now > top.* + 0.01) {
                    std.debug.print("row {d} went down by {d:.1} px\n", .{ index, now - top.* });
                    return error.WentBackDown;
                }
                top.* = now;
            }
        }
        try std.testing.expectApproxEqAbs(sim.max(), sim.offset, 0.01);
    }
}

test "a card the person opens while the end is followed stays where they pressed it, and the end is glided to" {
    var sim = try Sim.init(40, 40);
    defer sim.deinit();
    const card: usize = 34;
    const pressed = sim.screenTop(card);
    sim.scroll.personOpened();
    sim.set(card, 160);
    sim.pass();
    try expect(@abs(sim.screenTop(card) - pressed) < 60);
    for (0..60) |_| sim.pass();
    try std.testing.expectApproxEqAbs(sim.max(), sim.offset, 0.01);
}

test "a long reply that ends as a short one brings the view to the end at once, without a step up and a step back" {
    var sim = try Sim.init(12, 40);
    defer sim.deinit();
    // The reply fills the whole view, and the follow still glides after its last line.
    sim.set(11, 900);
    for (0..60) |_| sim.pass();
    sim.set(11, 925);
    for (0..3) |_| sim.pass();
    try expect(sim.max() - sim.offset > 1);
    sim.set(11, 30);
    sim.pass();
    try std.testing.expectApproxEqAbs(sim.max(), sim.offset, 0.01);
}

test "the person goes to where the end will be, so what is leaving under it brings nothing back down" {
    var sim = try Sim.init(40, 40);
    defer sim.deinit();
    // The New messages row shortens the view by 40 px while they read above.
    const row = 40;
    sim.offset -= 600;
    sim.pass();
    sim.viewport -= row;
    sim.returning = row;
    for (0..4) |_| sim.pass();
    try expect(!sim.following);
    sim.scroll.asked = .end;
    sim.pass();
    try expect(sim.following);
    const last = sim.screenTop(39);
    // It leaves over ten passes, and the view gets its room back.
    for (0..10) |_| {
        sim.returning -= row / 10;
        sim.viewport += row / 10;
        sim.pass();
        try std.testing.expectApproxEqAbs(last, sim.screenTop(39), 0.51);
    }
    try std.testing.expectApproxEqAbs(sim.max(), sim.offset, 0.01);
}

test "a long chat put back after a line of its own is at its end at once, not glided to" {
    var sim = try Sim.init(1, 40);
    defer sim.deinit();
    sim.arriving = 299;
    sim.pass();
    try std.testing.expectApproxEqAbs(sim.max(), sim.offset, 0.01);
    // Its rows measure taller than they were thought to be, some a pass.
    for (0..4) |step| {
        for (0..60) |index| sim.set(299 - step * 60 - index, 47);
        sim.pass();
        try std.testing.expectApproxEqAbs(sim.max(), sim.offset, 0.01);
    }
}
