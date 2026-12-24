//! Where a way ends for somebody who is sent to a place (docs/NAVIGATION.md →
//! "Paths"): on the ground nearest to it that it can be seen from, on whichever
//! side of it takes least to get to.
const std = @import("std");
const mesh_mod = @import("mesh.zig");
const search = @import("search.zig");
const Sources = @import("sources.zig").Sources;

const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const Mesh = mesh_mod.Mesh;
const Found = Mesh.Around.Found;
const Ref = mesh_mod.Ref;
const Spot = mesh_mod.Spot;
const distance = search.distance;
const flatDistance = search.flatDistance;

/// Where a way is to lead: the ground nearest to a place. When that is in
/// something, such as a chest or a closed door, there is ground on other sides
/// of it too, and the way has several ends to choose from.
pub const Target = struct {
    spot: Spot,
    others: [most_others]End = undefined,
    count: u8 = 0,
    /// The place is in something, and the ground is round it: here is the
    /// nearest that is not on top of it.
    foot: ?Spot = null,
    /// How far from the place, as `reach` of `at`, there may be ground that is
    /// as good and not built yet; nothing when the place is right on the ground.
    round: ?[3]f32 = null,

    /// `more` is what it counts for on top of the way there, in metres: how much
    /// farther from the place it is, some times over.
    pub const End = struct { spot: Spot, more: f32 };

    /// One on top of a thing and one on each side of it.
    pub const most_others = 4;
    /// A detour this many times as long is worth it to get nearer.
    const worth_a_detour = 3;

    /// The ground somebody goes to who is sent to a place, or null when there is
    /// none within `reach`. `own` is who or what they are sent to, if anything.
    /// Without a `sight` ground behind a wall is as good as ground before it.
    pub fn at(mesh: *const Mesh, place: [3]f32, own: Entity, reach: [3]f32, areas: u64, sight: ?Sight) ?Target {
        const size = &mesh.settings.size;
        var finder: Finder = .{ .mesh = mesh, .place = place, .reach = reach, .areas = areas };
        const nearest = finder.nearest() orelse return null;
        var beside = nearest;
        finder.high = place[1] + size.step * 0.5;
        const on_top = nearest.spot.point[1] > finder.high;
        if (on_top) {
            // Under the top of a thing a place is inside of it. Nobody may get
            // up there, and the ground the thing stands on will do.
            beside = finder.nearest() orelse return .{ .spot = nearest.spot, .round = reach };
            // In the air it is over the floor below, not under the one above.
            if (nearest.away > 0 and flatDistance(beside.spot.point, place) < size.radius * 0.5) return .{ .spot = beside.spot };
        } else if (flatDistance(nearest.spot.point, place) < size.radius * 0.5) return .{ .spot = nearest.spot };
        // It is in something or against it. The ground behind a thin wall can be
        // nearer than the ground before it, past a counter or in a corner: where
        // the place is seen from counts, unless it is seen from nowhere.
        // Only not from much farther off than the nearest ground there is.
        var first = nearest;
        const close = @max(size.radius + 1, flatDistance(beside.spot.point, place) * 1.5);
        finder.reach = .{ @min(reach[0], close), reach[1], @min(reach[2], close) };
        if (sight) |solids| {
            const look: Look = .{ .sight = solids, .place = place, .own = own, .eyes = size.height * 0.9 };
            finder.look = look;
            if (finder.nearest()) |seen| {
                beside = seen;
                if (!on_top or !look.sees(nearest.spot.point)) first = seen;
            } else finder.look = null;
        }
        var target: Target = .{ .spot = first.spot, .foot = beside.spot, .round = finder.reach };
        // Beside it is farther from the place than its top.
        const down = @sqrt(beside.away) - @sqrt(first.away);
        if (!beside.spot.ref.eql(first.spot.ref)) target.add(&beside, down);
        // Not the floor above, or the one below.
        finder.high = @min(finder.high, beside.spot.point[1] + size.height * 0.5);
        finder.low = beside.spot.point[1] - size.height * 0.5;
        finder.take(&beside);
        const least = flatDistance(beside.spot.point, place);
        while (target.count < most_others) {
            const found = finder.nearest() orelse break;
            target.add(&found, down + @max(flatDistance(found.spot.point, place) - least, 0));
            finder.take(&found);
        }
        return target;
    }

    fn add(self: *Target, found: *const Found, farther: f32) void {
        self.others[self.count] = .{ .spot = found.spot, .more = farther * worth_a_detour };
        self.count += 1;
    }

    /// One of its ends by number: 0 is the nearest to the place.
    pub fn endAt(self: *const Target, number: usize) End {
        return if (number == 0) .{ .spot = self.spot, .more = 0 } else self.others[number - 1];
    }

    /// All of its ends but the nearest to the place, of two or more.
    pub fn rest(self: *const Target) Target {
        var left: Target = .{ .spot = self.others[0].spot, .count = self.count - 1 };
        @memcpy(left.others[0..left.count], self.others[1..self.count]);
        return left;
    }

    /// The end that is in a polygon.
    pub fn endIn(self: *const Target, ref: Ref) ?u8 {
        if (ref.eql(self.spot.ref)) return 0;
        for (self.others[0..self.count], 1..) |*other, number| if (other.spot.ref.eql(ref)) return @intCast(number);
        return null;
    }

    /// Metres from a point to one of its ends, with what that one counts for on top.
    pub fn to(self: *const Target, number: u8, point: [3]f32) f32 {
        const end = self.endAt(number);
        return distance(point, end.spot.point) + end.more;
    }

    /// The same to the end that is least far.
    pub fn from(self: *const Target, point: [3]f32) f32 {
        var least = distance(point, self.spot.point);
        for (self.others[0..self.count]) |*other| least = @min(least, distance(point, other.spot.point) + other.more);
        return least;
    }

    /// Where that end is.
    pub fn toward(self: *const Target, point: [3]f32) [3]f32 {
        if (self.count == 0) return self.spot.point;
        var best = self.spot.point;
        var least = distance(point, best);
        for (self.others[0..self.count]) |*other| {
            const away = distance(point, other.spot.point) + other.more;
            if (away >= least) continue;
            least = away;
            best = other.spot.point;
        }
        return best;
    }

    /// The point of a polygon that is nearest to one of its ends, and how near
    /// that is. `entry` stands for a polygon that is gone.
    pub fn nearestIn(self: *const Target, mesh: *const Mesh, ref: Ref, entry: [3]f32) struct { point: [3]f32, away: f32 } {
        var best = entry;
        var least = std.math.inf(f32);
        for (0..@as(usize, self.count) + 1) |number| {
            const end = self.endAt(number);
            const point = mesh.closestIn(ref, end.spot.point) orelse entry;
            const away = distance(point, end.spot.point) + end.more;
            if (away >= least) continue;
            least = away;
            best = point;
        }
        return .{ .point = best, .away = least };
    }
};

/// Finds the ground round a place, the nearest first and one spot on a side.
const Finder = struct {
    mesh: *const Mesh,
    place: [3]f32,
    reach: [3]f32,
    areas: u64,
    /// Ground lower or higher than this is not looked at.
    low: f32 = -std.math.inf(f32),
    high: f32 = std.math.inf(f32),
    /// With one, only ground the place is seen from is.
    look: ?Look = null,
    /// The sides it was found on already, as ways from the place of length one.
    sides: [Target.most_others + 1][2]f32 = undefined,
    count: u8 = 0,

    /// Ground higher up than a place counts for this many times as far: a door
    /// under a floor is not on it.
    const overhead = 3;
    /// Ways to look from a place that are less than 75 degrees apart (this is
    /// its cosine) lead to one side of it: a chest has four.
    const one_side = 0.25;

    fn nearest(self: *const Finder) ?Found {
        var around = self.mesh.polygonsNear(self.place, self.reach, self.areas) orelse return null;
        var best: ?Found = null;
        var least = std.math.inf(f32);
        while (around.next(least)) |found| {
            const point = found.spot.point;
            if (point[1] < self.low or point[1] > self.high) continue;
            const up = @max(0, point[1] - self.place[1] - self.mesh.settings.size.step);
            const away = found.away + up * up * (overhead * overhead - 1);
            if (away >= least or self.isTaken(point)) continue;
            if (self.look) |*look| if (!look.sees(point)) continue;
            least = away;
            best = .{ .spot = found.spot, .away = away };
        }
        return best;
    }

    /// Look only on other sides from now on.
    fn take(self: *Finder, found: *const Found) void {
        self.sides[self.count] = self.sideOf(found.spot.point);
        self.count += 1;
    }

    fn isTaken(self: *const Finder, point: [3]f32) bool {
        if (self.count == 0) return false;
        const side = self.sideOf(point);
        for (self.sides[0..self.count]) |taken| if (side[0] * taken[0] + side[1] * taken[1] > one_side) return true;
        return false;
    }

    fn sideOf(self: *const Finder, point: [3]f32) [2]f32 {
        const away = flatDistance(point, self.place);
        if (away < 1e-6) return .{ 0, 0 };
        return .{ (point[0] - self.place[0]) / away, (point[2] - self.place[2]) / away };
    }
};

/// The solid things of a level: what hides a place from somebody, and how big
/// what they are sent to is.
pub const Sight = struct {
    world: *const World,
    sources: *const Sources,
    /// The layers of what is in their way, a bit each.
    mask: u16,

    /// Metres from the middle of a thing to where it still counts.
    const most_size: f32 = 12;

    /// How far along x, y and z ground can be from a place and still be at it,
    /// when that is `reach` from a point: from something solid it is as much
    /// more as that is wide and deep.
    pub fn reachTo(self: *const Sight, own: Entity, place: [3]f32, reach: [3]f32) [3]f32 {
        const size = self.sources.sizeFrom(self.world, own, place, self.mask, most_size);
        return .{ reach[0] + size[0], reach[1] + size[1], reach[2] + size[2] };
    }
};

/// Somebody who stands near a place and looks at it.
pub const Look = struct {
    sight: Sight,
    place: [3]f32,
    /// What they look at: it does not hide itself, nor does any part of it.
    own: Entity,
    /// Metres from their feet to their eyes.
    eyes: f32,

    /// Metres to either side of the place that are as good: a door hangs where
    /// the wall beside it begins.
    const aside: f32 = 0.05;
    /// Metres it may lie in the face of a wall.
    const sunk: f32 = 0.02;

    /// Whether they see it from where their feet are: the place itself, or one
    /// to either side of it with nothing between the two. From far aside that
    /// one may be behind the wall the place is on.
    pub fn sees(self: *const Look, ground: [3]f32) bool {
        const eye = [3]f32{ ground[0], ground[1] + self.eyes, ground[2] };
        // Nor does the floor it stands on hide it.
        const goal = [3]f32{ self.place[0], @max(self.place[1], ground[1] + sunk), self.place[2] };
        if (self.comesTo(eye, goal) != null) return true;
        const flat = flatDistance(eye, goal);
        if (flat < sunk) return false;
        for ([_]f32{ aside / flat, -aside / flat }) |share| {
            const beside = [3]f32{ goal[0] + (eye[2] - goal[2]) * share, goal[1], goal[2] + (goal[0] - eye[0]) * share };
            const end = self.comesTo(eye, beside) orelse continue;
            if (self.comesTo(end, goal) != null) return true;
        }
        return false;
    }

    /// Where the straight line from one place to another gets to, right before
    /// that, or null when something is in between.
    fn comesTo(self: *const Look, from: [3]f32, to: [3]f32) ?[3]f32 {
        const length = distance(from, to);
        if (length <= sunk) return from;
        const share = 1 - sunk / length;
        var end = from;
        for (&end, to) |*lane, last| lane.* += (last - lane.*) * share;
        return if (self.sight.sources.isBetween(self.sight.world, from, end, self.sight.mask, self.own)) null else end;
    }
};

test {
    _ = @import("target_tests.zig");
}
