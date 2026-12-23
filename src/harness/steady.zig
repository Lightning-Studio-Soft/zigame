//! **What the frames of the last second take, without the few that stood
//! out** (docs/TESTING.md → "Why is it slow?"): the step that loaded a level,
//! the picture drawn before its shaders were made. A person sees each of them
//! as a stutter, and it is told as one (`frame_history.zig`); a game that is
//! fast in every other frame is not slow for it.
const std = @import("std");

/// Frames a steady number is made of: a second, at sixty a second.
pub const frames = 60;

/// The first ones after a start may all be such: the level is loaded, the
/// shaders are made, the textures are sent, and the graphics card was asleep.
pub const first_frames = 6;

/// A frame stands out when it takes this many times as long as the others
/// do, and longer than them by this much.
pub const stands_out_times = 1.75;
pub const stands_out_ns = 4 * std.time.ns_per_ms;

pub fn standsOut(cost_ns: f64, usual_ns: f64) bool {
    return cost_ns > usual_ns * stands_out_times and cost_ns > usual_ns + stands_out_ns;
}

/// Which of `costs`, the oldest first, count: all but those that stand out.
/// `from_start`: the first of them is the first there was. More than a tenth
/// of them are no stutter but what the game is like, and count.
pub fn mark(costs: []const u64, from_start: bool, counts: []bool) void {
    std.debug.assert(costs.len <= frames and costs.len == counts.len);
    @memset(counts, true);
    if (costs.len < 2) return;
    if (from_start) {
        // Each of the first against the quickest after it.
        var quickest = costs[costs.len - 1];
        var index = costs.len - 1;
        while (index > 0) {
            index -= 1;
            if (index < first_frames and longer(costs[index], quickest)) counts[index] = false;
            quickest = @min(quickest, costs[index]);
        }
    }
    var sorted: [frames]u64 = undefined;
    var len: usize = 0;
    for (costs, counts) |cost, count| if (count) {
        sorted[len] = cost;
        len += 1;
    };
    std.mem.sort(u64, sorted[0..len], {}, std.sort.asc(u64));
    const middle = sorted[(len - 1) / 2];
    var odd: usize = 0;
    for (sorted[0..len]) |cost| odd += @intFromBool(longer(cost, middle));
    if (odd > @max(len / 10, 1)) return;
    for (costs, counts) |cost, *count| {
        if (longer(cost, middle)) count.* = false;
    }
}

fn longer(cost_ns: u64, usual_ns: u64) bool {
    return standsOut(@floatFromInt(cost_ns), @floatFromInt(usual_ns));
}

/// The mean of those that count. 0 for none.
pub fn mean(costs: []const u64, counts: []const bool) f64 {
    var sum: f64 = 0;
    var len: f64 = 0;
    for (costs, counts) |cost, count| if (count) {
        sum += @floatFromInt(cost);
        len += 1;
    };
    return if (len == 0) 0 else sum / len;
}

/// The mean of costs as they come, however many: second by second, each
/// without what stood out in it.
pub const Running = struct {
    costs: [frames]u64 = undefined,
    len: usize = 0,
    /// The first cost there was is among those that wait.
    from_start: bool = true,
    sum: f64 = 0,
    count: f64 = 0,

    pub fn add(self: *Running, cost_ns: u64) void {
        self.costs[self.len] = cost_ns;
        self.len += 1;
        if (self.len == frames) self.close();
    }

    fn close(self: *Running) void {
        const held = self.costs[0..self.len];
        var counts: [frames]bool = undefined;
        mark(held, self.from_start, counts[0..held.len]);
        for (held, counts[0..held.len]) |cost, counted| if (counted) {
            self.sum += @floatFromInt(cost);
            self.count += 1;
        };
        self.from_start = false;
        self.len = 0;
    }

    /// In milliseconds. Null: nothing was added.
    pub fn meanMs(self: *Running) ?f64 {
        if (self.len != 0) self.close();
        return if (self.count == 0) null else self.sum / self.count / std.time.ns_per_ms;
    }
};

test {
    _ = @import("steady_tests.zig");
}
