//! **How far a screen's movements are** (docs/UI.md -> "Movement"; what a widget is told
//! to do is `components/motion.zig`). The layout says what came into sight, what goes and
//! what a widget shows now (`motion_layout.zig`), each frame takes what has begun a little
//! further, and a painter is told how much of a widget is seen, how big and how far away
//! (`motion_paint.zig`).
//!
//! It is counted in frames, so what is played again moves as it did.
const std = @import("std");
const motion_mod = @import("../components/motion.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const World = @import("../ecs/world.zig").World;

pub const Motion = motion_mod.Motion;
pub const Move = motion_mod.Move;
pub const max_moves = motion_mod.max_moves;
const Entity = sparse_set.Entity;
const null_entity = sparse_set.null_entity;

const frames_a_second: f32 = 60;
/// The longest a movement takes or waits, in seconds.
const max_seconds: f32 = 60;
/// How many numbers of one widget run at a time.
const max_counts: usize = 4;
/// Frames from one side of a shake to the same side again.
const shake_frames: f32 = 8;

fn framesOf(seconds: f32) f32 {
    if (std.math.isNan(seconds)) return 0;
    return @round(std.math.clamp(seconds, 0, max_seconds) * frames_a_second);
}

/// How far something is on its way at `share` of its time.
pub fn eased(ease: motion_mod.Ease, share: f32) f32 {
    const time = std.math.clamp(share, 0, 1);
    const left = 1 - time;
    return switch (ease) {
        .out => 1 - left * left * left,
        .in => time * time * time,
        .in_out => time * time * (3 - 2 * time),
        .linear => time,
        // A tenth too far, and back.
        .back => 1 - left * left * (2.70158 * left - 1.70158),
    };
}

// ─── What they do to a widget ────────────────────────────────────────────────

/// All of a widget's movements in one frame, added up.
pub const Shift = struct {
    /// How much of it is seen, how many times its size it is, and how far from where it
    /// stands, in pixels at 1080p.
    seen: f32 = 1,
    size: f32 = 1,
    by: [2]f32 = .{ 0, 0 },

    pub fn isRest(self: *const Shift) bool {
        return self.seen == 1 and self.size == 1 and self.by[0] == 0 and self.by[1] == 0;
    }

    /// Add `share` of what a movement does: 1 is all of it, and past that is a little
    /// too far.
    fn add(self: *Shift, move: *const Move, share: f32) void {
        const amount = move.amountOf();
        switch (move.kind) {
            .fade, .blink => self.seen = std.math.clamp(self.seen * (1 + share * (amount - 1)), 0, 1),
            .grow, .pulse => self.size = @max(self.size * (1 + share * (amount - 1)), 0),
            .slide, .shake => {
                const by = move.byOf();
                for (&self.by, by) |*sum, pixels| sum.* += pixels * share;
            },
            // A number runs in the words themselves.
            .count => {},
        }
    }
};

// ─── What is known of a widget ───────────────────────────────────────────────

/// Which one: a widget, in which row of its list.
pub const Key = struct { entity: Entity, row: u32 = 0 };

/// What a movement watches, as the layout reads it.
pub const Seen = struct { hash: u64 = 0, number: ?f64 = null };

/// What the layout says of one movement: whether what it waits for is so (its `when`, and
/// for one that lasts as long as a hand is there, that), and what it watches.
pub const Fact = struct { is_on: bool = true, seen: ?Seen = null };

pub const Track = struct {
    /// The list it is in a row of, and the layout that saw it last.
    list: Entity = null_entity,
    pass: u32 = 0,
    /// It came into sight in this very layout.
    is_new: bool = true,
    /// The pointer is on it, or on something in it.
    is_pointed: bool = false,
    /// Where it was laid out, before it began to go: left, top, width and height.
    place: [4]f32 = @splat(0),
    rows: [max_moves]Row = @splat(.{}),
    counts: [max_counts]Count = @splat(.{}),
    /// The frame it began to go in.
    leaves: ?u32 = null,
    /// How many things `each` is about: a list's rows in sight, a panel's children.
    many: u32 = 1,

    const Row = struct {
        /// The frame it began in; none while it is at rest.
        began: ?u32 = null,
        is_on: bool = false,
        /// How many frames one that lasts is on its way there.
        gone: f32 = 0,
        seen: ?Seen = null,
    };

    /// One number on its way.
    const Count = struct {
        /// What it is called where it stands, as a hash; 0 is a free place.
        name: u64 = 0,
        from: f64 = 0,
        to: f64 = 0,
        /// Words say it in steps of one over this: whole between two whole numbers.
        parts: f64 = 1,
        /// The frame it began in, and by which movement; none while it is at rest.
        began: ?u32 = null,
        move: u8 = 0,
    };

    pub fn isCounting(self: *const Track) bool {
        for (&self.counts) |*count| if (count.began != null) return true;
        return false;
    }
};

/// Where a widget is that is laid out.
pub const At = struct {
    key: Key,
    list: Entity = null_entity,
    /// It is new where it stands, and not only scrolled into sight.
    comes: bool = true,
};

pub const Motions = struct {
    tracks: std.AutoArrayHashMapUnmanaged(Key, Track) = .empty,
    /// The rows that were drawn, by their list: a row that is kept as it was is not laid
    /// out, and what moves in it goes on.
    rows: std.AutoArrayHashMapUnmanaged(Key, RowSeen) = .empty,
    lists: std.AutoArrayHashMapUnmanaged(Entity, ListSeen) = .empty,
    /// Frames, and layouts, so far. While there was no frame nobody has seen it move.
    clock: u32 = 0,
    pass: u32 = 0,
    /// Something is not where it stands at rest; a number is on its way.
    is_moving: bool = false,
    is_counting: bool = false,
    /// The whole screen goes.
    is_leaving: bool = false,
    /// The player wants things to keep still: nothing slides, grows, shakes, pulses or
    /// blinks, and what comes and goes still fades.
    is_calm: bool = false,

    const RowSeen = struct { pass: u32, laid: u32 };
    const ListSeen = struct {
        pass: u32,
        /// Rows from this identity on are new to it, and what that is in the next frame.
        known: u32 = 0,
        next: u32 = 0,
    };

    pub fn deinit(self: *Motions, allocator: std.mem.Allocator) void {
        self.tracks.deinit(allocator);
        self.rows.deinit(allocator);
        self.lists.deinit(allocator);
        self.* = undefined;
    }

    /// The same once more, `allocator`'s: what is done to the one is not done to the other.
    pub fn copy(self: *const Motions, allocator: std.mem.Allocator) error{OutOfMemory}!Motions {
        var same = self.*;
        same.tracks = try self.tracks.clone(allocator);
        errdefer same.tracks.deinit(allocator);
        same.rows = try self.rows.clone(allocator);
        errdefer same.rows.deinit(allocator);
        same.lists = try self.lists.clone(allocator);
        return same;
    }

    pub fn trackOf(self: *const Motions, key: Key) ?*Track {
        return self.tracks.getPtr(key);
    }

    /// Nothing on the screen moves, or did in the last layout.
    pub fn isEmpty(self: *const Motions) bool {
        return self.tracks.count() == 0 and self.lists.count() == 0;
    }

    /// **The screen's widgets are other ones** (its file was read again): what stood goes
    /// on standing, as the one of the same name, and does not come a second time.
    pub fn follow(self: *Motions, allocator: std.mem.Allocator, from: *const World, to: *const World) void {
        var tracks = self.tracks;
        defer tracks.deinit(allocator);
        self.tracks = .empty;
        for (tracks.keys(), tracks.values()) |key, track| {
            if (track.list != null_entity) continue;
            const entity = counterpart(from, to, key.entity) orelse continue;
            self.tracks.put(allocator, .{ .entity = entity, .row = key.row }, track) catch continue;
        }
        var lists = self.lists;
        defer lists.deinit(allocator);
        self.lists = .empty;
        for (lists.keys(), lists.values()) |old, list| {
            const entity = counterpart(from, to, old) orelse continue;
            self.lists.put(allocator, entity, list) catch continue;
        }
        self.rows.clearRetainingCapacity();
    }

    /// The entity of the same name, the one that has its place when there are several.
    fn counterpart(from: *const World, to: *const World, old: Entity) ?Entity {
        const name = from.getName(old) orelse "";
        if (to.isAlive(old) and std.mem.eql(u8, to.getName(old) orelse "", name)) return old;
        if (name.len == 0) return null;
        for (to.entitiesWith(Motion)) |entity| if (std.mem.eql(u8, to.getName(entity) orelse "", name)) return entity;
        return null;
    }

    // ─── What the layout says ────────────────────────────────────────────────

    pub fn begin(self: *Motions) void {
        self.pass +%= 1;
    }

    /// **A widget is laid out**: what of it is new since the layout before begins.
    pub fn meet(self: *Motions, allocator: std.mem.Allocator, at: At, motion: *const Motion, facts: *const [max_moves]Fact) error{OutOfMemory}!*Track {
        const place = try self.tracks.getOrPut(allocator, at.key);
        const track = place.value_ptr;
        const is_new = !place.found_existing;
        if (is_new) track.* = .{ .list = at.list, .is_new = at.comes };
        track.pass = self.pass;
        for (motion.getMoves(), track.rows[0..motion.getMoves().len], facts[0..motion.getMoves().len]) |*move, *row, *fact| {
            row.is_on = fact.is_on;
            const before = row.seen;
            if (fact.seen) |now| row.seen = now;
            if (move.kind == .count or !fact.is_on) continue;
            const begins = switch (move.on) {
                .show => is_new and at.comes,
                .always => row.began == null,
                .change, .rise, .fall => if (before) |was| (if (fact.seen) |now| isAnother(move.on, was, now) else false) else false,
                .hide, .hover, .focus, .press, .call => false,
            };
            if (begins) self.start(row);
        }
        return track;
    }

    fn start(self: *Motions, row: *Track.Row) void {
        row.began = self.clock;
        self.is_moving = true;
    }

    fn isAnother(on: motion_mod.On, was: Seen, now: Seen) bool {
        if (on == .change) return was.hash != now.hash;
        const before = was.number orelse return false;
        const after = now.number orelse return false;
        return if (on == .rise) after > before else after < before;
    }

    /// **What a widget waits for is no longer so**: whether it is drawn all the same,
    /// because it says how it goes.
    pub fn lingers(self: *Motions, entity: Entity, motion: *const Motion) bool {
        const track = self.trackOf(.{ .entity = entity }) orelse return false;
        const frames = self.leavingFrames(track, motion);
        if (frames <= 0) return false;
        const since = track.leaves orelse self.clock;
        track.leaves = since;
        self.is_moving = true;
        return @as(f32, @floatFromInt(self.clock -% since)) < frames;
    }

    /// It is so again before the widget had gone: it comes back from where it was.
    pub fn stays(self: *Motions, entity: Entity, motion: *const Motion) void {
        if (self.is_leaving) return;
        const track = self.trackOf(.{ .entity = entity }) orelse return;
        const since = track.leaves orelse return;
        const frames = @max(self.leavingFrames(track, motion), 1);
        const gone = @min(@as(f32, @floatFromInt(self.clock -% since)) / frames, 1);
        track.leaves = null;
        for (motion.getMoves(), track.rows[0..motion.getMoves().len]) |*move, *row| {
            if (move.on != .show or !row.is_on or move.kind == .count or move.kind.comesBack()) continue;
            const waits = framesOf(move.delay);
            row.began = self.clock -% @as(u32, @intFromFloat(@round(waits + framesOf(move.seconds) * (1 - gone))));
        }
        self.is_moving = true;
    }

    /// The screen itself comes back before it had gone, with its file read again as `to`.
    pub fn comeBack(self: *Motions, allocator: std.mem.Allocator, from: *const World, to: *const World) void {
        self.follow(allocator, from, to);
        self.stayAll(to);
    }

    /// The same, for a screen whose file was not read again.
    pub fn stayAll(self: *Motions, world: *const World) void {
        self.is_leaving = false;
        for (self.tracks.keys(), self.tracks.values()) |key, *track| {
            if (track.leaves == null) continue;
            self.stays(key.entity, world.getComponent(key.entity, Motion) orelse continue);
        }
    }

    /// **Nothing is known any more of what moved**: all of it stands, what goes is gone at
    /// once, and what is laid out next comes as it did the first time.
    pub fn forget(self: *Motions) void {
        self.tracks.clearRetainingCapacity();
        self.rows.clearRetainingCapacity();
        self.lists.clearRetainingCapacity();
        self.clock = 0;
        self.is_moving = false;
        self.is_counting = false;
    }

    /// The rows of a list from `next` on have not been there yet.
    pub fn meetList(self: *Motions, allocator: std.mem.Allocator, list: Entity, next: u32) error{OutOfMemory}!void {
        const place = try self.lists.getOrPut(allocator, list);
        if (!place.found_existing) place.value_ptr.* = .{ .pass = self.pass };
        place.value_ptr.pass = self.pass;
        place.value_ptr.next = next;
    }

    /// Whether a row is new in its list, and not only scrolled into sight.
    pub fn isNewRow(self: *const Motions, list: Entity, identity: u32) bool {
        const seen = self.lists.get(list) orelse return true;
        return identity >= seen.known;
    }

    /// A row is laid out, or drawn as it was the last time.
    pub fn meetRow(self: *Motions, allocator: std.mem.Allocator, list: Entity, identity: u32, is_laid: bool) error{OutOfMemory}!void {
        const place = try self.rows.getOrPut(allocator, .{ .entity = list, .row = identity });
        if (!place.found_existing or is_laid) place.value_ptr.laid = self.pass;
        place.value_ptr.pass = self.pass;
    }

    /// What a row's kept nodes are right for: another number says that it is laid out
    /// again, because nothing is known of what moves in it, or a number in it runs.
    pub fn rowStamp(self: *const Motions, list: Entity, identity: u32) u32 {
        if (!self.rows.contains(.{ .entity = list, .row = identity })) return ~self.pass | 1 << 31;
        if (!self.is_counting) return 0;
        for (self.tracks.keys(), self.tracks.values()) |key, *track| {
            if (key.row == identity and track.list == list and track.isCounting()) return @max(self.clock +% 1, 1);
        }
        return 0;
    }

    /// The layout is done: what it did not see is out of sight, and comes anew the next
    /// time.
    pub fn finish(self: *Motions) void {
        var index = self.tracks.count();
        while (index > 0) {
            index -= 1;
            const track = &self.tracks.values()[index];
            const last = if (track.list == null_entity) self.pass else blk: {
                const row = self.rows.get(.{ .entity = track.list, .row = self.tracks.keys()[index].row }) orelse break :blk self.pass;
                break :blk if (row.pass == self.pass) row.laid else self.pass;
            };
            if (track.pass == last) track.is_new = false else self.tracks.swapRemoveAt(index);
        }
        sweep(&self.rows, self.pass);
        sweep(&self.lists, self.pass);
    }

    fn sweep(map: anytype, pass: u32) void {
        var index = map.count();
        while (index > 0) {
            index -= 1;
            if (map.values()[index].pass != pass) map.swapRemoveAt(index);
        }
    }

    // ─── A frame ─────────────────────────────────────────────────────────────

    /// **One frame of everything that has begun.** True when the screen is to be laid out
    /// again for it: a number ran on, or something has gone.
    pub fn step(self: *Motions, world: *const World) bool {
        self.is_moving = false;
        self.is_counting = false;
        if (self.isEmpty()) return false;
        self.clock +%= 1;
        var is_moving = false;
        var is_counting = false;
        var lays_out = false;
        for (self.tracks.keys(), self.tracks.values()) |key, *track| {
            const motion = world.getComponent(key.entity, Motion) orelse continue;
            for (motion.getMoves(), track.rows[0..motion.getMoves().len]) |*move, *row| {
                if (self.stepRow(track, move, row)) is_moving = true;
            }
            if (track.leaves) |since| {
                is_moving = true;
                if (@as(f32, @floatFromInt(self.clock -% since)) >= self.leavingFrames(track, motion)) lays_out = true;
            }
            for (&track.counts) |*count| if (count.began != null) {
                lays_out = true;
                if (self.isOver(motion, count)) count.began = null else is_counting = true;
            };
        }
        for (self.lists.values()) |*list| list.known = list.next;
        self.is_moving = is_moving;
        self.is_counting = is_counting;
        return lays_out;
    }

    /// True while it is not at rest.
    fn stepRow(self: *const Motions, track: *const Track, move: *const Move, row: *Track.Row) bool {
        if (move.on.isHeld()) {
            const is_on = row.is_on and (move.on != .hover or track.is_pointed);
            const far = framesOf(move.delay) + @max(framesOf(move.seconds), 1);
            row.gone = std.math.clamp(row.gone + @as(f32, if (is_on) 1 else -1), 0, far);
            // It leaves where it is, whatever it waited for on the way there.
            if (!is_on and row.gone <= framesOf(move.delay)) row.gone = 0;
            return row.gone > 0;
        }
        const since = row.began orelse return false;
        const passed: f32 = @floatFromInt(self.clock -% since);
        const frames = @max(framesOf(move.seconds), 1);
        if (move.on == .always) {
            // One that need no longer go on ends where it began.
            if (row.is_on or passed < framesOf(move.delay) or @mod(passed - framesOf(move.delay), frames) != 0) return true;
        } else if (passed < self.framesFor(track, move)) return true;
        row.began = null;
        return false;
    }

    /// How long a movement takes with what comes before it, the last of `each` too.
    fn framesFor(_: *const Motions, track: *const Track, move: *const Move) f32 {
        return framesOf(move.delay) + framesOf(move.each) * @as(f32, @floatFromInt(track.many -| 1)) + framesOf(move.seconds);
    }

    fn leavingFrames(self: *const Motions, track: *const Track, motion: *const Motion) f32 {
        var most: f32 = 0;
        for (motion.getMoves(), track.rows[0..motion.getMoves().len]) |*move, *row| {
            if (move.on == .hide and row.is_on and !self.isStill(move)) most = @max(most, self.framesFor(track, move));
        }
        return most;
    }

    /// Whether the player's wish to keep things still is about this one.
    fn isStill(self: *const Motions, move: *const Move) bool {
        return self.is_calm and move.kind != .count and (move.kind != .fade or move.on == .always);
    }

    // ─── Screens and scripts ─────────────────────────────────────────────────

    /// **The screen itself goes**: every widget in sight that says how goes that way.
    /// False when none does, and nobody has to wait.
    pub fn leaveAll(self: *Motions, world: *const World) bool {
        for (self.tracks.keys(), self.tracks.values()) |key, *track| {
            const motion = world.getComponent(key.entity, Motion) orelse continue;
            if (self.leavingFrames(track, motion) <= 0) continue;
            if (track.leaves == null) track.leaves = self.clock;
            self.is_leaving = true;
            self.is_moving = true;
        }
        return self.is_leaving;
    }

    /// Whether the last of them has.
    pub fn isGone(self: *const Motions, world: *const World) bool {
        for (self.tracks.keys(), self.tracks.values()) |key, *track| {
            const since = track.leaves orelse continue;
            const motion = world.getComponent(key.entity, Motion) orelse continue;
            if (@as(f32, @floatFromInt(self.clock -% since)) < self.leavingFrames(track, motion)) return false;
        }
        return true;
    }

    /// A script says so. False when nothing of the widget waits for that.
    pub fn play(self: *Motions, world: *const World, entity: Entity) bool {
        var any = false;
        for (self.tracks.keys(), self.tracks.values()) |key, *track| {
            if (key.entity != entity) continue;
            const motion = world.getComponent(entity, Motion) orelse continue;
            for (motion.getMoves(), track.rows[0..motion.getMoves().len]) |*move, *row| {
                if (move.on != .call or !row.is_on) continue;
                self.start(row);
                any = true;
            }
        }
        return any;
    }

    // ─── What a painter is told ──────────────────────────────────────────────

    /// What a widget's movements do to it now; with a `place`, what those that are of
    /// `each` do to the thing at that place in it.
    pub fn shiftOf(self: *const Motions, track: *const Track, motion: *const Motion, place: ?u32) Shift {
        var out = Shift{};
        for (motion.getMoves(), track.rows[0..motion.getMoves().len]) |*move, *row| {
            if ((move.each > 0) != (place != null) or self.isStill(move)) continue;
            const share = self.shareOf(track, move, row, place orelse 0);
            if (share != 0) out.add(move, share);
        }
        return out;
    }

    /// How much of what a movement does is done: none of it is where the widget stands.
    fn shareOf(self: *const Motions, track: *const Track, move: *const Move, row: *const Track.Row, place: u32) f32 {
        const frames = @max(framesOf(move.seconds), 1);
        if (move.on.isHeld()) {
            return if (row.gone <= 0) 0 else eased(move.ease, (row.gone - framesOf(move.delay)) / frames);
        }
        const waits = framesOf(move.delay) + framesOf(move.each) * @as(f32, @floatFromInt(place));
        if (move.on == .hide) {
            const since = track.leaves orelse return 0;
            const passed = @as(f32, @floatFromInt(self.clock -% since)) - waits;
            if (passed <= 0) return 0;
            return if (move.kind.comesBack()) thereAndBack(move, passed, frames) else eased(move.ease, passed / frames);
        }
        const since = row.began orelse return 0;
        const passed = @as(f32, @floatFromInt(self.clock -% since)) - waits;
        if (move.on == .always) {
            if (passed <= 0) return 0;
            const turn = @mod(passed / frames, 1) * 2 * std.math.pi;
            return if (move.kind == .shake) @sin(turn) else (1 - @cos(turn)) / 2;
        }
        if (move.kind.comesBack()) return if (passed <= 0) 0 else thereAndBack(move, passed, frames);
        // It comes from there: what waits for its turn to come is not here yet.
        if (passed <= 0) return if (move.on == .show or passed == 0) 1 else 0;
        return 1 - eased(move.ease, passed / frames);
    }

    /// A pulse, a blink or a shake, once.
    fn thereAndBack(move: *const Move, passed: f32, frames: f32) f32 {
        const time = @min(passed / frames, 1);
        if (time >= 1) return 0;
        if (move.kind == .shake) return (1 - time) * @sin(passed / shake_frames * 2 * std.math.pi);
        return @sin(std.math.pi * eased(move.ease, time));
    }

    // ─── Numbers that run ────────────────────────────────────────────────────

    fn isOver(self: *const Motions, motion: *const Motion, count: *const Track.Count) bool {
        const since = count.began orelse return true;
        if (count.move >= motion.getMoves().len) return true;
        const move = &motion.getMoves()[count.move];
        return @as(f32, @floatFromInt(self.clock -% since)) >= framesOf(move.delay) + framesOf(move.seconds);
    }

    fn numberOf(self: *const Motions, motion: *const Motion, count: *const Track.Count) f64 {
        const since = count.began orelse return count.to;
        const move = &motion.getMoves()[@min(count.move, max_moves - 1)];
        const passed = @as(f32, @floatFromInt(self.clock -% since)) - framesOf(move.delay);
        const share = eased(if (move.ease == .back) .out else move.ease, passed / @max(framesOf(move.seconds), 1));
        return count.from + (count.to - count.from) * share;
    }
};

/// The numbers of one widget, as its words are written (`words.Scope.counts`).
pub const Counter = struct {
    motions: *Motions,
    track: *Track,
    motion: *const Motion,

    /// What stands in words while `name` runs to `value`; null when it does not run, and
    /// is written as ever.
    pub fn said(self: *const Counter, name: []const u8, value: f64) ?f64 {
        const count = self.countOf(name, value) orelse return null;
        return @round(self.motions.numberOf(self.motion, count) * count.parts) / count.parts;
    }

    /// The same for what is measured and not read: how full a bar is.
    pub fn running(self: *const Counter, name: []const u8, value: f64) ?f64 {
        const count = self.countOf(name, value) orelse return null;
        return self.motions.numberOf(self.motion, count);
    }

    /// The number called `name`, on its way to `value`; null when it is there.
    fn countOf(self: *const Counter, name: []const u8, value: f64) ?*const Track.Count {
        if (!std.math.isFinite(value)) return null;
        const hash = @max(std.hash.Wyhash.hash(5, name), 1);
        const count = for (&self.track.counts) |*count| {
            if (count.name == hash) break count;
        } else for (&self.track.counts) |*count| {
            if (count.name != 0) continue;
            count.* = .{ .name = hash, .from = value, .to = value };
            if (self.track.is_new) if (self.moveFor(.show)) |index| {
                const first = self.motion.getMoves()[index].amountOf();
                self.start(count, .{ .from = first, .was = first, .to = value }, index);
            };
            break count;
        } else return null;
        if (count.to != value) {
            const shown = self.motions.numberOf(self.motion, count);
            if (self.moveFor(if (value > count.to) .rise else .fall)) |index| {
                self.start(count, .{ .from = shown, .was = count.to, .to = value }, index);
            } else {
                count.* = .{ .name = hash, .from = value, .to = value };
            }
        }
        return if (self.motions.isOver(self.motion, count)) null else count;
    }

    /// It runs `from` where it is, which is on its way to what it `was` when that was not
    /// over yet.
    fn start(self: *const Counter, count: *Track.Count, way: struct { from: f64, was: f64, to: f64 }, index: usize) void {
        count.* = .{ .name = count.name, .from = way.from, .to = way.to, .parts = partsOf(way.was, way.to), .move = @intCast(index), .began = self.motions.clock };
        self.motions.is_counting = true;
    }

    /// The movement that counts then.
    fn moveFor(self: *const Counter, on: motion_mod.On) ?usize {
        for (self.motion.getMoves(), self.track.rows[0..self.motion.getMoves().len], 0..) |*move, *row, index| {
            if (move.kind != .count or !row.is_on) continue;
            if (move.on == on or (move.on == .change and on != .show)) return index;
        }
        return null;
    }
};

/// A number between two whole ones is whole while it runs, and one between two prices has
/// as many decimals as they do.
fn partsOf(one: f64, other: f64) f64 {
    var parts: f64 = 1;
    for (0..3) |_| {
        if (@round(one * parts) == one * parts and @round(other * parts) == other * parts) break;
        parts *= 10;
    }
    return parts;
}

test {
    _ = @import("motions_tests.zig");
}
