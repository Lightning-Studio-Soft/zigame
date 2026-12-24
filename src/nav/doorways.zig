//! Who goes first where bodies can't pass each other, or only just
//! (docs/NAVIGATION.md → "Doorways").
//!
//! Avoidance alone deadlocks in a doorway: two who meet in it can neither step
//! aside nor go on, and a crowd that pushes for one door jams in front of it.
//! So a narrow doorway belongs to one direction at a time, and calls those who
//! go that way in one by one, the nearest first, while the others wait a step
//! before it. Those who come the other way stop beside it, and once they have
//! waited long enough the doorway lets no more in, empties, and is theirs.
//!
//! A gate that takes two or three side by side is left alone until people come
//! both ways. Then it has two lanes: everybody keeps to the right half, on the
//! way in too, and each lane calls its people in as a narrow doorway does.
//! Whoever comes out where many wait walks clear of them before turning.
//!
//! A doorway is a stretch of a walker's way with little room beside it, known
//! by its two ends: whoever comes from the other side sees the same ends the
//! other way round.
const std = @import("std");
const settings_mod = @import("settings.zig");
const walker_mod = @import("walker.zig");
const search = @import("search.zig");
const manners = @import("manners.zig");
const avoid = @import("avoid.zig");
const fold_mod = @import("fold.zig");

const Allocator = std.mem.Allocator;
const Walker = walker_mod.Walker;
const View = walker_mod.View;
const Pair = avoid.Pair;
const never = walker_mod.never;

/// Two ends this near, in metres, are the same.
const same_end: f32 = 1;
/// Metres beside an opening that are still in it, as roughly as it is measured.
const beside_it: f32 = 0.35;
/// Who is this near to a doorway may stand in it, and does not see where it begins.
const seen_from: f32 = 0.3;

/// A walker this near to a doorway waits for it.
pub const queue_from: f32 = 5;
/// Ticks one direction may go on once somebody waits on the other side, and how
/// many more for each of its own who wait: a big crowd takes longer turns.
const patience: u64 = 240;
const patience_each: u64 = 12;
const most_patience: u64 = 540;
/// Ticks nobody in a doorway gets on after which the other side has it: those
/// inside can't get out, and go back.
const stalled_after: u64 = 180;
/// Metres nearer to the way out that are getting on.
const gets_on: f32 = 0.25;
/// Ticks after which a doorway nobody came to is forgotten.
const forget_after: u64 = 120;
/// Ticks somebody who was called in has to get there, beside the time the way
/// takes, before another is called.
const called_for: f32 = 60;
/// Ticks a gate keeps its lanes after the last time people came both ways.
const lanes_for: u64 = 90;
/// As many as can be told apart by a `Turnstile.gate`.
const most_doorways = std.math.maxInt(u16) + 1;
/// Who comes out walks clear of a crowd of this many or more, for this many
/// ticks at most.
const many: u16 = 3;
const leaves_for: u64 = 240;

/// One end of a doorway: the middle of the opening, a body's radius before it,
/// and the way in, of length one.
pub const Mouth = struct {
    place: [3]f32 = .{ 0, 0, 0 },
    into: Pair = .{ 0, 1 },
    /// Metres a body's middle can be off the middle of the opening.
    half: f32 = 0,

    /// How far before it a place is.
    pub fn before(self: *const Mouth, place: [3]f32) f32 {
        return -avoid.dot(.{ place[0] - self.place[0], place[2] - self.place[2] }, self.into);
    }

    /// How far a place is to the right of its middle, for who goes in.
    pub fn beside(self: *const Mouth, place: [3]f32) f32 {
        return avoid.dot(.{ place[0] - self.place[0], place[2] - self.place[2] }, manners.rightOf(self.into));
    }

    /// The place so many metres in from its middle.
    fn stepIn(self: *const Mouth, metres: f32) [3]f32 {
        return .{ self.place[0] + self.into[0] * metres, self.place[1], self.place[2] + self.into[1] * metres };
    }

    /// Whether a way that ends there comes out here, wherever it goes in: who
    /// stands in a doorway that bends does not see how it runs.
    fn endsHere(self: *const Mouth, stretch: *const Stretch) bool {
        return search.distance(self.place, stretch.last) <= same_end + self.half and avoid.dot(stretch.leaves, self.into) <= 0;
    }
};

/// A stretch of a walker's way without room for four side by side.
pub const Stretch = struct {
    /// The first and the last place of it on the way.
    first: [3]f32,
    last: [3]f32,
    /// Metres of way from the walker to either.
    begins: f32,
    ends: f32,
    /// There is room for two.
    tight: bool,
    /// Which way the walker goes there, of length one. A way along the wall only
    /// turns round the edge of the opening: its two places don't tell.
    enters: Pair = .{ 0, 0 },
    leaves: Pair = .{ 0, 0 },
    /// Its two ends as they were measured, the one it begins at first; null when
    /// the walker knows the doorway already.
    mouths: ?[2]Mouth = null,
};

/// How well a stretch of way fits the doorway between two mouths: the metres it
/// is off it, or null when it is another one or goes the other way. One way only
/// cuts a corner of an opening where another goes all through it: the middle of
/// the shorter one has to be on the longer. Two that cross are not one, unless
/// the way goes from the one end to the other: through a wide one it may slant.
fn fit(in: *const Mouth, out: *const Mouth, stretch: *const Stretch, radius: f32) ?f32 {
    if (avoid.dot(stretch.leaves, out.into) > 0) return null;
    if (stretch.begins > seen_from and avoid.dot(stretch.enters, in.into) < 0) return null;
    const own: Line = .{ .from = in.stepIn(radius), .to = out.stepIn(radius) };
    const way: Line = .{ .from = stretch.first, .to = stretch.last };
    const lengths = [2]f32{ search.distance(own.from, own.to), search.distance(way.from, way.to) };
    const wide = @max(in.half, out.half) + beside_it;
    if (@min(lengths[0], lengths[1]) > 1 and own.along(&way) < 0.7 * lengths[0] * lengths[1]) {
        if (search.distance(own.from, way.from) > wide or search.distance(own.to, way.to) > wide) return null;
    }
    const off = if (lengths[1] < lengths[0]) own.distanceTo(way.middle()) else way.distanceTo(own.middle());
    return if (off > wide) null else off;
}

const Line = struct {
    from: [3]f32,
    to: [3]f32,

    fn middle(self: *const Line) [3]f32 {
        return .{ (self.from[0] + self.to[0]) * 0.5, (self.from[1] + self.to[1]) * 0.5, (self.from[2] + self.to[2]) * 0.5 };
    }

    fn along(self: *const Line, other: *const Line) f32 {
        var sum: f32 = 0;
        for (self.from, self.to, other.from, other.to) |from, to, others_from, others_to| sum += (to - from) * (others_to - others_from);
        return sum;
    }

    fn distanceTo(self: *const Line, place: [3]f32) f32 {
        const length = self.along(self);
        const on = if (length < 1e-6) 0 else @min(@max(self.along(&.{ .from = self.from, .to = place }) / length, 0), 1);
        return search.distance(place, .{
            self.from[0] + (self.to[0] - self.from[0]) * on,
            self.from[1] + (self.to[1] - self.from[1]) * on,
            self.from[2] + (self.to[2] - self.from[2]) * on,
        });
    }
};

/// What a walker has to do with the doorway ahead.
pub const Turnstile = struct {
    pub const State = enum(u8) {
        none,
        waits,
        goes,
    };

    state: @This().State = .none,
    /// The doorway, by its place in the list.
    gate: u16 = 0,
    /// The end of it the walker goes to.
    toward: u1 = 0,
    since: u64 = 0,
    /// It was let in and has come to it.
    entered: bool = false,
    /// Where it goes in; while it `leaves`, where the others do.
    mouth: Mouth = .{},
    /// Where it comes out.
    out: Mouth = .{},
    /// It has to stop before it and to one side: others come out.
    held: bool = false,
    /// It has to stop before it: others go in first.
    queues: bool = false,
    /// While it waits: when somebody last got on in the doorway.
    moved_at: u64 = 0,
    /// The least way through the doorway it had left when it last got on.
    least: f32 = std.math.inf(f32),
    /// It keeps to the right half: others come out on the left.
    lane: bool = false,
    /// It came out where others wait and walks clear of them.
    leaves: bool = false,
    /// The side of the way in it waits on: 1 is the right, −1 the left, 0 when
    /// nobody has looked yet.
    side: f32 = 0,

    /// Whether a walker that has moved so many metres got on with it: to step
    /// back from a doorway and up to it again does not count.
    pub fn getsOn(self: *Turnstile, stretch: ?Stretch, metres: f32) bool {
        const ahead = stretch orelse return true;
        if (self.state == .none) return true;
        if (ahead.ends > self.least - metres) return false;
        self.least = ahead.ends;
        return true;
    }

    /// Whether the doorway on its way is the one it has a turn at.
    pub fn knows(self: *const Turnstile, stretch: *const Stretch, radius: f32) bool {
        if (self.state == .none) return false;
        if (fit(&self.mouth, &self.out, stretch, radius) != null) return true;
        return self.state == .goes and stretch.begins <= seen_from and self.out.endsHere(stretch);
    }
};

/// The doorway somebody came out of, and which end of it.
pub const Exit = struct { gate: u16, end: u1, since: u64 };

/// Half a turn in sixteen parts.
const compass: [16]Pair = compass: {
    var ways: [16]Pair = undefined;
    for (&ways, 0..) |*way, index| {
        const degrees = 11.25 * @as(f32, @floatFromInt(index));
        way.* = if (degrees <= 90)
            .{ settings_mod.cosDegrees(degrees), settings_mod.sinDegrees(degrees) }
        else
            .{ -settings_mod.cosDegrees(180 - degrees), settings_mod.sinDegrees(180 - degrees) };
    }
    break :compass ways;
};

/// Who looks at an opening.
pub const Looker = struct { view: *const View, radius: f32, height: f32 };

/// The opening that begins at the first of some places on the way, half a body
/// apart: the shortest line across the ground, seen by somebody who goes
/// `onward`. Null when none is as short as `most`. On the very edge of the
/// opening a line across still runs along the wall, so it looks further in.
pub fn mouthAt(looker: Looker, places: []const [3]f32, onward: Pair, most: f32) ?Mouth {
    for (places) |place| {
        var line = Across.at(looker, place) orelse continue;
        if (line.length > most) continue;
        // A way hugs the edge of the opening, and from there the shortest line
        // runs askew. From the middle of that one the opening is seen better.
        for (0..looks) |_| {
            const better = Across.at(looker, line.middle) orelse break;
            if (better.length > line.length - 0.01) break;
            line = better;
        }
        var into: Pair = .{ -line.way[1], line.way[0] };
        if (avoid.dot(into, onward) < 0) into = -into;
        // As far out as the way begins.
        const further = avoid.dot(.{ places[0][0] - line.middle[0], places[0][2] - line.middle[2] }, into);
        const back = looker.radius - @min(further, 0);
        return .{
            .place = .{ line.middle[0] - into[0] * back, line.middle[1], line.middle[2] - into[1] * back },
            .into = into,
            .half = line.length * 0.5,
        };
    }
    return null;
}

/// How often it looks again from the middle of the line it found.
const looks = 3;

/// The shortest line across the ground through a place.
const Across = struct {
    middle: [3]f32,
    way: Pair,
    length: f32,

    fn at(looker: Looker, place: [3]f32) ?Across {
        const view = looker.view;
        const reach = looker.radius * 8;
        const spot = view.mesh.nearestOf(place, .{ 0.4, looker.height, 0.4 }, view.filter.areas()) orelse return null;
        const from = spot.point;
        var best: Across = .{ .middle = from, .way = compass[0], .length = std.math.inf(f32) };
        for (compass) |way| {
            const one = reach * search.sight(view.mesh, view.filter, spot, .{ from[0] + way[0] * reach, from[1], from[2] + way[1] * reach });
            const other = reach * search.sight(view.mesh, view.filter, spot, .{ from[0] - way[0] * reach, from[1], from[2] - way[1] * reach });
            if (one + other >= best.length) continue;
            const off = (one - other) * 0.5;
            best = .{ .middle = .{ from[0] + way[0] * off, from[1], from[2] + way[1] * off }, .way = way, .length = one + other };
        }
        return best;
    }
};

const Doorway = struct {
    /// Where those come in who go to the other end.
    mouths: [2]Mouth,
    /// Which of them somebody measured who saw it: the others are guessed from
    /// a way, or are where somebody stood in it.
    known: [2]bool = @splat(false),
    /// When somebody last came who fits through alone.
    narrow_at: ?u64,
    /// The end those go to whom it belongs to.
    toward: u1 = 1,
    /// Those on their way to each end who were let in and are not out yet, and
    /// how many of them have not come to it.
    inside: [2]u16 = @splat(0),
    entering: [2]u16 = @splat(0),
    /// Those who wait to go to each end, the farthest of them, who is next and
    /// since when the first waits, or `never`.
    waiting: [2]u16 = @splat(0),
    deep: [2]f32 = @splat(0),
    next: [2]Next = @splat(.{}),
    asked: [2]u64 = @splat(never),
    /// Since when it belongs to that direction.
    since: u64,
    /// Those of the other direction go back out: they could not get on.
    clears: bool = false,
    /// Who is in it, a tick ago.
    were: [2]u16 = @splat(0),
    /// Of those in it to each end, who has the least way left and when it last got on.
    front: [2]f32 = @splat(0),
    moved_at: [2]u64,
    used_at: u64,
    /// The least way anybody to each end has had left since one last came out
    /// there, and when somebody last came out or got nearer to it than that.
    least: [2]f32 = @splat(std.math.inf(f32)),
    flows_at: u64,
    /// When people last came both ways.
    both_at: ?u64 = null,

    const Next = struct {
        walker: ?u32 = null,
        begins: f32 = 0,
        near: bool = false,
        priority: i32 = 0,

        /// Of those near enough not to slow down for it the one that matters
        /// most and is nearest; when nobody is, of all who wait.
        fn offer(self: *Next, number: u32, walker: *const Walker, begins: f32) void {
            const near = begins <= callingDistance(walker);
            const priority = walker.orders.priority;
            if (self.walker != null) {
                if (near != self.near) {
                    if (self.near) return;
                } else if (priority != self.priority) {
                    if (priority < self.priority) return;
                } else if (begins >= self.begins) return;
            }
            self.* = .{ .walker = number, .begins = begins, .near = near, .priority = priority };
        }
    };

    fn begin(self: *Doorway) void {
        self.were = self.inside;
        self.inside = @splat(0);
        self.entering = @splat(0);
        self.waiting = @splat(0);
        self.deep = @splat(0);
        self.next = @splat(.{});
        self.asked = @splat(never);
        self.front = @splat(std.math.inf(f32));
    }

    /// One at a time fits through, as far as those know who use it now.
    fn isNarrow(self: *const Doorway, now: u64) bool {
        return if (self.narrow_at) |last| now - last <= forget_after else false;
    }

    fn hasLanes(self: *const Doorway, now: u64) bool {
        return if (self.both_at) |last| now - last <= lanes_for else false;
    }

    fn isClosing(self: *const Doorway, now: u64) bool {
        const other = self.asked[self.toward ^ 1];
        const turn = @min(patience + patience_each * self.waiting[self.toward], most_patience);
        return other != never and now - @max(other, self.since) > turn;
    }

    fn isStalled(self: *const Doorway, toward: u1, now: u64) bool {
        return self.inside[toward] > 0 and now - self.moved_at[toward] > stalled_after;
    }

    /// Give it to the other direction when it is their turn.
    fn alternate(self: *Doorway, now: u64) void {
        const mine = self.toward;
        const theirs = mine ^ 1;
        if (self.inside[theirs] == 0) self.clears = false;
        if (self.isStalled(theirs, now)) self.clears = true;
        const waited = self.asked[theirs];
        if (waited == never) return;
        const first = waited < self.asked[mine] and self.since + 1 < self.asked[mine];
        const free = self.inside[mine] == 0 and (self.asked[mine] == never or self.isClosing(now) or first);
        const stalled = self.isStalled(mine, now);
        if (!free and !stalled) return;
        self.toward = theirs;
        self.since = now;
        self.moved_at = @splat(now);
        self.clears = stalled;
    }

    /// Whether another may go in now: as many at once as fit side by side.
    fn letsIn(self: *const Doorway, toward: u1, radius: f32) bool {
        const half = self.mouths[toward ^ 1].half;
        const abreast: u16 = if (half > radius * 2.2) 2 else 1;
        return self.entering[toward] < abreast;
    }

    /// How well a stretch of way fits this doorway when it goes to `toward`.
    fn fits(self: *const Doorway, stretch: *const Stretch, toward: u1, radius: f32) ?f32 {
        return fit(&self.mouths[toward ^ 1], &self.mouths[toward], stretch, radius);
    }

    /// Take over what somebody who goes to `toward` measured of it: it is as
    /// long as the longest way through it.
    fn learn(self: *Doorway, stretch: *const Stretch, toward: u1) void {
        const seen = if (stretch.mouths) |*mouths| mouths else return;
        for (seen, [2]u1{ toward ^ 1, toward }) |*mouth, end| {
            // Who stands in it does not see where it begins.
            if (end != toward and stretch.begins <= seen_from) continue;
            const own = &self.mouths[end];
            if (self.known[end] and own.before(mouth.place) < 0.05) continue;
            own.* = mouth.*;
            self.known[end] = true;
        }
    }

    /// Somebody who was let in is gone: out, or another way.
    fn letOut(self: *Doorway, toward: u1, now: u64) void {
        self.least[toward] = std.math.inf(f32);
        self.flows_at = now;
    }
};

/// Metres before a doorway a walker stops: room for those who come out, and for
/// those who come to it along the wall.
pub fn holdingDistance(walker: *const Walker) f32 {
    return walker.radius * 2 + 0.3;
}

/// Metres before a doorway a walker is called in: early enough not to slow down for it.
fn callingDistance(walker: *const Walker) f32 {
    const orders = &walker.orders;
    return holdingDistance(walker) + orders.speed * orders.speed / (2 * orders.acceleration) + 0.3;
}

pub const Doorways = struct {
    list: std.ArrayList(Doorway) = .empty,

    pub fn deinit(self: *Doorways, allocator: Allocator) void {
        self.list.deinit(allocator);
        self.* = undefined;
    }

    /// Whose turn it is where, for the state digest.
    pub fn digest(self: *const Doorways, hasher: *fold_mod.Hasher) void {
        for (self.list.items) |doorway| fold_mod.fold(hasher, doorway);
    }

    pub fn reset(self: *Doorways) void {
        self.list.clearRetainingCapacity();
    }

    /// Say who of `walkers` goes and who waits. `order` is the order they are
    /// asked in.
    pub fn arrange(self: *Doorways, allocator: Allocator, walkers: []Walker, order: []const u32, now: u64) Allocator.Error!void {
        for (self.list.items) |*door| door.begin();
        for (order) |number| {
            const walker = &walkers[number];
            const turnstile = &walker.turnstile;
            turnstile.held = false;
            turnstile.queues = false;
            turnstile.lane = false;
            turnstile.leaves = false;
            if (walker.stretch) |*stretch| {
                walker.exit = null;
                try self.meet(allocator, walker, number, stretch, now);
                continue;
            }
            if (turnstile.state == .goes) {
                walker.exit = .{ .gate = turnstile.gate, .end = turnstile.toward, .since = now };
                self.list.items[turnstile.gate].letOut(turnstile.toward, now);
            }
            turnstile.state = .none;
        }
        for (self.list.items) |*door| {
            if (door.used_at != now) continue;
            const both = (door.waiting[0] > 0 or door.inside[0] > 0) and (door.waiting[1] > 0 or door.inside[1] > 0);
            if (both) door.both_at = now;
            if (door.isNarrow(now)) door.alternate(now);
        }
        for (order) |number| {
            const walker = &walkers[number];
            if (walker.turnstile.state != .none) self.tell(walker, number, now) else if (walker.exit) |exit| {
                if (!self.leads(walker, &exit, now)) walker.exit = null;
            }
        }
    }

    /// Tell one walker what to do before a doorway.
    fn tell(self: *Doorways, walker: *Walker, number: u32, now: u64) void {
        const turnstile = &walker.turnstile;
        const door = &self.list.items[turnstile.gate];
        const toward = turnstile.toward;
        turnstile.mouth = door.mouths[toward ^ 1];
        turnstile.out = door.mouths[toward];
        const near = walker.stretch.?.begins <= queue_from;
        const narrow = door.isNarrow(now);
        const both = door.hasLanes(now) or walker.line.staysOut();
        if (turnstile.state == .goes) {
            turnstile.lane = near and !narrow and both;
            return;
        }
        if (!narrow and !both) return;
        // A narrow one has to be theirs, and empty of those who come the other way.
        const open = !narrow or (toward == door.toward and !door.isClosing(now) and door.inside[toward ^ 1] == 0);
        const next = &door.next[toward];
        const called = next.walker == number and (next.near or door.inside[toward] == 0);
        if (open and called and door.letsIn(toward, walker.radius)) {
            turnstile.state = .goes;
            turnstile.since = now;
            turnstile.lane = !narrow and both;
            door.inside[toward] += 1;
            door.entering[toward] += 1;
            return;
        }
        // From farther off it comes nearer first.
        if (!near) return;
        turnstile.moved_at = door.flows_at;
        if (narrow and both) {
            turnstile.held = true;
            walker.corner = manners.waitingPlace(&turnstile.mouth, holdingDistance(walker), walker.radius, if (turnstile.side == 0) 1 else turnstile.side);
            walker.away = search.flatDistance(walker.place, walker.corner);
            return;
        }
        turnstile.lane = !narrow;
        turnstile.queues = true;
    }

    /// Whether somebody who came out still has to walk clear of those who wait.
    fn leads(self: *Doorways, walker: *Walker, exit: *const Exit, now: u64) bool {
        const door = &self.list.items[exit.gate];
        const against = exit.end ^ 1;
        if (door.used_at != now or door.waiting[against] < many or now - exit.since > leaves_for) return false;
        const mouth = &door.mouths[exit.end];
        const before = mouth.before(walker.place);
        if (before > door.deep[against] + walker.radius or before < -2 or @abs(mouth.beside(walker.place)) > mouth.half + 2) return false;
        walker.turnstile.leaves = true;
        walker.turnstile.lane = !door.isNarrow(now);
        walker.turnstile.mouth = mouth.*;
        return true;
    }

    /// One walker and the doorway on its way.
    fn meet(self: *Doorways, allocator: Allocator, walker: *Walker, number: u32, stretch: *const Stretch, now: u64) Allocator.Error!void {
        const turnstile = &walker.turnstile;
        const place = try self.find(allocator, walker, stretch, now) orelse {
            if (turnstile.state == .goes) self.list.items[turnstile.gate].letOut(turnstile.toward, now);
            turnstile.* = .{};
            return;
        };
        const toward = place.toward;
        if (turnstile.state == .none or turnstile.gate != place.gate or turnstile.toward != toward) {
            if (turnstile.state == .goes) self.list.items[turnstile.gate].letOut(turnstile.toward, now);
            turnstile.* = .{ .state = .waits, .gate = place.gate, .toward = toward, .since = now };
        }
        const door = &self.list.items[place.gate];
        door.used_at = now;
        if (!stretch.tight) door.narrow_at = now;
        // Who is in it goes on, unless it belongs to the others and they are
        // in it as well: then it goes back out. So does who waits for the link
        // it leads to, for others come out here.
        const owns = !door.isNarrow(now) or toward == door.toward;
        const goes_on = stretch.begins <= walker.radius and (owns or (!door.clears and door.were[toward ^ 1] == 0));
        const stays_out = walker.line.staysOut();
        if (!stays_out and (goes_on or (owns and turnstile.state == .goes))) {
            turnstile.state = .goes;
            if (stretch.begins <= walker.radius) turnstile.entered = true;
            const before = !turnstile.entered;
            const patient = called_for + stretch.begins / @max(walker.orders.speed, 0.2) * 120;
            if (before and @as(f32, @floatFromInt(now - turnstile.since)) > patient) {
                // It could not get there: the next, please.
                turnstile.state = .waits;
                turnstile.since = now;
                return;
            }
            door.inside[toward] += 1;
            if (before) door.entering[toward] += 1;
            if (stretch.ends < door.front[toward]) {
                door.front[toward] = stretch.ends;
                door.moved_at[toward] = @max(walker.anchor_at, door.since);
            }
            if (stretch.ends < door.least[toward] - gets_on) {
                door.least[toward] = stretch.ends;
                door.flows_at = now;
            }
            return;
        }
        turnstile.state = .waits;
        turnstile.entered = false;
        if (stretch.begins > queue_from) {
            turnstile.since = now;
            return;
        }
        door.waiting[toward] += 1;
        door.deep[toward] = @max(door.deep[toward], stretch.begins);
        if (stays_out) {
            // It asks to go in once it is its turn at the link.
            turnstile.since = now;
            return;
        }
        door.asked[toward] = @min(door.asked[toward], turnstile.since);
        door.next[toward].offer(number, walker, stretch.begins);
    }

    const Place = struct { gate: u16, toward: u1 };

    /// The doorway a stretch of way is, and the end of it the way goes to. Null
    /// when there are too many: then it is open ground.
    fn find(self: *Doorways, allocator: Allocator, walker: *const Walker, stretch: *const Stretch, now: u64) Allocator.Error!?Place {
        const turnstile = &walker.turnstile;
        if (turnstile.state == .goes and turnstile.gate < self.list.items.len) {
            const door = &self.list.items[turnstile.gate];
            if (now - door.used_at <= forget_after) {
                if (door.fits(stretch, turnstile.toward, walker.radius) != null) return .{ .gate = turnstile.gate, .toward = turnstile.toward };
                if (stretch.begins <= seen_from) for ([2]u1{ turnstile.toward, turnstile.toward ^ 1 }) |end| {
                    if (door.mouths[end].endsHere(stretch)) return .{ .gate = turnstile.gate, .toward = end };
                };
            }
        }
        var best: ?Place = null;
        var least = std.math.inf(f32);
        for (self.list.items, 0..) |*door, number| {
            if (now - door.used_at > forget_after) continue;
            for ([_]u1{ 0, 1 }) |toward| {
                const off = door.fits(stretch, toward, walker.radius) orelse continue;
                if (off >= least) continue;
                least = off;
                best = .{ .gate = @intCast(number), .toward = toward };
            }
        }
        if (best) |place| {
            self.list.items[place.gate].learn(stretch, place.toward);
            return place;
        }
        const made: Doorway = .{
            .mouths = stretch.mouths orelse guess(stretch, walker.radius),
            .known = .{ stretch.mouths != null and stretch.begins > seen_from, stretch.mouths != null },
            .narrow_at = if (stretch.tight) null else now,
            .since = now,
            .moved_at = @splat(now),
            .used_at = now,
            .flows_at = now,
        };
        for (self.list.items, 0..) |*door, number| {
            if (now - door.used_at <= forget_after) continue;
            door.* = made;
            return .{ .gate = @intCast(number), .toward = 1 };
        }
        if (self.list.items.len == most_doorways) return null;
        try self.list.append(allocator, made);
        return .{ .gate = @intCast(self.list.items.len - 1), .toward = 1 };
    }
};

/// The ends of a stretch nobody could measure, as good as its way tells.
fn guess(stretch: *const Stretch, radius: f32) [2]Mouth {
    const enters = stretch.enters;
    const leaves = stretch.leaves;
    return .{
        .{ .place = .{ stretch.first[0] - enters[0] * radius, stretch.first[1], stretch.first[2] - enters[1] * radius }, .into = enters, .half = radius },
        .{ .place = .{ stretch.last[0] + leaves[0] * radius, stretch.last[1], stretch.last[2] + leaves[1] * radius }, .into = -leaves, .half = radius },
    };
}

test {
    _ = @import("doorways_tests.zig");
}
