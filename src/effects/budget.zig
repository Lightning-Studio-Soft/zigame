//! **What effects may cost** (docs/EFFECTS.md -> "Budgets"): how much work
//! each one that is seen makes, guessed before it is drawn; what such work
//! takes on this graphics card, learned from how long its passes took; and how
//! much of each is drawn so that all of them together stay within the
//! project's share of a frame.
//!
//! Only what is drawn is touched. Who plays, how many and for how long is the
//! game's, and is the same on every machine.
const std = @import("std");
const definition_mod = @import("definition.zig");

/// The share of a frame's budget effects have when the project does not say.
pub const usual_share = 0.25;
/// The least of an effect's particles that is drawn, as long as it is drawn.
pub const least_share = 0.12;
/// An emitter with fewer particles than this is drawn whole: a flash is one.
pub const least_places = 8;
/// How high in the picture an effect has all its particles, and the least of
/// them that is left of it far away.
const whole_high = 0.15;
const least_far = 0.25;
/// How much of the budget boxes of smoke and fire that flow may take, whatever
/// else there is to draw. They also have what the rest leaves of it.
pub const air_share = 0.6;

/// The work one effect makes in one picture.
pub const Load = struct {
    /// Pixels its particles are drawn on, every layer counted.
    pixels: f32 = 0,
    /// Particles that live: moved, lit and drawn.
    particles: f32 = 0,
    /// Places a particle can live in, which are gone through and sorted
    /// whether one does or not, and the emitters they belong to.
    places: f32 = 0,
    emitters: f32 = 0,
    /// Cells of air that take a step, each of its steps counted.
    cells: f32 = 0,
    /// Cells of the boxes of air that are seen, or will be soon: light falls
    /// into them in every picture.
    lit: f32 = 0,
    /// Pixels a look through a box of air is taken for.
    looks: f32 = 0,

    pub fn add(self: *Load, other: *const Load) void {
        inline for (@typeInfo(Load).@"struct".field_names) |name| @field(self, name) += @field(other, name);
    }

    /// What is left of it when only `share` of its particles are drawn.
    fn thinned(self: *const Load, share: f32) Load {
        var out = self.*;
        if (share <= 0) {
            inline for (.{ "pixels", "particles", "places", "emitters" }) |name| @field(out, name) = 0;
            return out;
        }
        out.particles *= share;
        out.pixels *= share * largerFor(share) * largerFor(share);
        return out;
    }
};

/// How much larger each particle is when only `share` of them are drawn, and
/// how much thicker (`adds`: how much brighter): what they stand for together
/// stays about the same.
pub fn largerFor(share: f32) f32 {
    return std.math.pow(f32, share, -0.125);
}

pub fn denserFor(share: f32, adds: bool) f32 {
    // (As much smoke in all would be 0.75: smoke before smoke counts less.)
    return std.math.pow(f32, share, if (adds) -0.5 else -0.65);
}

/// How much of an emitter with `places` particles is drawn when its effect has
/// `share`.
pub fn shareOf(share: f32, places: u32) f32 {
    if (share <= 0) return 0;
    return @min(1, @max(share, least_places / @as(f32, @floatFromInt(@max(places, 1)))));
}

/// What the passes of one picture took, in nanoseconds.
pub const Took = struct {
    drawing: f32 = 0,
    particles: f32 = 0,
    air: f32 = 0,

    pub fn total(self: *const Took) f32 {
        return self.drawing + self.particles + self.air;
    }

    /// Count `ns` of the pass called `name`; false when it is none of ours.
    pub fn count(self: *Took, name: []const u8, ns: f32) bool {
        if (!std.mem.startsWith(u8, name, "effects")) return false;
        const rest = std.mem.trimStart(u8, name["effects".len..], " ");
        const air = std.mem.startsWith(u8, rest, "air") or std.mem.startsWith(u8, rest, "fluid");
        const particles = for ([_][]const u8{ "simulation", "gather", "sort", "light" }) |one| {
            if (std.mem.eql(u8, rest, one)) break true;
        } else false;
        const slot = if (air) &self.air else if (particles) &self.particles else &self.drawing;
        slot.* += ns;
        return true;
    }
};

/// How many times as long as on a middling graphics card one kind of work
/// takes on this one: what the last times taken say.
///
/// A single one of them says little. Another program's work gets in between
/// and makes it longer; what nobody sees behind a wall makes it shorter; a card
/// that was idle needs a few pictures to wake up. So the middle ones count, on
/// average: no less than what is true, or the budget would not hold, and no
/// more, or effects would be left out for nothing.
pub const Pace = struct {
    now: f32 = 1,
    /// The last times; until there are as many, what was taken for granted
    /// before is the first of them.
    last: [kept]f32 = @splat(1),
    known: u8 = 0,
    /// How often it was measured in all.
    measured: u32 = 0,

    /// Times that are remembered: soon forgotten, and no two in a row decide.
    pub const kept = 8;
    /// How far from a middling card one can be.
    const furthest = 40.0;

    /// Work that takes `guess` nanoseconds on a middling card took `took`.
    fn learn(self: *Pace, guess: f32, took: f32) void {
        // Too little work says nothing: a pass takes a while with none.
        if (!(guess * self.now > 30_000) or !(took > 0)) return;
        if (self.known == 0) self.forget();
        self.measured +|= 1;
        if (self.known == kept) std.mem.copyForwards(f32, self.last[0 .. kept - 1], self.last[1..]) else self.known += 1;
        self.last[self.known - 1] = std.math.clamp(took / guess, 1.0 / furthest, furthest);
        self.now = self.middle();
    }

    /// What was measured until now is one opinion, no more: the next times
    /// decide.
    pub fn forget(self: *Pace) void {
        self.last[0] = self.now;
        self.known = 1;
    }

    fn middle(self: *const Pace) f32 {
        var sorted = self.last;
        const times = sorted[0..self.known];
        std.mem.sortUnstable(f32, times, {}, std.sort.asc(f32));
        // Of a few, one of the shorter: the first pictures are slow ones.
        if (times.len < kept) return times[(times.len - 1) / 3];
        var sum: f32 = 0;
        for (times[kept / 4 .. kept - kept / 4]) |time| sum += time;
        return sum / (kept / 2);
    }
};

/// The boxes of air one picture has room for: what those that are chosen take
/// of it, the nearest first.
pub const Seats = struct {
    /// Nanoseconds all of them may take in a picture.
    room: f32 = std.math.inf(f32),
    /// What a cell takes for one step, what light in it takes, and one look
    /// through a box.
    cell: f32 = 0,
    lit: f32 = 0,
    look: f32 = 0,
    /// Steps the air of each takes in one picture.
    steps: f32 = 1,
    /// The boxes past the nearest take turns, each with a step in every second
    /// picture, when there are more cells than this or when all of them at
    /// once would take more nanoseconds than that.
    before_turns: usize = std.math.maxInt(usize),
    at_once: f32 = std.math.inf(f32),
    /// Cells of the nearest, cells of the others, and looks through all.
    nearest: usize = 0,
    others: usize = 0,
    looks: f32 = 0,

    /// How much of the room may be taken with a box that was not there before:
    /// what boxes take is never quite the same.
    pub const new_until = 0.9;

    /// The same with one more box.
    pub fn with(self: *const Seats, cells: usize, looks: f32) Seats {
        var out = self.*;
        if (out.nearest == 0) out.nearest = cells else out.others += cells;
        out.looks += looks;
        return out;
    }

    pub fn crowded(self: *const Seats) bool {
        const cells = self.nearest + self.others;
        return cells > self.before_turns or self.take(@floatFromInt(cells)) > self.at_once;
    }

    /// Cells of a box that take a step in one picture, each step counted and
    /// all pictures alike. `turns`: it takes turns when they do.
    pub fn stepped(self: *const Seats, cells: usize, turns: bool) f32 {
        const share: f32 = if (turns and self.crowded()) 0.5 else 1;
        return share * @as(f32, @floatFromInt(cells)) * self.steps;
    }

    /// Nanoseconds they take of a picture.
    pub fn cost(self: *const Seats) f32 {
        const others: f32 = @floatFromInt(self.others);
        return self.take(@as(f32, @floatFromInt(self.nearest)) + if (self.crowded()) 0.5 * others else others);
    }

    /// Whether there is room for all of them. `new`: the last was not there
    /// before.
    pub fn fit(self: *const Seats, new: bool) bool {
        return self.cost() <= if (new) new_until * self.room else self.room;
    }

    fn take(self: *const Seats, cells: f32) f32 {
        return cells * self.steps * self.cell + @as(f32, @floatFromInt(self.nearest + self.others)) * self.lit + self.looks * self.look;
    }
};

/// When a box of air may be live again after one was sent away for want of
/// room. What air takes is only learned from air that runs, so without a try
/// now and then one that went in a slow moment would stay away for good; and
/// one at the edge of what there is room for would come and go all the time.
pub const Retry = struct {
    /// Pictures since a box was sent away or since the last try, and how many
    /// of them there are before the next: twice as many after each.
    idle: u32 = 0,
    wait: u32 = first_wait,
    /// Until then those that were sent away have no room.
    closed: bool = false,
    /// Pictures since then in which some air ran and none was sent away.
    calm: u32 = 0,
    /// Pictures the try that goes on may still last; 0: none goes on.
    left: u32 = 0,
    /// How often air had been timed when it began.
    before: u32 = 0,

    const first_wait = 30;
    const longest_wait = 7200;
    /// A try is over after so many times taken of its air, or pictures.
    const enough = 3;
    const longest = 40;

    /// The nearest box is run now though there is no room for it.
    pub fn going(self: *const Retry) bool {
        return self.left > 0;
    }

    /// What became of the boxes one picture wanted.
    pub const Chosen = struct {
        /// The air of one is moved.
        runs: bool = false,
        /// There was no room for one, tried or not; and that one was live in
        /// the picture before.
        refused: bool = false,
        lost: bool = false,
    };

    /// The boxes of another picture are chosen. `air`: what is known of how
    /// long it takes; a try asks that anew. (A picture that wants none, as
    /// another camera's may be, says nothing about them.)
    pub fn next(self: *Retry, chosen: Chosen, air: *Pace) void {
        if (self.left > 0) {
            const has_room = chosen.runs and !chosen.refused;
            self.left = if (has_room or air.measured -% self.before >= enough) 0 else self.left - 1;
        } else if (chosen.lost and !self.closed) {
            self.* = .{ .wait = self.wait, .closed = true };
        } else if (chosen.runs and !self.closed) {
            self.idle = 0;
            self.calm +|= 1;
            if (self.calm >= longest_wait) self.wait = first_wait;
        } else if (chosen.refused or self.closed) {
            self.idle += 1;
            if (self.idle < self.wait) return;
            const tries = chosen.refused and !chosen.runs;
            self.* = .{ .wait = @min(2 * self.wait, longest_wait), .left = if (tries) longest else 0, .before = air.measured };
            if (tries) air.forget();
        }
    }
};

/// How many times as long as on a middling graphics card work is taken to last
/// where nothing can be timed: about what an older card built into a laptop's
/// processor needs.
pub const small_card = 3.5;
/// The same for a card that can be timed, until that was done a few times.
pub const unknown_card = 2.0;

/// Nanoseconds pieces of work take: those of a middling graphics card, times
/// how fast this one has shown to be.
pub const Rates = struct {
    drawing: Pace = .{},
    particles: Pace = .{},
    air: Pace = .{},

    /// Drawing: one pixel, the two triangles of a particle, one look through a
    /// box of air. (How these numbers stand to each other was measured on a
    /// Radeon 8060S that saved power, which takes 1.7 times as long.)
    const pixel = 0.1;
    const quad = 9.0;
    const look = 1.0;
    /// Working particles out: each that lives, each place, each emitter.
    const particle = 2.3;
    const place = 2.4;
    const emitter = 670.0;
    /// Air: a cell moved on by one step, and the light in it.
    const cell = 2.2;
    const lit = 0.9;

    pub fn of(self: *const Rates, load: *const Load) f32 {
        return drawn(load) * self.drawing.now + workedOut(load) * self.particles.now + moved(load) * self.air.now;
    }

    fn drawn(load: *const Load) f32 {
        return load.pixels * pixel + load.particles * quad + load.looks * look;
    }

    fn workedOut(load: *const Load) f32 {
        return load.particles * particle + load.places * place + load.emitters * emitter;
    }

    fn moved(load: *const Load) f32 {
        return load.cells * cell + load.lit * lit;
    }

    /// Cells of air that are moved on in `ns`.
    pub fn cellsIn(self: *const Rates, ns: f32) f32 {
        return ns / (cell * self.air.now);
    }

    /// Room for boxes of air in `ns`, none of them chosen yet.
    pub fn seats(self: *const Rates, ns: f32) Seats {
        return .{ .room = ns, .cell = cell * self.air.now, .lit = lit * self.air.now, .look = look * self.drawing.now };
    }

    /// Nothing is known of this card yet: take all work to last `times` as
    /// long as on a middling one. What has been measured stays. (Air is only
    /// measured once a box of it runs, which may be a blast in the middle of a
    /// game: until then a card is as slow for it as it is for drawing.)
    pub fn suppose(self: *Rates, times: f32) void {
        for ([_]*Pace{ &self.drawing, &self.particles }) |pace| {
            if (pace.measured == 0) pace.now = times;
        }
        if (self.air.measured == 0) self.air.now = self.drawing.now;
    }

    /// `load` took `took`: the next guess leans on it.
    pub fn learn(self: *Rates, load: *const Load, took: *const Took) void {
        self.drawing.learn(drawn(load), took.drawing);
        self.particles.learn(workedOut(load), took.particles);
        self.air.learn(moved(load), took.air);
    }
};

/// An effect that wants to be drawn.
pub const Wish = struct {
    /// What its particles take: fewer of them take less.
    load: Load = .{},
    /// What its boxes of air take, which have a share of the budget of their
    /// own (`air_share`).
    air: Load = .{},
    importance: definition_mod.Importance = .normal,
    /// How high it is, as a share of the picture.
    high: f32 = 1,
    /// How much of its particles is drawn: what `plan` answers. 0 is nothing.
    share: f32 = 1,

    fn at(self: *const Wish, level: f32) f32 {
        const far = std.math.clamp(self.high / whole_high, least_far, 1);
        const power: f32 = switch (self.importance) {
            .low => 1.6,
            .normal => 1,
            .high => 0.5,
        };
        return @max(far * std.math.pow(f32, level, power), least_share);
    }

    /// The work of what is drawn of it.
    pub fn drawn(self: *const Wish) Load {
        var out = self.load.thinned(self.share);
        out.add(&self.air);
        return out;
    }

    /// Whether anything of it is drawn.
    pub fn seen(self: *const Wish) bool {
        return self.share > 0 or self.air.lit > 0;
    }

    /// Nanoseconds what is drawn of it takes.
    pub fn cost(self: *const Wish, rates: *const Rates) f32 {
        const work = self.drawn();
        return rates.of(&work);
    }

    /// What is left out last is worth most: the important, then the large.
    fn worth(self: *const Wish) f32 {
        return @as(f32, @floatFromInt(@backingInt(self.importance))) * 2 + @min(self.high, 1);
    }
};

/// Say how much of the particles of each of `wishes` is drawn so that together
/// they take no longer than `budget` nanoseconds; how much that is of what is
/// asked for (1: all of it). `most`: no more of it than this.
pub fn plan(wishes: []Wish, rates: *const Rates, budget: f32, most: f32) f32 {
    var level = @min(most, 1);
    if (costAt(wishes, rates, level) > budget) {
        var low: f32 = 0;
        var high = level;
        for (0..10) |_| {
            level = 0.5 * (low + high);
            if (costAt(wishes, rates, level) > budget) high = level else low = level;
        }
        level = low;
    }
    var cost: f32 = 0;
    for (wishes) |*one| {
        one.share = one.at(level);
        cost += costOf(one, rates, one.share);
    }
    // The least of everything is still too much: some are not drawn.
    while (cost > budget) {
        var least: ?*Wish = null;
        for (wishes) |*one| {
            if (one.share == 0) continue;
            if (least == null or one.worth() < least.?.worth()) least = one;
        }
        const gone = least orelse break;
        cost -= costOf(gone, rates, gone.share);
        gone.share = 0;
    }
    return level;
}

/// Nanoseconds the particles of `wishes` take, `level` of what they ask for.
pub fn costAt(wishes: []const Wish, rates: *const Rates, level: f32) f32 {
    var sum: f32 = 0;
    for (wishes) |*one| sum += costOf(one, rates, one.at(level));
    return sum;
}

fn costOf(one: *const Wish, rates: *const Rates, share: f32) f32 {
    const left = one.load.thinned(share);
    return rates.of(&left);
}

/// Bytes of a name `Costs` keeps.
const name_room = 32;

/// The dearest effects of the last picture, by name (`Costs.rows`).
pub const Row = struct {
    name: [name_room]u8 = @splat(0),
    len: u8 = 0,
    /// How many of that name were drawn.
    count: u32 = 0,
    ms: f32 = 0,

    pub fn slice(self: *const Row) []const u8 {
        return self.name[0..self.len];
    }
};

pub const most_rows = 8;

/// What the effects of the last picture took on the graphics card: for the
/// performance overlay, `get_perf` and `zigame bench`.
pub const Costs = struct {
    /// The dearest first.
    rows: [most_rows]Row = @splat(.{}),
    len: u8 = 0,
    /// All of them together, and what they may take; 0 is no limit.
    ms: f32 = 0,
    budget_ms: f32 = 0,
    /// The passes were timed; else it is a guess.
    measured: bool = false,
    /// How much of what they ask for is drawn, 0..1.
    level: f32 = 1,
    /// Effects drawn, and those there was no room for.
    drawn: u32 = 0,
    left_out: u32 = 0,
    /// The work of what was drawn.
    work: Load = .{},

    pub fn slice(self: *const Costs) []const Row {
        return self.rows[0..self.len];
    }

    /// `ms` more for an effect called `name`. The rows are the first that
    /// come; `settle` puts them in order.
    pub fn count(self: *Costs, name: []const u8, ms: f32) void {
        self.ms += ms;
        self.drawn += 1;
        const short = name[0..@min(name.len, name_room)];
        for (self.rows[0..self.len]) |*row| if (std.mem.eql(u8, row.slice(), short)) {
            row.count += 1;
            row.ms += ms;
            return;
        };
        var into: *Row = undefined;
        if (self.len < most_rows) {
            into = &self.rows[self.len];
            self.len += 1;
        } else {
            // The cheapest so far makes room, when it is cheaper.
            into = &self.rows[0];
            for (self.rows[1..]) |*row| if (row.ms < into.ms) {
                into = row;
            };
            if (into.ms >= ms) return;
        }
        into.* = .{ .count = 1, .ms = ms, .len = @intCast(short.len) };
        @memcpy(into.name[0..short.len], short);
    }

    /// Whether any effect was in the picture.
    pub fn any(self: *const Costs) bool {
        return self.drawn + self.left_out > 0;
    }

    pub fn settle(self: *Costs) void {
        std.mem.sort(Row, self.rows[0..self.len], {}, struct {
            fn dearer(_: void, left: Row, right: Row) bool {
                return left.ms > right.ms;
            }
        }.dearer);
    }

    /// `effects 2.1 ms of 4.2: bonfire x3 1.2, smoke x12 0.4`, and what was
    /// drawn thinner or not at all.
    pub fn write(self: *const Costs, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("effects {d:.2} ms", .{self.ms});
        if (self.budget_ms > 0) try writer.print(" of {d:.1}", .{self.budget_ms});
        for (self.slice(), 0..) |*row, index| {
            try writer.print("{s} {s}", .{ if (index == 0) ":" else ",", row.slice() });
            if (row.count > 1) try writer.print(" x{d}", .{row.count});
            try writer.print(" {d:.2}", .{row.ms});
        }
        if (self.level < 0.995) try writer.print("; drawn at {d:.0} % to stay within it", .{100 * self.level});
        if (self.left_out > 0) try writer.print("; {d} left out", .{self.left_out});
    }

    /// `"effects": {…}`, or null when none was in the last picture: the same
    /// in `get_perf` and `bench`.
    pub fn writeField(self: *const Costs, json: *std.json.Stringify) std.json.Stringify.Error!void {
        try json.objectField("effects");
        if (!self.any()) return json.write(null);
        try json.beginObject();
        try json.objectField("gpu_ms");
        try json.write(self.ms);
        try json.objectField("budget_ms");
        try json.write(self.budget_ms);
        try json.objectField("measured");
        try json.write(self.measured);
        try json.objectField("drawn");
        try json.write(self.drawn);
        try json.objectField("left_out");
        try json.write(self.left_out);
        try json.objectField("drawn_share");
        try json.write(self.level);
        try json.objectField("pixels");
        try json.write(@round(self.work.pixels));
        try json.objectField("particles");
        try json.write(@round(self.work.particles));
        try json.objectField("air_cells");
        try json.write(@round(self.work.cells));
        try json.objectField("by_name");
        try json.beginArray();
        for (self.slice()) |*row| {
            try json.beginObject();
            try json.objectField("name");
            try json.write(row.slice());
            try json.objectField("count");
            try json.write(row.count);
            try json.objectField("gpu_ms");
            try json.write(row.ms);
            try json.endObject();
        }
        try json.endArray();
        try json.endObject();
    }
};

test {
    _ = @import("budget_tests.zig");
}
