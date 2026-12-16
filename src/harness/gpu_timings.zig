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

/// Passes a frame is split into, by name; a frame with more folds the rest
/// into `other`.
pub const max_passes = 40;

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

/// Every pass of one name in one frame.
pub const Pass = struct {
    name: Name = .{},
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

/// One frame, in the order its passes first ran.
pub const Frame = struct {
    passes: [max_passes]Pass = @splat(.{}),
    len: u32 = 0,
    /// From the first pass's start to the last one's end: the passes and what
    /// ran between them (uploads, copies, barriers). Null when the GPU gave no
    /// time for one of them.
    span_ns: ?u64 = null,
    /// Passes run, all names together.
    count: u32 = 0,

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

    pub fn slice(self: *const Frame) []const Pass {
        return self.passes[0..self.len];
    }
};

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
    /// A running mean over about the last half second, for a live panel.
    recent_ns: f64 = 0,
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

/// The frames since the last `reset`, added up.
pub const Timings = struct {
    rows: [max_passes]Row = @splat(.{}),
    len: u32 = 0,
    /// Frames noted, and how many of them have the whole frame's time.
    frames: u64 = 0,
    timed: u64 = 0,
    total_ns: u64 = 0,
    best_ns: u64 = std.math.maxInt(u64),
    recent_ns: f64 = 0,
    /// The last frame's passes, all names together.
    count: u32 = 0,

    /// One frame in this many is what `recent` weighs a new one at.
    const recent_frames = 30.0;

    pub fn reset(self: *Timings) void {
        self.* = .{};
    }

    pub fn note(self: *Timings, frame: *const Frame) void {
        if (frame.len == 0) return;
        self.frames += 1;
        if (frame.span_ns) |span_ns| {
            self.timed += 1;
            self.total_ns += span_ns;
            self.best_ns = @min(self.best_ns, span_ns);
            self.recent_ns = blend(self.recent_ns, span_ns, self.timed == 1);
        }
        self.count = frame.count;
        for (frame.slice()) |*pass| {
            const row = self.rowFor(&pass.name) orelse continue;
            row.frames += 1;
            if (pass.untimed == 0) {
                row.timed += 1;
                row.total_ns += pass.ns;
                row.best_ns = @min(row.best_ns, pass.ns);
                row.recent_ns = blend(row.recent_ns, pass.ns, row.timed == 1);
            }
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
    }

    pub fn slice(self: *const Timings) []const Row {
        return self.rows[0..self.len];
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

    fn blend(old: f64, ns: u64, first: bool) f64 {
        const value: f64 = @floatFromInt(ns);
        return if (first) value else old + (value - old) / recent_frames;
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
