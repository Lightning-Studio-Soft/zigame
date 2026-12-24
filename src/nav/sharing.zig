//! Who goes first over a link with room for one way only
//! (docs/NAVIGATION.md → "Links"). Two who meet in the middle of a ladder can
//! neither pass each other nor turn round, and two who jump towards each other
//! over one gap meet in the air.
//!
//! So whoever comes to a link that somebody is on the other way waits a step
//! before it, and lets them by when they get off. Those who go the same way
//! follow each other, on a ladder a body's height apart, until somebody on the
//! other side has waited long enough: that one is next, whoever else comes.
//!
//! In a corridor for one nobody can step aside either. Where who goes first
//! comes out through one, the others wait before that, and whoever is in it
//! already goes first, for as long as the way to the link takes and a few
//! seconds more.
//!
//! Of those who want to get on at one end the nearest goes first. When anybody
//! behind it may go, so may it: it stands in the way of that one, and if the two
//! ends waited for each other nobody would ever get on.
const sparse_set = @import("../ecs/sparse_set.zig");
const avoid = @import("avoid.zig");
const Crossing = @import("crossing.zig").Crossing;
const doorways = @import("doorways.zig");
const link_mod = @import("link.zig");
const manners = @import("manners.zig");
const search = @import("search.zig");
const walker_mod = @import("walker.zig");

const Entity = sparse_set.Entity;
const Pair = avoid.Pair;
const Walker = walker_mod.Walker;
const View = walker_mod.View;
const never = walker_mod.never;

/// Ticks somebody lets those from the other side go first, and how many a link
/// that is free then is kept for it, beside twice the time its way there takes.
const patience: u64 = 240;
const kept_for: u64 = 60;
const longest_way: f32 = 3600;
/// Ticks somebody who went into the narrow stretch goes first, beside twice the
/// time its way to the link takes. Who is not on by then can't get there: it
/// stands before somebody who waits for it, or comes back out of there.
const longest_claim: u64 = 300;
/// Seconds those who come from the other side wait for somebody who got off and
/// only stands about there.
const longest_leave: f32 = 2;
/// Metres before the place it waits at from which on it is in line.
const line_from: f32 = 2;
/// Metres left free beside the two bodies, and how much nearer it may stand
/// before it steps back.
const beside: f32 = 0.2;
const slack: f32 = 0.15;
/// Metres a second at which it steps back.
const steps_back: f32 = 1.5;
/// Metres left free on a ladder between one body and the next, over its head
/// and, at the upper end, beside it.
const between: f32 = 0.1;

/// True for a link two can't pass each other on. Through an open door the
/// ground goes on, and for how many a lift has room is the game's business.
fn isNarrow(kind: link_mod.Kind) bool {
    return switch (kind) {
        .jump, .drop, .climb, .ladder => true,
        .door, .custom => false,
    };
}

/// A walker's place in the line before a link.
pub const Line = struct {
    /// Where the link begins and where it ends, the way this one takes it.
    from: [3]f32 = .{ 0, 0, 0 },
    to: [3]f32 = .{ 0, 0, 0 },
    /// The tick it came into line, or `never`.
    since: u64 = never,
    /// Now that the link is its to take, the last tick it is kept for it;
    /// `never` while it waits.
    until: u64 = never,
    /// The last tick those it waits for could get on.
    moved_at: u64 = 0,
    /// The place it waits at is before the narrow stretch that leads to the link.
    outside: bool = false,
    /// The tick it went into that stretch, or `never`: past the last place to
    /// wait at.
    inside: u64 = never,
    /// The last tick in which it goes first for being in there.
    first_until: u64 = 0,
    /// The last corner of its way before the link, or where it is.
    before: [3]f32 = .{ 0, 0, 0 },

    pub fn waits(self: *const Line) bool {
        return self.since != never and self.until == never;
    }

    /// Whether it does not go into that stretch yet, and comes out of it again.
    pub fn staysOut(self: *const Line) bool {
        return self.waits() and self.outside;
    }

    /// Whether it goes before those who would come out by that stretch. Not once
    /// it waits itself: then it is on its way out.
    fn claims(self: *const Line, now: u64) bool {
        return self.inside != never and now <= self.first_until and !self.waits();
    }

    /// The way the link leads over the ground, of length one, or none where it
    /// goes straight up.
    pub fn along(self: *const Line) Pair {
        const way: Pair = .{ self.to[0] - self.from[0], self.to[2] - self.from[2] };
        const length = avoid.lengthOf(way);
        return if (length > 0.1) way * @as(Pair, @splat(1 / length)) else .{ 0, 0 };
    }
};

/// The link a walker comes to next.
pub const Ahead = struct {
    link: *const link_mod.Link,
    backwards: bool,
    /// Metres of way to where it begins, and the last corner before that.
    way: f32,
    before: [3]f32,
};

/// The link a walker has just got off, until it is well clear of its end and out
/// of the corridor that begins there; null when others can pass it there anyway.
pub fn gotOff(crossing: *const Crossing) ?Crossing {
    if (!isNarrow(crossing.kind)) return null;
    var over = crossing.*;
    over.time = 0;
    return over;
}

/// One tick on from there: whether it is still so near that somebody who comes
/// running can drive it back to where the next one gets on or off.
pub fn stillLeaves(walker: *const Walker, over: *Crossing, dt: f32) bool {
    if (manners.stands(walker.velocity)) over.time += dt;
    if (walker.isStanding()) return false;
    return isInside(walker) or search.distance(walker.place, over.to) < 2 * clearOfAnEnd(walker);
}

/// Whether a walker is in a doorway or corridor where nobody can pass it.
fn isInside(walker: *const Walker) bool {
    const stretch = if (walker.stretch) |*found| found else return false;
    return !stretch.tight and stretch.begins <= walker.radius;
}

/// Metres from a link's end at which a walker leaves room to get on and off there.
fn clearOfAnEnd(walker: *const Walker) f32 {
    return 2 * walker.radius + beside;
}

/// Whether a way goes on past a link to the side another one comes from.
fn leadsBack(before: [3]f32, start: [3]f32, onward: [3]f32) bool {
    const back: Pair = .{ before[0] - start[0], before[2] - start[2] };
    return avoid.dot(back, .{ onward[0] - start[0], onward[2] - start[2] }) > 0;
}

/// Somebody who is on a link, in line for one or in the narrow stretch that
/// leads there, as everybody sees them for one tick.
pub const User = struct {
    entity: Entity,
    radius: f32,
    height: f32,
    from: [3]f32,
    to: [3]f32,
    /// The last corner of its way before that, and the first one past it.
    before: [3]f32,
    onward: [3]f32,
    /// It is on the link; else the ticks it came into line and into the narrow
    /// stretch, or `never`.
    on: bool,
    since: u64,
    inside: u64,
    /// It got off the link and is on its way out through a corridor for one.
    comes_out: bool = false,
    /// It got off and has stood at the end of it for too long: only who follows
    /// it down a ladder still waits for that, or it would climb onto its head.
    stands_about: bool = false,
    /// Where it is, and how far along a ladder that is (`progress`).
    place: [3]f32,
    gone: f32 = 0,
    /// False for one who was told to stay where it is.
    moves: bool,

    /// Null for who is about something else, and for who avoids nobody: that
    /// one nobody makes way for.
    pub fn of(walker: *const Walker, now: u64) ?User {
        if (!walker.orders.avoid) return null;
        const line = &walker.line;
        // Who can't get on in there is not waited for.
        const claims = line.claims(now) and now - walker.anchor_at < patience;
        var user: User = .{
            .entity = walker.entity,
            .radius = walker.radius,
            .height = walker.height,
            .from = line.from,
            .to = line.to,
            .before = line.before,
            .onward = walker.onward,
            .on = false,
            .since = line.since,
            .inside = if (claims) line.inside else never,
            .place = walker.place,
            .moves = walker.orders.speed > 0,
        };
        const in_line = user.since != never or user.inside != never;
        const crossing = if (walker.crossing) |*own| own else crossing: {
            const over = if (walker.over) |*own| own else return if (in_line) user else null;
            const at_its_end = search.distance(walker.place, over.to) < clearOfAnEnd(walker);
            user.stands_about = over.time >= longest_leave;
            if (at_its_end and !(user.stands_about and in_line)) break :crossing over;
            if (in_line) return user;
            if (user.stands_about or !isInside(walker)) return null;
            user.comes_out = true;
            user.from = over.start;
            user.to = over.to;
            user.onward = over.onward;
            return user;
        };
        if (!isNarrow(crossing.kind)) return null;
        user.on = true;
        user.from = crossing.start;
        user.to = crossing.to;
        user.onward = crossing.onward;
        if (walker.crossing != null) {
            user.gone = progress(crossing, walker.place);
            return user;
        }
        user.gone = progress(crossing, crossing.to) + search.flatDistance(crossing.to, walker.place);
        return user;
    }

    /// How far the two ends of its link are from two places, the farther one.
    fn off(self: *const User, from: [3]f32, to: [3]f32) f32 {
        return @max(search.distance(self.from, from), search.distance(self.to, to));
    }

    /// Whether it goes the other way over the same link, or over one so near to
    /// it that the two bodies would meet. A short link has both ends near both.
    fn comesTowards(self: *const User, from: [3]f32, to: [3]f32, radius: f32) bool {
        const reversed = self.off(to, from);
        return reversed < self.radius + radius and reversed < self.off(from, to);
    }

    fn goesAlong(self: *const User, from: [3]f32, to: [3]f32, radius: f32) bool {
        const same = self.off(from, to);
        return same < self.radius + radius and same <= self.off(to, from);
    }
};

/// Since when somebody may go first, and who.
const Right = struct {
    since: u64 = never,
    entity: Entity = 0,

    fn isBefore(self: Right, other: Right) bool {
        return self.since < other.since or (self.since == other.since and self.entity < other.entity);
    }
};

/// What a walker goes by against those at the other end of a link: what it may
/// do itself, or somebody behind it at its own end.
const Side = struct {
    /// In the narrow stretch that leads there, and the last corner before the link.
    inside: Right = .{},
    before: [3]f32,
    waits: Right,

    fn of(walker: *const Walker, line: *const Line, view: *const View) Side {
        var side: Side = .{ .before = line.before, .waits = .{ .since = line.since, .entity = walker.entity } };
        if (line.claims(view.now)) side.inside = .{ .since = line.inside, .entity = walker.entity };
        const own = search.flatDistance(walker.place, line.from);
        for (view.users) |*user| {
            if (user.on or !user.moves or user.entity == walker.entity or !user.goesAlong(line.from, line.to, walker.radius)) continue;
            const theirs = search.flatDistance(user.place, line.from);
            if (theirs < own or (theirs == own and user.entity < walker.entity)) continue;
            const inside: Right = .{ .since = user.inside, .entity = user.entity };
            if (inside.isBefore(side.inside)) {
                side.inside = inside;
                side.before = user.before;
            }
            const waits: Right = .{ .since = user.since, .entity = user.entity };
            if (waits.isBefore(side.waits)) side.waits = waits;
        }
        return side;
    }
};

/// Whether a walker is about to get on the link that its way leads to next.
pub fn isAboutTo(walker: *const Walker) bool {
    return walker.orders.speed > 0 and walker.away < clearOfAnEnd(walker) + line_from;
}

/// Whether two bodies want to stand in one place: where the links of both begin.
fn isOnePlace(one: [3]f32, other: [3]f32, first: *const Walker, second: *const Walker) bool {
    return search.distance(one, other) <= (first.radius + second.radius) / 2;
}

/// Of two who are about to get on at one place, whether `one` goes first: it is
/// nearer. Null for all others.
///
/// A link is taken from the very place where it begins. Two who press for that
/// from two sides stop as they touch, neither of them on it, and avoidance never
/// pushes one of them away: it goes by how they move, and both stand.
pub fn boardsBefore(one: *const Walker, other: *const Walker) ?bool {
    if (one.boards == null or other.boards == null or !isOnePlace(one.corner, other.corner, one, other)) return null;
    return manners.isBefore(one, other);
}

/// The metres a walker keeps from there while the other one gets on, or null
/// when it is not in the way of that.
pub fn roomToBoard(walker: *const Walker, first: *const Walker) ?f32 {
    const room = walker.radius + first.radius + beside;
    if (first.crossing) |*crossing| {
        const stays = switch (crossing.kind) {
            // On its lowest rungs, before a door that opens, or waiting for the lift.
            .ladder, .door, .custom => search.distance(first.place, crossing.start) < room,
            .jump, .drop, .climb => false,
        };
        return if (stays and isOnePlace(crossing.start, walker.corner, first, walker)) room else null;
    }
    if (!(boardsBefore(first, walker) orelse return null)) return null;
    // Over a gap one follows close behind the other. Before a ladder that only
    // crowds the place: there it has to wait in any case.
    return if (first.boards.?.isRun() and walker.away >= room) null else room;
}

/// The metres of way a walker keeps from the link it comes to because others go
/// first, or null when it is its to take. `was` is its place in line a tick ago,
/// which it keeps.
pub fn roomBefore(walker: *Walker, was: *const Line, view: *const View, ahead: *const Ahead) ?f32 {
    // Who was told to stand where it is has no turn that others wait for.
    if (!isNarrow(ahead.link.kind) or !walker.orders.avoid or walker.orders.speed == 0) return null;
    const from = ahead.link.start(ahead.backwards);
    const to = ahead.link.end(ahead.backwards);
    const known = was.since != never or was.inside != never;
    const same = known and search.distance(was.from, from) < 0.5 and search.distance(was.to, to) < 0.5;
    var line: Line = if (same) was.* else .{ .from = from, .to = to };
    line.before = ahead.before;
    line.inside = insideSince(walker, &line, ahead, view.now);
    if (line.inside == view.now) line.first_until = view.now + longest_claim + twiceTheWay(walker, ahead, view.dt);
    const first = firstOf(walker, &line, view, ahead) orelse {
        // Its turn. Who does not get there in time has to wait for another one.
        if (line.since != never and line.until == never) line.until = view.now + kept_for + twiceTheWay(walker, ahead, view.dt);
        if (line.until != never and view.now > line.until) {
            line.since = never;
            line.until = never;
        }
        if (line.since != never or line.inside != never) walker.line = line;
        return null;
    };
    const room = walker.radius + first.radius + beside;
    line.outside = comesOutThrough(first, walker, ahead);
    const off = if (line.outside) walker.stretch.?.begins - doorways.queue_from else ahead.way - room - line_from;
    if (off > 0) return room;
    if (line.since == never) line.since = view.now;
    line.until = never;
    if (first.moves) line.moved_at = view.now;
    walker.line = line;
    return room;
}

/// Twice the ticks a walker's way to the link takes.
fn twiceTheWay(walker: *const Walker, ahead: *const Ahead, dt: f32) u64 {
    return @intFromFloat(@min(2 * ahead.way / walker.orders.speed / dt, longest_way));
}

/// Whether the doorway or corridor ahead of a walker leads to the link, with no
/// room between the two for it and somebody `radius` wide to pass each other.
fn leadsThere(walker: *const Walker, ahead: *const Ahead, radius: f32) bool {
    const stretch = if (walker.stretch) |*found| found else return false;
    return !stretch.tight and ahead.way - stretch.ends <= walker.radius + 3 * radius + beside;
}

/// Since when a walker has been in there, or behind it, where the link begins.
fn insideSince(walker: *const Walker, line: *const Line, ahead: *const Ahead, now: u64) u64 {
    const stretch = if (walker.stretch) |*found| found else return line.inside;
    if (stretch.tight) return line.inside;
    if (stretch.begins > walker.radius or !leadsThere(walker, ahead, walker.radius)) return never;
    return @min(line.inside, now);
}

/// Whether somebody comes out through the narrow stretch that leads a walker to
/// the link, and finds no room to pass it between the two.
fn comesOutThrough(first: *const User, walker: *const Walker, ahead: *const Ahead) bool {
    return leadsThere(walker, ahead, first.radius) and leadsBack(ahead.before, ahead.link.start(ahead.backwards), first.onward);
}

/// Whether somebody comes out through the corridor that leads a walker to the
/// link, before that or in it.
fn isMetInside(user: *const User, walker: *const Walker, line: *const Line, ahead: *const Ahead) bool {
    if (line.inside == never and !leadsThere(walker, ahead, user.radius)) return false;
    return leadsBack(ahead.before, ahead.link.start(ahead.backwards), user.onward);
}

/// Whoever goes before a walker: somebody who comes towards it over the link,
/// or is to do so first.
fn firstOf(walker: *const Walker, line: *const Line, view: *const View, ahead: *const Ahead) ?*const User {
    var first: ?*const User = null;
    const side: Side = .of(walker, line, view);
    for (view.users) |*user| {
        // One that turns round at the end of a link does not wait for itself.
        if (user.entity == walker.entity or !user.comesTowards(line.from, line.to, walker.radius)) continue;
        if ((user.on and !user.stands_about) or (user.comes_out and isMetInside(user, walker, line, ahead))) {
            // Behind somebody who stays there nobody else gets on either.
            if (!user.moves) return user;
            first = user;
        } else if (first == null and goesBefore(user, walker, line, &side, view.now)) first = user;
    }
    return first;
}

/// Of two before the two ends of a link, whether `user` goes over it before the
/// walker: it is where neither could let the other one out, and has been for
/// longer than anybody on the walker's side; or, with nobody there, it has
/// waited long enough, and longer than all of those.
fn goesBefore(user: *const User, walker: *const Walker, line: *const Line, side: *const Side, now: u64) bool {
    const theirs = user.inside != never and leadsBack(user.before, user.from, walker.onward);
    const own = side.inside.since != never and leadsBack(side.before, line.from, user.onward);
    if (theirs != own) return theirs;
    if (own) return Right.isBefore(.{ .since = user.inside, .entity = user.entity }, side.inside);
    if (user.since == never or now - user.since < patience) return false;
    return Right.isBefore(.{ .since = user.since, .entity = user.entity }, side.waits);
}

/// How a walker that is so many metres too near to a link wants to walk:
/// straight away from it, or, round a corner from it, away from that.
pub fn stepBack(walker: *const Walker, missing: f32) Pair {
    if (missing < slack) return .{ 0, 0 };
    var lead = walker.line.along();
    if (avoid.lengthOf(lead) == 0 or search.flatDistance(walker.corner, walker.line.from) > 0.01) {
        const to: Pair = .{ walker.corner[0] - walker.place[0], walker.corner[2] - walker.place[2] };
        lead = to * @as(Pair, @splat(1 / @max(avoid.lengthOf(to), 0.01)));
    }
    return lead * @as(Pair, @splat(-@min(missing * 6, @min(walker.orders.speed, steps_back))));
}

/// Whether somebody got on at the other end in the very tick a walker takes a link.
pub fn isMet(walker: *const Walker, link: *const link_mod.Link, backwards: bool, walkers: []const Walker, order: []const u32, now: u64) bool {
    if (!isNarrow(link.kind) or !walker.orders.avoid) return false;
    for (order) |number| {
        if (walkers[number].crossing == null) continue;
        const user = User.of(&walkers[number], now) orelse continue;
        if (user.comesTowards(link.start(backwards), link.end(backwards), walker.radius)) return true;
    }
    return false;
}

/// Whether a walker on a ladder holds on because it would run into the one
/// ahead: less than a body's height is between them, and that one is not yet
/// clear of the ladder at its upper end, or has not begun to climb down.
pub fn holdsOn(walker: *const Walker, users: []const User) bool {
    const crossing = if (walker.crossing) |*own| own else return false;
    if (crossing.kind != .ladder or !walker.orders.avoid) return false;
    const own = progress(crossing, walker.place);
    for (users) |*user| {
        if (!user.on or user.entity == walker.entity or !user.goesAlong(crossing.start, crossing.to, walker.radius)) continue;
        if (user.gone < own or (user.gone == own and user.entity > walker.entity)) continue;
        const above = @abs(user.place[1] - walker.place[1]) - @max(walker.height, user.height);
        const aside = search.flatDistance(user.place, walker.place) - walker.radius - user.radius;
        if (above < between and aside < between) return true;
    }
    return false;
}

/// How far along a ladder somebody is, in metres, to tell who of two who go the
/// same way is ahead: up it and then off at the top, or out at the top and then
/// down. It is counted from the lower end.
fn progress(crossing: *const Crossing, place: [3]f32) f32 {
    const up = crossing.to[1] >= crossing.from[1];
    const low = if (up) crossing.from else crossing.to;
    const metres = @abs(place[1] - low[1]) + search.flatDistance(low, place);
    return if (up) metres else -metres;
}

test {
    _ = @import("sharing_tests.zig");
}
