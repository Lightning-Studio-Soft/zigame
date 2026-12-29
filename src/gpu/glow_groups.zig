//! **Small glowing things side by side** (docs/RENDERING.md → "What glows"). A tile of a
//! glowing floor, a block of a pool of lava or one crystal of a cluster shows too little of
//! itself to throw its glow (`glow_share.zig`), and all of them together are as large as a
//! panel: the probes' rays find them just as well. So each counts with what glows beside it.
//!
//! It holds only what is small, in cells as wide as things count for each other, and works
//! something out only near what came, went, moved or changed: nothing in a frame where
//! nothing small and glowing did. A thousand fireflies that never rest are a million pairs a
//! frame, so a window has a share of them told in each (`renew`).
//!
//! Core tier: no GPU. `zigame check` asks it too (`project/glow_check.zig`).
const std = @import("std");
const glow_share = @import("glow_share.zig");

const Allocator = std.mem.Allocator;

/// How far apart the middles of two things may be, in metres, for each to count for the
/// other in full, and from where on not at all. Pieces of a strip laid end to end count as
/// one strip does (`glow_share.reach`).
const beside: f32 = 0.5;
const apart: f32 = 1.5;

/// One small thing that glows.
pub const Thing = struct {
    /// Its middle, in the world.
    at: [3]f32,
    /// How much it shows of itself (`glow_share.shown`), in square metres.
    metres: f32,
    /// How brightly it glows.
    shine: f32,

    /// Square metres `other` adds to what this one counts for. Nothing far away, little when
    /// it is dim beside this one, and less the more of its glow it throws by itself: a thing
    /// that grows past the border doesn't leave those around it at once.
    fn gains(self: *const Thing, other: *const Thing) f32 {
        var squared: f32 = 0;
        for (self.at, other.at) |here, there| squared += (here - there) * (here - there);
        if (!(squared < apart * apart)) return 0;
        const near = @min((apart - @sqrt(squared)) / (apart - beside), 1);
        return other.metres * (1 - glow_share.share(other.metres)) * near * @min(other.shine / self.shine, 1);
    }
};

const Cell = [3]i32;

fn cellOf(at: [3]f32) Cell {
    var cell: Cell = undefined;
    for (&cell, at) |*part, lane| part.* = std.math.lossyCast(i32, @floor(lane / apart));
    return cell;
}

/// What looking into a cell costs beside one pair in it: it is found by its hash.
const look_cost = 8;

pub const GlowGroups = struct {
    allocator: Allocator,
    cells: std.AutoHashMapUnmanaged(Cell, Crowd) = .empty,
    /// Where each is.
    where: std.AutoHashMapUnmanaged(u32, Place) = .empty,
    /// Cells where something is another than it was: told in the next round.
    stale: Cells = .empty,
    /// Those of this round. What is near `done` of them has been told, and of the one after
    /// those `step` cells near it and `told` members of the next.
    around: Cells = .empty,
    done: usize = 0,
    step: u8 = 0,
    told: usize = 0,
    round: u32 = 1,

    const Cells = std.AutoArrayHashMapUnmanaged(Cell, void);
    const Member = struct { id: u32, thing: Thing };
    /// All in one cell, and the last round they were told in.
    const Crowd = struct { members: std.ArrayList(Member) = .empty, round: u32 = 0 };
    /// A cell, and which of its members.
    const Place = struct { cell: Cell, index: u32 };

    pub fn init(allocator: Allocator) GlowGroups {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *GlowGroups) void {
        var crowds = self.cells.valueIterator();
        while (crowds.next()) |crowd| crowd.members.deinit(self.allocator);
        self.cells.deinit(self.allocator);
        self.where.deinit(self.allocator);
        self.stale.deinit(self.allocator);
        self.around.deinit(self.allocator);
        self.* = undefined;
    }

    /// Say what `id` is now. The square metres it counts for by itself, or null for one that
    /// was here already: that counts for what it did until `renew` tells otherwise. One that
    /// is large enough by itself, or doesn't glow, is kept no longer, and one there is no
    /// memory for counts by itself.
    pub fn put(self: *GlowGroups, id: u32, thing: Thing) ?f32 {
        var whole = std.math.isFinite(thing.metres) and thing.metres < glow_share.all_from and thing.shine > 0;
        for (thing.at) |lane| whole = whole and std.math.isFinite(lane);
        const known = self.where.get(id);
        if (whole) if (known) |place| if (std.meta.eql(place.cell, cellOf(thing.at))) {
            const member = &self.cells.getPtr(place.cell).?.members.items[place.index];
            if (std.meta.eql(member.thing, thing)) return null;
            member.thing = thing;
            self.touch(place.cell);
            return null;
        };
        self.drop(id);
        if (!whole) return thing.metres;
        self.add(id, thing) catch return thing.metres;
        return if (known == null) thing.metres else null;
    }

    fn add(self: *GlowGroups, id: u32, thing: Thing) Allocator.Error!void {
        const cell = cellOf(thing.at);
        try self.where.ensureUnusedCapacity(self.allocator, 1);
        const entry = try self.cells.getOrPut(self.allocator, cell);
        if (!entry.found_existing) entry.value_ptr.* = .{};
        const members = &entry.value_ptr.members;
        members.append(self.allocator, .{ .id = id, .thing = thing }) catch |err| {
            if (members.items.len == 0) _ = self.cells.remove(cell);
            return err;
        };
        self.where.putAssumeCapacity(id, .{ .cell = cell, .index = @intCast(members.items.len - 1) });
        self.touch(cell);
    }

    /// `id` is gone, or was never here.
    pub fn drop(self: *GlowGroups, id: u32) void {
        const place = (self.where.fetchRemove(id) orelse return).value;
        const members = &self.cells.getPtr(place.cell).?.members;
        _ = members.swapRemove(place.index);
        if (place.index < members.items.len) {
            // The last one stands where it stood.
            self.where.getPtr(members.items[place.index].id).?.index = place.index;
        } else if (members.items.len == 0) {
            members.deinit(self.allocator);
            _ = self.cells.remove(place.cell);
        }
        self.touch(place.cell);
    }

    /// Those near `cell` are asked for in the next round. Without the memory for it they
    /// count for what they did.
    fn touch(self: *GlowGroups, cell: Cell) void {
        self.stale.put(self.allocator, cell, {}) catch {};
    }

    /// Tell `listener.counts(id, metres)` of everything near what is another since the last
    /// time. It may be what it was told before, and may not change anything here. After about
    /// `most` pairs, when that isn't null, it stops, and the next call goes on from there:
    /// a round is what was another when it began, so nobody waits for ever for his turn,
    /// whatever else moves meanwhile.
    pub fn renew(self: *GlowGroups, listener: anytype, most: ?usize) void {
        var pairs: usize = 0;
        while (true) {
            while (self.done < self.around.count()) : (self.done += 1) {
                if (most) |enough| if (pairs >= enough) return;
                const cell = self.around.keys()[self.done];
                const near = self.nearOf(cell, &pairs);
                while (self.step < near.len) : (self.step += 1) {
                    const crowd = near[self.step] orelse continue;
                    if (crowd.round == self.round) continue;
                    const theirs = if (self.step == Near.own) near else self.nearOf(Near.at(cell, self.step), &pairs);
                    while (self.told < crowd.members.items.len) {
                        const member = &crowd.members.items[self.told];
                        listener.counts(member.id, sumOf(member, &theirs, &pairs));
                        self.told += 1;
                        if (most) |enough| if (pairs >= enough) return;
                    }
                    self.told = 0;
                    crowd.round = self.round;
                }
                self.step = 0;
            }
            self.around.clearRetainingCapacity();
            self.done = 0;
            if (self.stale.count() == 0) return;
            std.mem.swap(Cells, &self.around, &self.stale);
            self.round +%= 1;
        }
    }

    /// Everything stands `by` metres from where it stood.
    pub fn shift(self: *GlowGroups, by: [3]f64) void {
        var old = self.cells;
        self.cells = .empty;
        self.where.clearRetainingCapacity();
        self.stale.clearRetainingCapacity();
        self.around.clearRetainingCapacity();
        self.done = 0;
        self.step = 0;
        self.told = 0;
        var crowds = old.valueIterator();
        while (crowds.next()) |crowd| {
            for (crowd.members.items) |member| {
                var thing = member.thing;
                for (&thing.at, by) |*lane, off| lane.* = @floatCast(lane.* + off);
                self.add(member.id, thing) catch {};
            }
            crowd.members.deinit(self.allocator);
        }
        old.deinit(self.allocator);
    }

    const Near = struct {
        /// Which of the 27 is the cell itself.
        const own = 13;

        fn at(middle: Cell, step: usize) Cell {
            const number: i32 = @intCast(step);
            return .{
                middle[0] +| (@mod(number, 3) - 1),
                middle[1] +| (@mod(@divTrunc(number, 3), 3) - 1),
                middle[2] +| (@divTrunc(number, 9) - 1),
            };
        }
    };

    /// Who is in a cell and in the 26 around it, and in `pairs` what it took to look.
    fn nearOf(self: *const GlowGroups, cell: Cell, pairs: *usize) [27]?*Crowd {
        pairs.* += 27 * look_cost;
        var near: [27]?*Crowd = undefined;
        for (&near, 0..) |*crowd, step| crowd.* = self.cells.getPtr(Near.at(cell, step));
        return near;
    }

    /// What `member` counts for beside the others, and in `pairs` how many were looked at.
    fn sumOf(member: *const Member, near: *const [27]?*Crowd, pairs: *usize) f32 {
        var metres = member.thing.metres;
        for (near) |there| {
            const crowd = there orelse continue;
            for (crowd.members.items) |*other| {
                pairs.* += 1;
                if (other.id == member.id) continue;
                metres += member.thing.gains(&other.thing);
                // It throws all it has: how much more there is makes no difference.
                if (metres >= glow_share.all_from) return metres;
            }
        }
        return metres;
    }
};

test {
    _ = @import("glow_groups_tests.zig");
}
