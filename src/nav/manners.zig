//! How a walker goes among others before anybody is near enough to bump into
//! (docs/NAVIGATION.md → "In a crowd").
//!
//! Avoidance only looks at how two move now, and in a crowd that is not enough:
//! everybody pushes for the same door, those behind drift along the wall, and
//! two streams that meet lock into each other. Three habits people have undo
//! that. Whoever walks behind somebody who can't get on stops behind them
//! instead of going round. Who meets somebody keeps to the right. And who has
//! to wait at a door waits beside it, so that those who come out can.
const std = @import("std");
const avoid = @import("avoid.zig");
const others_mod = @import("others.zig");
const search = @import("search.zig");
const doorways = @import("doorways.zig");
const sharing = @import("sharing.zig");
const walker_mod = @import("walker.zig");

const Pair = avoid.Pair;
const Walker = walker_mod.Walker;
const Near = others_mod.Near;

/// Two who go to corners this near to each other want the same way.
const same_corner: f32 = 1;
/// Somebody this far to the side, in both radii together, is in front of it,
/// and somebody coming this far to the side comes towards it.
const in_front: f32 = 0.9;
const towards: f32 = 1.6;
/// It closes up to whoever it queues behind at this many metres a second for
/// each metre between them, and leaves this gap.
const closing: f32 = 4;
const queue_gap: f32 = 0.05;
/// How far it turns to the right at most, as a part of the way ahead, and how
/// many metres off it begins, beside a second of its own way.
const keeps_right: f32 = 1.5;
const notices: f32 = 2;
/// Metres to the right that have to be free for that.
const side_step: f32 = 0.1;
/// Slower than this, in metres a second, a body stands.
const standing_still: f32 = 0.2;
/// Ticks somebody can't get on after which those who stand about let it by, and
/// those who matter more than it.
const lets_by: u16 = 10;
const lets_by_lesser: u16 = 30;
/// Metres before somebody with the right of way that are kept clear, as far as
/// their next corner, and the room beside the two bodies.
const aside_ahead: f32 = 1;
const aside_room: f32 = 0.12;
/// Seconds it looks ahead beside somebody who hardly moves, and past a corner.
const beside_slow: f32 = 0.4;
const past_corner: f32 = 0.15;

/// Whether a body that nobody steers stands, by how fast it moves.
pub fn stands(velocity: Pair) bool {
    return avoid.lengthOf(velocity) <= standing_still;
}

/// To the right of a direction, with x to the right and z towards the viewer.
pub fn rightOf(pair: Pair) Pair {
    return .{ -pair[1], pair[0] };
}

fn times(pair: Pair, factor: f32) Pair {
    return pair * @as(Pair, @splat(factor));
}

/// True for somebody who wants to get on and does not.
fn isHindered(walker: *const Walker) bool {
    if (walker.turnstile.held or walker.line.waits() or walker.state == .arrived) return true;
    const wanted = avoid.lengthOf(walker.aim);
    return wanted > 0.1 and avoid.lengthOf(walker.velocity) < wanted * 0.5;
}

/// Seconds ahead a walker keeps clear of another. Past its next corner it goes
/// another way than now, and beside somebody who hardly moves it only needs
/// the time to turn aside.
pub fn horizonFor(self: *const Walker, velocity: Pair, longest: f32) f32 {
    const speed = @max(avoid.lengthOf(self.velocity), self.orders.speed * 0.5);
    var time = @min(longest, self.away / @max(speed, 0.1) + past_corner);
    if (avoid.lengthOf(velocity) < 0.6) time = @min(time, beside_slow);
    return @max(time, 0.2);
}

/// Of two who want the same way, whether `one` is the farther along it.
pub fn isBefore(one: *const Walker, other: *const Walker) bool {
    var mine = one.away;
    var theirs = other.away;
    if (sameDoorway(one, other)) {
        mine = one.stretch.?.ends;
        theirs = other.stretch.?.ends;
    }
    if (mine != theirs) return mine < theirs;
    return one.entity < other.entity;
}

/// Two who want the same way: through one doorway, or round one corner.
pub fn sameWay(one: *const Walker, other: *const Walker) bool {
    return sameDoorway(one, other) or search.distance(one.corner, other.corner) < same_corner;
}

fn sameDoorway(one: *const Walker, other: *const Walker) bool {
    const mine = &one.turnstile;
    const theirs = &other.turnstile;
    return one.stretch != null and other.stretch != null and mine.state != .none and theirs.state != .none and
        mine.gate == theirs.gate and mine.toward == theirs.toward;
}

/// The velocity `aim` a walker would have alone, as it is among those near it.
/// `behind` becomes the walker it queues behind, when that one keeps it from
/// getting on.
pub fn bend(self: *const Walker, view: *const walker_mod.View, aim: Pair, near: []const Near, walkers: []const Walker, behind: *u32) Pair {
    const wanted = avoid.lengthOf(aim);
    if (wanted < 0.05) return aim;
    var ahead_way = times(aim, 1 / wanted);
    if (roundOf(self, view, ahead_way, near, walkers)) |way| ahead_way = way;
    var fast = wanted;
    var right: f32 = 0;
    for (near) |*one| {
        const mark = one.mark;
        const gap: Pair = .{ mark.place[0] - self.place[0], mark.place[2] - self.place[2] };
        const ahead = avoid.dot(gap, ahead_way);
        if (ahead <= 0) continue;
        const aside = @abs(avoid.dot(gap, rightOf(ahead_way)));
        const distance = @sqrt(one.distance);
        const room = self.radius + mark.radius;
        const them: ?*const Walker = if (mark.walker == others_mod.no_walker) null else &walkers[mark.walker];
        // Who matters less finds the way round by itself.
        if (them) |walker| if (walker.orders.priority < self.orders.priority) continue;
        const their_way = if (them) |walker| walker.aim else mark.velocity;
        const theirs = avoid.lengthOf(their_way);
        if (theirs > 0.1 and avoid.dot(their_way, ahead_way) < -0.3 * theirs) {
            // Who gets on a link first leaves it to the other one.
            if (them) |walker| if (sharing.boardsBefore(self, walker) orelse false) continue;
            if (aside < room * towards) right = @max(right, 1 - (distance - room) / (notices + wanted));
            continue;
        }
        const walker = them orelse continue;
        // Who was called in goes past those who were not.
        if (self.turnstile.state == .goes and walker.turnstile.state != .goes) continue;
        if (aside > room * in_front or !sameWay(self, walker) or !isBefore(walker, self) or !isHindered(walker)) continue;
        const along = @max(avoid.dot(mark.velocity, ahead_way), 0);
        const most = along + @max(distance - room - queue_gap, 0) * closing;
        if (most >= fast) continue;
        fast = most;
        if (most < wanted * 0.5) behind.* = mark.walker;
    }
    if (right > 0) {
        const way = ahead_way + times(rightOf(ahead_way), @min(right, 1) * keeps_right);
        const turned = times(way, 1 / avoid.lengthOf(way));
        // Not into the wall: at the edge of an opening that leads past it.
        const place = [3]f32{ self.place[0] + turned[0] * side_step, self.place[1], self.place[2] + turned[1] * side_step };
        if (search.sight(view.mesh, view.filter, self.spot, place) >= 1) ahead_way = turned;
    }
    return times(ahead_way, fast);
}

/// The way round the first body that stands on the way `ahead`, or null when
/// none does. Avoidance turns aside from a body a little to one side; right in
/// front of one it has no side to turn to, and stops.
fn roundOf(self: *const Walker, view: *const walker_mod.View, ahead: Pair, near: []const Near, walkers: []const Walker) ?Pair {
    const right = rightOf(ahead);
    for (near) |*one| {
        const mark = one.mark;
        if (!stands(mark.velocity)) continue;
        if (mark.walker != others_mod.no_walker) {
            const them = &walkers[mark.walker];
            // One that is halted neither makes way nor comes to rest elsewhere.
            if (!them.isHalted()) {
                if (!them.isStanding() or walker_mod.sharePlace(self, them)) continue;
                if (them.orders.priority < self.orders.priority) continue;
            }
        }
        if (self.goal) |*goal| if (goal.target == mark.entity) continue;
        const gap: Pair = .{ mark.place[0] - self.place[0], mark.place[2] - self.place[2] };
        const along = avoid.dot(gap, ahead);
        const room = self.radius + mark.radius;
        // Behind its next corner somebody is not in the way.
        if (along <= 0 or along > @min(self.away, room + notices)) continue;
        const beside = avoid.dot(gap, right);
        if (@abs(beside) >= room) continue;
        // On the side it is nearer to, the right one when it is right in front.
        const own: f32 = if (beside > 0.02) -1 else 1;
        for ([_]f32{ own, -own }) |side| {
            const past = gap + times(right, side * (room + aside_room));
            const length = avoid.lengthOf(past);
            const place = [3]f32{ self.place[0] + past[0], self.place[1], self.place[2] + past[1] };
            if (search.sight(view.mesh, view.filter, self.spot, place) >= 1) return times(past, 1 / length);
        }
        return null;
    }
    return null;
}

/// Of two of whom one waits for a link or a doorway and the other one does not,
/// or who get on a link one after the other, whether `one` goes first, however
/// much either matters. Null for all others.
pub fn hasTurnBefore(one: *const Walker, other: *const Walker) ?bool {
    if (sharing.boardsBefore(one, other)) |first| return first;
    // Who does not wait for a link may have just got off it.
    if (one.line.waits() != other.line.waits()) return other.line.waits();
    const mine = &one.turnstile;
    const theirs = &other.turnstile;
    if (mine.state == .none or theirs.state == .none or mine.gate != theirs.gate or mine.state == theirs.state) return null;
    return mine.state == .goes;
}

/// Whether a walker steps out of the way another wants to go: of one whose turn
/// it is where this one waits; of one that matters more; of one ahead of it in
/// the doorway; and, standing about, of one who can't get by, whoever that is.
fn makesWayFor(self: *const Walker, them: *const Walker) bool {
    // Who is followed is not in the way, and before a link who is not next
    // steps back instead (`Walker.steer`).
    if (them.goal) |*goal| if (goal.target == self.entity) return false;
    if (sharing.boardsBefore(self, them) != null) return false;
    if (hasTurnBefore(self, them)) |first| return !first and them.state != .crossing;
    if (them.orders.priority > self.orders.priority) return !them.isStanding();
    const stands_about = self.isStanding() and !them.isStanding() and !walker_mod.sharePlace(self, them);
    if (them.orders.priority < self.orders.priority) return stands_about and them.slow > lets_by_lesser;
    const theirs = &them.turnstile;
    const mine = &self.turnstile;
    if (theirs.state == .goes and mine.state != .none and mine.gate == theirs.gate) {
        // Of two who were called in, one from either side, each has its lane.
        return mine.toward == theirs.toward and isBefore(them, self);
    }
    return stands_about and them.slow > lets_by;
}

/// The velocity at which a walker that wants to go at `aim` steps aside for
/// somebody with the right of way, or null when nobody needs it to. Avoidance
/// goes by how fast others move, and one who is held up hardly does: that
/// somebody stands in their way only shows in where they want to go.
pub fn asideFor(self: *const Walker, aim: Pair, near: []const Near, walkers: []const Walker) ?Pair {
    for (near) |*one| {
        const mark = one.mark;
        if (mark.walker == others_mod.no_walker) continue;
        const them = &walkers[mark.walker];
        if (!makesWayFor(self, them)) continue;
        const speed = avoid.lengthOf(them.aim);
        if (speed < 0.3) continue;
        const their_way = times(them.aim, 1 / speed);
        const gap: Pair = .{ self.place[0] - mark.place[0], self.place[2] - mark.place[2] };
        const ahead = avoid.dot(gap, their_way);
        const room = self.radius + mark.radius;
        if (ahead < 0 or ahead > room + @min(them.away, aside_ahead)) continue;
        const beside = avoid.dot(gap, rightOf(their_way));
        const missing = room + aside_room - @abs(beside);
        if (missing <= 0) continue;
        const side: f32 = if (beside >= 0) 1 else -1;
        const step = times(rightOf(their_way), side * @min(missing * 6, @min(self.orders.speed, 1.5)));
        // It does not wait for who matters more to get by, or for who comes out
        // of a corridor behind it: on a walkway for one there is no room to, and
        // they go on behind it.
        const goes_on = them.orders.priority != self.orders.priority or self.line.staysOut();
        const on = if (goes_on) @max(avoid.dot(aim, their_way), 0) else 0;
        return step + times(their_way, on);
    }
    return null;
}

/// How far a crowd of `count` reaches from the place they were all sent to,
/// when most of them came from one side.
pub fn crowdRadius(count: usize, radius: f32) f32 {
    // Bodies that came to stand by themselves cover two thirds of the ground.
    return 1.5 * radius * @sqrt(@as(f32, @floatFromInt(count)) * 1.5);
}

/// Where a walker waits for a doorway: a little before it and to one side.
pub fn waitingPlace(mouth: *const doorways.Mouth, hold: f32, radius: f32, side: f32) [3]f32 {
    const right = rightOf(mouth.into);
    const beside = laneOf(radius) * side;
    return .{
        mouth.place[0] - mouth.into[0] * hold + right[0] * beside,
        mouth.place[1],
        mouth.place[2] - mouth.into[1] * hold + right[1] * beside,
    };
}

/// Metres before a doorway that those who come out have a lane to themselves.
pub const lane_length: f32 = 5;

/// Half the way those who come out of a doorway have to themselves, and a body.
pub fn laneOf(radius: f32) f32 {
    return radius * 2 + 0.15;
}
