//! **What each GPU pass of a frame cost, on the GPU's own clock** — the
//! data half of the pass timers (`gpu/passes.zig` measures, this adds up).
//! No C and no allocation: the session keeps one `Timings`, `zigame bench
//! --render` reports it, `get_perf` and the perf overlay read it
//! (docs/TESTING.md → "GPU time, pass by pass").
//!
//! A CPU clock cannot say any of this: the render's own milliseconds are the
//! encoding and the submit, or (waiting for the GPU) one number for
//! everything. Switching effects off one by one on a busy GPU measures the
//! other programs as much as the effect.
const std = @import("std");
const steady = @import("steady.zig");

/// Passes a frame is split into, by name; a frame with more folds the rest
/// into `other`. A frame with everything in it has 74 of them
/// (`gpu/passes_tests.zig`).
pub const max_passes = 96;

/// Entities a frame's passes are told apart by: the sun and every light that
/// can have a shadow of its own, with room to spare.
pub const max_owners = 24;

/// A pass's name, kept by value: the renderer's labels cross a C boundary.
pub const Name = struct {
    bytes: [24]u8 = @splat(0),
    len: u8 = 0,

    pub fn of(text: []const u8) Name {
        var name = Name{ .len = @intCast(@min(text.len, 24)) };
        @memcpy(name.bytes[0..name.len], text[0..name.len]);
        return name;
    }

    pub fn slice(self: *const Name) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn eql(self: *const Name, other: *const Name) bool {
        return std.mem.eql(u8, self.slice(), other.slice());
    }
};

/// When a pass began and when it ended, on the GPU's clock.
pub const Stamps = struct {
    start: u64,
    end: u64,

    fn earlier(_: void, left: Stamps, right: Stamps) bool {
        return left.start < right.start;
    }
};

/// How long at least one of these passes ran: two at once count once, and
/// what lies between two of them is no part of it. Sorts them.
pub fn covered(spans: []Stamps) u64 {
    std.mem.sort(Stamps, spans, {}, Stamps.earlier);
    var ticks: u64 = 0;
    var until: u64 = 0;
    for (spans) |span| {
        if (span.end <= until) continue;
        ticks += span.end - @max(span.start, until);
        until = span.end;
    }
    return ticks;
}

/// How long the last of `spans` ran beside none of the others, which were asked
/// for before it: all of its time where it came after them. A tile-based card,
/// as in a Mac, shades a pass's corners while the pass before is still at its
/// pixels, so what both of them were at is the earlier one's. Sorts them.
pub fn added(spans: []Stamps) u64 {
    const before = covered(spans[0 .. spans.len - 1]);
    return covered(spans) - before;
}

/// Every pass of one name in one frame.
pub const Pass = struct {
    name: Name = .{},
    /// What they added to the frame (`added`).
    ns: u64 = 0,
    /// How many passes ran under the name (six for a point light's shadow).
    count: u32 = 0,
    /// How many of them the GPU gave no time for: with one, `ns` is short and
    /// says nothing.
    untimed: u32 = 0,
    /// Fragment shader invocations: the pixels the pass shaded, overdraw
    /// included. 0 when the device cannot count them. The same on a busy GPU
    /// as on a quiet one, which a time is not.
    fragments: u64 = 0,
    /// Vertex shader invocations: corners the GPU could not reuse. 0 like
    /// `fragments` where they cannot be counted.
    vertices: u64 = 0,
};

/// Every pass one entity is behind in a frame: a light's shadow. The same
/// passes are in the frame's rows by name.
pub const Owned = struct {
    owner: u32 = 0,
    ns: u64 = 0,
    count: u32 = 0,
    /// As `Pass.untimed`: with one, `ns` says nothing.
    untimed: u32 = 0,
    vertices: u64 = 0,
};

/// One frame, in the order its passes first ran.
pub const Frame = struct {
    passes: [max_passes]Pass = @splat(.{}),
    len: u32 = 0,
    owned: [max_owners]Owned = @splat(.{}),
    owned_len: u32 = 0,
    /// How long the GPU was at one of its passes (`covered`). A picture is
    /// handed over in parts, the game's screens after the scene, and what the
    /// processor does between two of them is not the GPU's time; nor are the
    /// copies there. Null when the GPU gave no time for one of the passes.
    span_ns: ?u64 = null,
    /// When the last of its passes ended, on the GPU's own clock, whose zero is
    /// anywhere. Null as `span_ns` is.
    ended_ns: ?u64 = null,
    /// Passes run, all names together.
    count: u32 = 0,
    /// Which of the frames its timers timed it is, from 1: an answer comes a
    /// few frames late (`passes.timedFrame`).
    number: u64 = 0,

    /// A pass the GPU gave no time for has a null `ns`.
    pub fn add(self: *Frame, name: Name, time: ?u64, fragments: u64) void {
        self.count += 1;
        const ns = time orelse 0;
        const untimed = @intFromBool(time == null);
        for (self.passes[0..self.len]) |*pass| {
            if (!pass.name.eql(&name)) continue;
            pass.ns += ns;
            pass.count += 1;
            pass.untimed += untimed;
            pass.fragments += fragments;
            return;
        }
        if (self.len == max_passes) {
            // The last row takes what no row is left for.
            const last = &self.passes[max_passes - 1];
            last.name = .of("other");
            last.ns += ns;
            last.count += 1;
            last.untimed += untimed;
            last.fragments += fragments;
            return;
        }
        self.passes[self.len] = .{ .name = name, .ns = ns, .count = 1, .untimed = untimed, .fragments = fragments };
        self.len += 1;
    }

    /// Count vertices under a name `add` has seen this frame.
    pub fn addVertices(self: *Frame, name: Name, vertices: u64) void {
        for (self.passes[0..self.len]) |*pass| {
            if (!pass.name.eql(&name)) continue;
            pass.vertices += vertices;
            return;
        }
        if (self.len == max_passes) self.passes[max_passes - 1].vertices += vertices;
    }

    /// How long the GPU worked on it, in milliseconds: its passes one after
    /// another, or how long it was at any of them where they ran side by side.
    /// Null when it gave no time for one of them.
    pub fn workedMs(self: *const Frame) ?f32 {
        const span = self.span_ns orelse return null;
        var sum: u64 = 0;
        for (self.passes[0..self.len]) |pass| sum += pass.ns;
        return @floatCast(@as(f64, @floatFromInt(@min(sum, span))) / std.time.ns_per_ms);
    }

    /// The same pass again, under the entity behind it. One more entity than
    /// there is room for is left out: its passes are still in the rows by name.
    pub fn addOwned(self: *Frame, owner: u32, time: ?u64, vertices: u64) void {
        const row = for (self.owned[0..self.owned_len]) |*row| {
            if (row.owner == owner) break row;
        } else new: {
            if (self.owned_len == max_owners) return;
            const row = &self.owned[self.owned_len];
            row.* = .{ .owner = owner };
            self.owned_len += 1;
            break :new row;
        };
        row.ns += time orelse 0;
        row.count += 1;
        row.untimed += @intFromBool(time == null);
        row.vertices += vertices;
    }

    pub fn slice(self: *const Frame) []const Pass {
        return self.passes[0..self.len];
    }

    pub fn owners(self: *const Frame) []const Owned {
        return self.owned[0..self.owned_len];
    }
};

/// The last second's frames, one after the other and round again: what the
/// whole one or one pass took, in nanoseconds.
const Ring = [steady.frames]u32;
/// Not a time: the pass did not run in that frame, or the GPU gave none.
const absent = std.math.maxInt(u32);
const no_time = absent - 1;

fn kept(time_ns: ?u64) u32 {
    return @intCast(@min(time_ns orelse return no_time, no_time - 1));
}

/// One pass name over the frames added up. A frame the GPU gave no time for
/// is in none of its times: taken as 0 it would be the best one, and pull the
/// mean down.
pub const Row = struct {
    name: Name = .{},
    /// Over its `timed` frames.
    total_ns: u64 = 0,
    /// Its cheapest frame. Another program can make it dearer by its load or
    /// cheaper by raising the GPU's clock (docs/TESTING.md → "GPU time, pass
    /// by pass").
    best_ns: u64 = std.math.maxInt(u64),
    /// The mean over the last second's frames it ran in, but for those that
    /// stood out, for a live panel. 0 once it has stopped running.
    recent_ns: f64 = 0,
    last: Ring = @splat(absent),
    /// The pixels and vertices it has of late: one frame moves it little.
    usual_work: f64 = 0,
    /// Frames the name appeared in, and how many of them have its time.
    frames: u64 = 0,
    timed: u64 = 0,
    /// The last frame's passes, pixels and vertices under the name.
    count: u32 = 0,
    fragments: u64 = 0,
    vertices: u64 = 0,
    /// The `Timings.frames` it was last seen at.
    seen: u64 = 0,

    /// Null: not measured.
    pub fn bestNs(self: *const Row) ?u64 {
        return if (self.timed == 0) null else self.best_ns;
    }

    /// Null: not measured.
    pub fn recentMs(self: *const Row) ?f64 {
        return if (self.timed == 0) null else toMs(self.recent_ns);
    }
};

/// One entity's passes over the frames added up (`Owned`).
pub const OwnerRow = struct {
    owner: u32 = 0,
    total_ns: u64 = 0,
    /// As `Row.recent_ns`.
    recent_ns: f64 = 0,
    last: Ring = @splat(absent),
    timed: u64 = 0,
    /// The last frame's: 0 when it had none.
    count: u32 = 0,
    vertices: u64 = 0,
    seen: u64 = 0,
};

/// The last frame against the ones before it.
pub const Newest = struct {
    /// Null: it was not timed whole.
    ns: ?u64 = null,
    /// What a frame with as much in it usually takes, by the pixels and the
    /// vertices of its passes; a pass that is new takes what it took. Null:
    /// what was in it was not counted.
    expected_ns: ?f64 = null,
    /// The pass that took the most more than it usually does, and how much.
    grew: Name = .{},
    grew_ns: f64 = 0,
};

/// The frames since the last `reset`, added up.
pub const Timings = struct {
    rows: [max_passes]Row = @splat(.{}),
    len: u32 = 0,
    /// The entities behind passes. A new one takes the row of one that has
    /// stopped having any.
    owned: [max_owners]OwnerRow = @splat(.{}),
    owned_len: u32 = 0,
    /// Frames noted, and how many of them have the whole frame's time.
    frames: u64 = 0,
    timed: u64 = 0,
    total_ns: u64 = 0,
    best_ns: u64 = std.math.maxInt(u64),
    /// The mean over the last second's frames, but for those that stood out
    /// (`steady.zig`): a picture drawn cold says nothing of the next ones.
    recent_ns: f64 = 0,
    last: Ring = @splat(absent),
    /// Which of them stood out.
    odd: std.StaticBitSet(steady.frames) = .empty,
    newest: Newest = .{},
    /// The last frame's passes, all names together.
    count: u32 = 0,

    pub fn reset(self: *Timings) void {
        self.* = .{};
    }

    pub fn note(self: *Timings, frame: *const Frame) void {
        if (frame.len == 0) return;
        self.newest = self.compare(frame);
        const place: usize = @intCast(self.frames % steady.frames);
        self.frames += 1;
        self.last[place] = kept(frame.span_ns);
        if (frame.span_ns) |span_ns| {
            self.timed += 1;
            self.total_ns += span_ns;
            self.best_ns = @min(self.best_ns, span_ns);
        }
        self.markOdd();
        self.recent_ns = self.recentOf(&self.last) orelse self.recent_ns;
        self.count = frame.count;
        for (self.rows[0..self.len]) |*row| row.last[place] = absent;
        for (frame.slice()) |*pass| {
            const row = self.rowFor(&pass.name) orelse continue;
            row.frames += 1;
            row.last[place] = if (pass.untimed == 0) kept(pass.ns) else no_time;
            if (pass.untimed == 0) {
                row.timed += 1;
                row.total_ns += pass.ns;
                row.best_ns = @min(row.best_ns, pass.ns);
            }
            row.recent_ns = self.recentOf(&row.last) orelse row.recent_ns;
            row.usual_work = followed(row.usual_work, workOf(pass));
            row.count = pass.count;
            row.fragments = pass.fragments;
            row.vertices = pass.vertices;
            row.seen = self.frames;
        }
        // A pass that stopped running costs nothing now.
        for (self.rows[0..self.len]) |*row| {
            if (row.seen == self.frames) continue;
            row.recent_ns = 0;
            row.count = 0;
            row.fragments = 0;
            row.vertices = 0;
        }
        self.noteOwners(frame, place);
    }

    fn noteOwners(self: *Timings, frame: *const Frame, place: usize) void {
        for (self.owned[0..self.owned_len]) |*row| {
            row.last[place] = absent;
            row.count = 0;
            row.vertices = 0;
        }
        for (frame.owners()) |*owned| {
            const row = self.ownerRowFor(owned.owner) orelse continue;
            row.last[place] = if (owned.untimed == 0) kept(owned.ns) else no_time;
            if (owned.untimed == 0) {
                row.timed += 1;
                row.total_ns += owned.ns;
            }
            row.recent_ns = self.recentOf(&row.last) orelse row.recent_ns;
            row.count = owned.count;
            row.vertices = owned.vertices;
            row.seen = self.frames;
        }
        for (self.owned[0..self.owned_len]) |*row| if (row.seen != self.frames) {
            row.recent_ns = 0;
        };
    }

    /// The new frame against the ones before it.
    fn compare(self: *const Timings, frame: *const Frame) Newest {
        var found = Newest{ .ns = frame.span_ns };
        var expected: f64 = 0;
        var counted = false;
        for (frame.slice()) |*pass| {
            const took: f64 = @floatFromInt(pass.ns);
            const row = for (self.rows[0..self.len]) |*row| {
                if (row.name.eql(&pass.name)) break row;
            } else null;
            const usual_ns = if (row) |known| known.recent_ns else 0;
            if (took - usual_ns > found.grew_ns) {
                found.grew = pass.name;
                found.grew_ns = took - usual_ns;
            }
            const work = workOf(pass);
            if (usual_ns == 0 or work == 0 or row.?.usual_work == 0) {
                expected += took;
                continue;
            }
            counted = true;
            expected += usual_ns * @max(1, work / row.?.usual_work);
        }
        if (counted) found.expected_ns = expected;
        return found;
    }

    fn workOf(pass: *const Pass) f64 {
        return @floatFromInt(pass.fragments + pass.vertices);
    }

    /// The usual, moved towards this frame by a twentieth at most.
    fn followed(usual: f64, now: f64) f64 {
        if (usual == 0) return now;
        return usual + std.math.clamp(now - usual, -usual / 20, usual / 20);
    }

    /// Find which of the last second's frames stood out.
    fn markOdd(self: *Timings) void {
        const held: usize = @intCast(@min(self.frames, steady.frames));
        var costs: [steady.frames]u64 = undefined;
        var places: [steady.frames]usize = undefined;
        var counts: [steady.frames]bool = undefined;
        var len: usize = 0;
        for (0..held) |index| {
            const place: usize = @intCast((self.frames - held + index) % steady.frames);
            if (self.last[place] >= no_time) continue;
            costs[len] = self.last[place];
            places[len] = place;
            len += 1;
        }
        steady.mark(costs[0..len], self.frames <= steady.frames, counts[0..len]);
        self.odd = .empty;
        for (places[0..len], counts[0..len]) |place, count| if (!count) self.odd.set(place);
    }

    /// The mean of the frames that count. One that ran in none of those: its
    /// quickest. Null: never timed.
    fn recentOf(self: *const Timings, last: *const Ring) ?f64 {
        var sum: f64 = 0;
        var len: f64 = 0;
        var quickest: u32 = no_time;
        for (last, 0..) |ns, place| {
            if (ns >= no_time) continue;
            quickest = @min(quickest, ns);
            if (self.odd.isSet(place)) continue;
            sum += @floatFromInt(ns);
            len += 1;
        }
        if (len != 0) return sum / len;
        return if (quickest == no_time) null else @floatFromInt(quickest);
    }

    /// What a pass (or an entity's) adds to a frame of the last second: 0 for
    /// those it did not run in. Null: not measured.
    fn shareOf(self: *const Timings, last: *const Ring) ?f64 {
        var sum: f64 = 0;
        var len: f64 = 0;
        var timed = false;
        for (last, 0..) |ns, place| {
            if (place >= self.frames or ns == no_time or self.odd.isSet(place)) continue;
            len += 1;
            if (ns == absent) continue;
            timed = true;
            sum += @floatFromInt(ns);
        }
        return if (timed) toMs(sum / len) else null;
    }

    /// What `row` adds to a frame of the last second, but for those that
    /// stood out: of a pass that runs in half of them, half. Null: not
    /// measured.
    pub fn steadyMs(self: *const Timings, row: *const Row) ?f64 {
        return self.shareOf(&row.last);
    }

    /// The same of one entity's passes.
    pub fn steadyOwnerMs(self: *const Timings, row: *const OwnerRow) ?f64 {
        return self.shareOf(&row.last);
    }

    fn ownerRowFor(self: *Timings, owner: u32) ?*OwnerRow {
        for (self.owned[0..self.owned_len]) |*row| if (row.owner == owner) return row;
        const row = if (self.owned_len < max_owners) more: {
            self.owned_len += 1;
            break :more &self.owned[self.owned_len - 1];
        } else for (self.owned[0..self.owned_len]) |*row| {
            if (row.seen + 1 < self.frames) break row;
        } else return null;
        row.* = .{ .owner = owner };
        return row;
    }

    pub fn slice(self: *const Timings) []const Row {
        return self.rows[0..self.len];
    }

    pub fn owners(self: *const Timings) []const OwnerRow {
        return self.owned[0..self.owned_len];
    }

    /// Mean per frame of one entity's passes, over the frames it was timed
    /// in. Null: not measured.
    pub fn ownerMs(row: *const OwnerRow) ?f64 {
        return meanOf(row.total_ns, row.timed);
    }

    /// Mean per frame, over every frame counted (a pass that ran in half of
    /// them costs half). Null: not measured.
    pub fn meanMs(self: *const Timings, row: *const Row) ?f64 {
        const ran = meanOf(row.total_ns, row.timed) orelse return null;
        return ran * @as(f64, @floatFromInt(row.frames)) / @as(f64, @floatFromInt(self.frames));
    }

    /// The whole frame's mean. Null: not measured.
    pub fn frameMs(self: *const Timings) ?f64 {
        return meanOf(self.total_ns, self.timed);
    }

    /// Null: not measured.
    pub fn bestMs(self: *const Timings) ?f64 {
        return if (self.timed == 0) null else toMs(@floatFromInt(self.best_ns));
    }

    /// Null: not measured.
    pub fn recentMs(self: *const Timings) ?f64 {
        return if (self.timed == 0) null else toMs(self.recent_ns);
    }

    /// Fold another run of the same scenario in: the best of both, per pass
    /// and for the frame (`bench --runs`). The counts stay this one's.
    pub fn keepBest(self: *Timings, other: *const Timings) void {
        if (other.frames == 0) return;
        if (self.frames == 0) {
            self.* = other.*;
            return;
        }
        if (other.frameMs()) |theirs| if (self.frameMs() == null or theirs < self.frameMs().?) {
            self.total_ns = other.total_ns;
            self.timed = other.timed;
        };
        self.best_ns = @min(self.best_ns, other.best_ns);
        for (other.slice()) |*theirs| {
            const ours = self.rowFor(&theirs.name) orelse continue;
            if (ours.frames == 0) {
                ours.* = theirs.*;
                continue;
            }
            if (other.meanMs(theirs)) |mean_ms| if (self.meanMs(ours) == null or mean_ms < self.meanMs(ours).?) {
                // Their time for a frame, over our frames' share of it.
                ours.timed = theirs.timed;
                const share = @as(f64, @floatFromInt(self.frames)) / @as(f64, @floatFromInt(ours.frames));
                ours.total_ns = @intFromFloat(@round(mean_ms * std.time.ns_per_ms * share * @as(f64, @floatFromInt(ours.timed))));
            };
            ours.best_ns = @min(ours.best_ns, theirs.best_ns);
        }
    }

    fn rowFor(self: *Timings, name: *const Name) ?*Row {
        for (self.rows[0..self.len]) |*row| {
            if (row.name.eql(name)) return row;
        }
        if (self.len == max_passes) return null;
        const row = &self.rows[self.len];
        row.* = .{ .name = name.* };
        self.len += 1;
        return row;
    }
};

fn meanOf(ns: u64, frames: u64) ?f64 {
    if (frames == 0) return null;
    return toMs(@as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(frames)));
}

pub fn toMs(ns: f64) f64 {
    return ns / std.time.ns_per_ms;
}

test {
    _ = @import("gpu_timings_tests.zig");
}
