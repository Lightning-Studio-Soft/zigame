//! **The sounds of a tick that runs again** (docs/NETWORKING.md → "Rollback").
//!
//! A rollback puts the world back and runs its last ticks a second time, but
//! what those ticks started has been heard since. So the mixer remembers who
//! started what: a tick that runs again and asks for the same clip is given the
//! sound that is already playing, with the handle it would have had if nothing
//! had gone wrong, and what nobody asks for again is stopped. It remembers too
//! how each tick found the desk: what no component says, and no save has.
//! What such a tick stopped is in `kept.zig`.
//!
//! Plain memory, no miniaudio: `AudioEngine` does the starting and stopping.
const std = @import("std");
const buses = @import("buses.zig");

/// Ticks remembered: twice what a rollback goes back.
pub const window: usize = 16;
/// Sounds remembered: twice what the mixer plays at once.
pub const capacity: usize = 128;
/// Sounds with a handle that a tick can find playing (`AudioEngine.max_one_shots`).
pub const most_sounds: usize = 64;
/// The mark on the handle of a sound nobody has asked for again yet.
pub const waiting_bit: u32 = 0x8000_0000;

/// What is set of a sound with a handle.
pub const Setting = struct {
    handle: u32,
    volume: f32,
    pitch: f32,
    /// Where it is in the world; null is flat in the mix.
    place: ?[3]f32,
    paused: bool,
    /// Where in its clip it was paused, in frames.
    paused_at: u64,
};

/// **The desk as a tick found it**: the sounds with handles, and the buses.
pub const Desk = struct {
    sounds: [most_sounds]Setting,
    count: usize,
    master: f32,
    volumes: [buses.max_buses]f32,
    paused: [buses.max_buses]bool,

    pub fn find(self: *const Desk, handle: u32) ?*const Setting {
        for (self.sounds[0..self.count]) |*one| {
            if (one.handle == handle) return one;
        }
        return null;
    }
};

const Started = struct {
    tick: u64,
    handle: u32,
    clip: u32,
};

const First = struct { tick: u64, handle: u32 };

pub const Rerun = struct {
    /// The tick being run; null outside a rollback match, where nothing is kept.
    tick: ?u64 = null,
    /// The last ticks run and the handle each began with, oldest first.
    first: [window]First = undefined,
    first_count: usize = 0,
    /// How each of those found the desk (`desk`).
    desks: [window]Desk = undefined,
    /// Oldest first; past the last, the oldest is forgotten.
    started: [capacity]Started = undefined,
    count: usize = 0,
    /// Ticks are running again.
    again: bool = false,

    /// A tick begins, and the next handle is `handle`.
    pub fn begin(self: *Rerun, tick: u64, handle: u32) void {
        self.tick = tick;
        // Run again: what was known of it and of every later one is over.
        while (self.first_count > 0 and self.first[self.first_count - 1].tick >= tick) self.first_count -= 1;
        if (self.first_count == window) {
            std.mem.copyForwards(First, self.first[0 .. window - 1], self.first[1..window]);
            self.first_count -= 1;
        }
        self.first[self.first_count] = .{ .tick = tick, .handle = handle };
        self.first_count += 1;
    }

    /// The desk as `tick`, one of the last run, found it; to be filled in when it begins.
    pub fn desk(self: *Rerun, tick: u64) *Desk {
        return &self.desks[@intCast(tick % window)];
    }

    /// The ticks that can still be taken back, oldest first.
    pub fn ticks(self: *const Rerun) []const First {
        return self.first[0..self.first_count];
    }

    /// The match is over: nothing is kept.
    pub fn end(self: *Rerun) void {
        self.tick = null;
        self.first_count = 0;
        self.count = 0;
        self.again = false;
    }

    /// The match went back to before `tick`: the handle it began with, or null
    /// when that is forgotten (and nothing changes). What was started since
    /// waits to be asked for again.
    pub fn goBack(self: *Rerun, tick: u64) ?u32 {
        const handle = for (self.first[0..self.first_count]) |one| {
            if (one.tick == tick) break one.handle;
        } else return null;
        for (self.started[0..self.count]) |*one| {
            if (one.tick >= tick) one.handle |= waiting_bit;
        }
        self.again = true;
        return handle;
    }

    /// A sound of `clip` started as `handle`.
    pub fn note(self: *Rerun, clip: []const u8, handle: u32) void {
        const tick = self.tick orelse return;
        if (self.count == capacity) self.remove(0);
        self.started[self.count] = .{ .tick = tick, .handle = handle, .clip = hashOf(clip) };
        self.count += 1;
    }

    /// The sound of `clip` that waits, now `handle`; null when none does and
    /// the clip starts from its beginning.
    pub fn claim(self: *Rerun, clip: []const u8, handle: u32) ?u32 {
        if (!self.again) return null;
        const hash = hashOf(clip);
        for (self.started[0..self.count]) |*one| {
            if (one.handle & waiting_bit == 0 or one.clip != hash) continue;
            const old = one.handle;
            one.* = .{ .tick = self.tick.?, .handle = handle, .clip = hash };
            return old;
        }
        return null;
    }

    /// Every tick has run again: what nobody asked for did not happen.
    pub fn caughtUp(self: *Rerun) void {
        var index: usize = 0;
        while (index < self.count) {
            if (self.started[index].handle & waiting_bit == 0) index += 1 else self.remove(index);
        }
        self.again = false;
    }

    fn remove(self: *Rerun, index: usize) void {
        std.mem.copyForwards(Started, self.started[index .. self.count - 1], self.started[index + 1 .. self.count]);
        self.count -= 1;
    }
};

fn hashOf(clip: []const u8) u32 {
    return @truncate(std.hash.Wyhash.hash(0x736f_756e, clip));
}

test "a tick run again is given its sounds back under the handles they had" {
    var rerun = Rerun{};
    var next: u32 = 40;
    // Three ticks: a step, a shot and a step, nothing.
    for ([_][]const []const u8{ &.{"step"}, &.{ "shot", "step" }, &.{} }, 100..) |clips, tick| {
        rerun.begin(tick, next);
        for (clips) |clip| {
            try std.testing.expectEqual(@as(?u32, null), rerun.claim(clip, next));
            rerun.note(clip, next);
            next += 1;
        }
    }
    try std.testing.expectEqual(@as(?u32, null), rerun.goBack(80));
    // Back to 101: this time nobody shot, and the step is a tick later.
    next = rerun.goBack(101).?;
    try std.testing.expectEqual(@as(u32, 41), next);
    rerun.begin(101, next);
    rerun.begin(102, next);
    try std.testing.expectEqual(@as(?u32, 42 | waiting_bit), rerun.claim("step", next));
    try std.testing.expectEqual(@as(?u32, null), rerun.claim("step", next + 1));
    rerun.caughtUp();
    try std.testing.expect(!rerun.again);
    try std.testing.expectEqual(@as(usize, 2), rerun.count);
    for (rerun.started[0..2], [_]u32{ 40, 41 }) |one, handle| try std.testing.expectEqual(handle, one.handle);
    // Back again, to a tick whose first handle moved with it.
    try std.testing.expectEqual(@as(?u32, 41), rerun.goBack(102));
}

test "outside a rollback nothing is remembered, and in one the oldest is forgotten" {
    var rerun = Rerun{};
    rerun.note("step", 1);
    try std.testing.expectEqual(@as(usize, 0), rerun.count);
    for (0..capacity + 40) |index| {
        rerun.begin(index, @intCast(index + 1));
        rerun.note("step", @intCast(index + 1));
    }
    try std.testing.expectEqual(capacity, rerun.count);
    try std.testing.expectEqual(window, rerun.first_count);
    try std.testing.expectEqual(@as(u32, 41), rerun.started[0].handle);
    try std.testing.expectEqual(@as(?u32, null), rerun.goBack(100));
    try std.testing.expectEqual(@as(?u32, capacity + 40 - window + 1), rerun.goBack(capacity + 40 - window));
}
