//! **What a laid-out time line is at a moment** (docs/STORY.md → "Time
//! lines"): the value of a track, the row that is on, the rows a step of the
//! clock goes over, and the picture the camera takes.
//!
//! Pure: a `Plan`, a time and (for the camera) a `Stage`. Everything a time
//! line does to the world comes from here, which is why the same time gives
//! the same world whichever way the clock got there.
const std = @import("std");
const euler = @import("../math/euler.zig");
const ease_mod = @import("ease.zig");
const camera_rig = @import("camera_rig.zig");
const sway = @import("sway.zig");
const file_mod = @import("timeline_file.zig");
const plan_mod = @import("timeline_plan.zig");

const Plan = plan_mod.Plan;
const Placed = plan_mod.Placed;
const Key = file_mod.Key;
const KeyValue = file_mod.KeyValue;
pub const View = camera_rig.View;
pub const Stage = camera_rig.Stage;

pub const ticks_per_second = plan_mod.ticks_per_second;

/// `seconds` on the clock's own grid, inside `0` to `length`.
pub fn snap(seconds: f64, length: f64) f64 {
    if (!std.math.isFinite(seconds)) return 0;
    const kept = std.math.clamp(seconds, 0, length);
    return @min(@round(kept * ticks_per_second) / ticks_per_second, length);
}

// ─── What a step goes over ───────────────────────────────────────────────────

/// The clock going from one time to another. Forwards it goes over everything
/// from `from` up to, but not including, `to`; the step after begins there. A
/// `last` step takes the end in too. Backwards it goes over the same rows the
/// other way, and its `first` step, from the very end, takes the end in.
pub const Step = struct {
    from: f64,
    to: f64,
    last: bool = false,
    first: bool = false,

    pub fn backwards(self: Step) bool {
        return self.to < self.from;
    }

    pub fn over(self: Step, at: f64) bool {
        if (self.backwards()) return at >= self.to and (at < self.from or (self.first and at == self.from));
        return at >= self.from and (at < self.to or (self.last and at == self.to));
    }
};

/// The rows of a sorted list the step goes over, in the order of time; walk
/// them from the end when it goes backwards.
pub fn crossed(comptime Row: type, rows: []const Placed(Row), step: Step) []const Placed(Row) {
    const first = lowerBound(Row, rows, @min(step.from, step.to));
    var end = first;
    while (end < rows.len and step.over(rows[end].on)) end += 1;
    return rows[first..end];
}

/// The first row at or after `time`.
fn lowerBound(comptime Row: type, rows: []const Placed(Row), time: f64) usize {
    var low: usize = 0;
    var high: usize = rows.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (rows[middle].on < time) low = middle + 1 else high = middle;
    }
    return low;
}

/// The last row that has started and is not over, or null.
pub fn current(comptime Row: type, rows: []const Placed(Row), time: f64) ?*const Placed(Row) {
    var index = upperBound(Row, rows, time);
    while (index > 0) {
        index -= 1;
        if (time < rows[index].until) return &rows[index];
    }
    return null;
}

/// The last row the clock has gone over: not one that starts at `time` itself.
pub fn passed(comptime Row: type, rows: []const Placed(Row), time: f64) ?*const Placed(Row) {
    const end = lowerBound(Row, rows, time);
    return if (end == 0) null else &rows[end - 1];
}

/// The last row that has started, over or not.
pub fn latest(comptime Row: type, rows: []const Placed(Row), time: f64) ?*const Placed(Row) {
    const end = upperBound(Row, rows, time);
    return if (end == 0) null else &rows[end - 1];
}

/// The row that is on, or was on last when none is: what a track of rows left
/// behind, whether every step of the way was seen or none.
pub fn lastOn(comptime Row: type, rows: []const Placed(Row), time: f64) ?usize {
    var last: ?usize = null;
    var index = upperBound(Row, rows, time);
    while (index > 0) {
        index -= 1;
        if (time < rows[index].until) return index;
        if (last == null or rows[index].until > rows[last.?].until) last = index;
    }
    return last;
}

/// The first row after `time`.
fn upperBound(comptime Row: type, rows: []const Placed(Row), time: f64) usize {
    var low: usize = 0;
    var high: usize = rows.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (rows[middle].on <= time) low = middle + 1 else high = middle;
    }
    return low;
}

// ─── Tracks ──────────────────────────────────────────────────────────────────

/// What a track's field is at `time`, or null while nothing holds it yet.
/// `rotation` says the field is a quaternion: the answer then is one, and
/// degrees are turned into it after they are mixed, so a key may ask for more
/// than one turn.
pub fn valueAt(track: *const plan_mod.Track, time: f64, rotation: bool) ?KeyValue {
    var segment: ?*const plan_mod.Segment = null;
    for (track.segments) |*each| {
        if (each.on <= time) segment = each else break;
    }
    const keys = (segment orelse return null).keys;
    if (keys.len == 0) return null;
    const value = keysAt(keys, @min(time, segment.?.until), rotation);
    if (!rotation or value != .lanes) return value;
    return .{ .lanes = .{ .values = quaternionOf(value.lanes), .count = 4 } };
}

/// The value of the last key at or before `time` that `fits`, for a field that can't be
/// what `valueAt` says; null when there is none.
pub fn lastFitting(track: *const plan_mod.Track, time: f64, rotation: bool, context: anytype, comptime fits: fn (@TypeOf(context), KeyValue) bool) ?KeyValue {
    var found: ?KeyValue = null;
    for (track.segments) |*segment| {
        if (segment.on > time) break;
        for (segment.keys) |*key| {
            if (key.at > @min(time, segment.until)) break;
            const value: KeyValue = if (rotation and key.value == .lanes)
                .{ .lanes = .{ .values = quaternionOf(key.value.lanes), .count = 4 } }
            else
                key.value;
            if (fits(context, value)) found = value;
        }
    }
    return found;
}

fn keysAt(keys: []const Key, time: f64, rotation: bool) KeyValue {
    var after: usize = 0;
    while (after < keys.len and keys[after].at <= time) after += 1;
    if (after == 0) return keys[0].value;
    const before = after - 1;
    if (after == keys.len) return keys[before].value;
    const start = &keys[before];
    const end = &keys[after];
    const span = end.at - start.at;
    // Two keys at one time are a jump: the search above took the later one.
    const progress = (time - start.at) / span;
    switch (start.value) {
        .number => |first| {
            if (end.value != .number) return start.value;
            const second = end.value.number;
            if (!flows(end)) return .{ .number = first + (second - first) * amountOf(end, progress) };
            const leave = slopeAt(keys, before, numberOf, 0);
            const arrive = slopeAt(keys, after, numberOf, 0);
            return .{ .number = cubic(first, second, leave * span, arrive * span, progress) };
        },
        .lanes => |first| {
            if (end.value != .lanes) return start.value;
            const second = end.value.lanes;
            if (rotation and (first.count == 4 or second.count == 4)) {
                // A quaternion turns the short way at the ease's pace; its
                // lanes mean nothing one by one.
                const amount: f32 = @floatCast(amountOf(end, progress));
                return .{ .lanes = .{ .values = camera_rig.between(quaternionOf(first), quaternionOf(second), amount), .count = 4 } };
            }
            var out: KeyValue.Lanes = .{ .count = first.count };
            for (0..@min(first.count, second.count)) |lane| {
                const low: f64 = first.values[lane];
                const high: f64 = second.values[lane];
                if (!flows(end)) {
                    out.values[lane] = @floatCast(low + (high - low) * amountOf(end, progress));
                    continue;
                }
                const leave = slopeAt(keys, before, laneOf, lane);
                const arrive = slopeAt(keys, after, laneOf, lane);
                out.values[lane] = @floatCast(cubic(low, high, leave * span, arrive * span, progress));
            }
            return .{ .lanes = out };
        },
        // On or off, a name, an entity: there is no halfway.
        .flag, .text => return start.value,
    }
}

fn amountOf(key: *const Key, progress: f64) f64 {
    if (key.curve) |curve| return ease_mod.drawn(curve, progress);
    return ease_mod.apply(key.ease, progress);
}

/// Whether the way into a key is part of one smooth line through its neighbours.
fn flows(key: *const Key) bool {
    return key.ease == .smooth and key.curve == null;
}

fn quaternionOf(lanes: KeyValue.Lanes) [4]f32 {
    if (lanes.count == 4) return lanes.values;
    return euler.quatFromDegrees(.{ lanes.values[0], lanes.values[1], lanes.values[2] });
}

const LaneReader = *const fn (key: *const Key, lane: usize) ?f64;

fn numberOf(key: *const Key, lane: usize) ?f64 {
    _ = lane;
    return if (key.value == .number) key.value.number else null;
}

fn laneOf(key: *const Key, lane: usize) ?f64 {
    if (key.value != .lanes or lane >= key.value.lanes.count) return null;
    return key.value.lanes.values[lane];
}

/// How fast a value goes through a key, a second: level at the ends of the
/// track and where the value turns back, between the two sides' speeds
/// everywhere else. The mean is the weighted harmonic one, which never lets
/// the curve past the value of a key.
fn slopeAt(keys: []const Key, index: usize, read: LaneReader, lane: usize) f64 {
    if (index == 0 or index + 1 >= keys.len) return 0;
    const here = read(&keys[index], lane) orelse return 0;
    const before = read(&keys[index - 1], lane) orelse return 0;
    const after = read(&keys[index + 1], lane) orelse return 0;
    // A hold into this key, or out of it, is a stop.
    if (keys[index].ease == .step or keys[index + 1].ease == .step) return 0;
    const left_span = keys[index].at - keys[index - 1].at;
    const right_span = keys[index + 1].at - keys[index].at;
    if (!(left_span > 0) or !(right_span > 0)) return 0;
    const left = (here - before) / left_span;
    const right = (after - here) / right_span;
    if (left * right <= 0) return 0;
    const left_weight = 2 * right_span + left_span;
    const right_weight = right_span + 2 * left_span;
    return (left_weight + right_weight) / (left_weight / left + right_weight / right);
}

/// The cubic from `start` to `end` that leaves and arrives at the given speeds.
fn cubic(start: f64, end: f64, leave: f64, arrive: f64, progress: f64) f64 {
    const square = progress * progress;
    const cube = square * progress;
    return start * (2 * cube - 3 * square + 1) + leave * (cube - 2 * square + progress) +
        end * (3 * square - 2 * cube) + arrive * (cube - square);
}

// ─── The picture ─────────────────────────────────────────────────────────────

/// Most glides still running when the next one starts that are followed; past
/// it the oldest counts as arrived.
const max_glides: usize = 4;

/// The shot that is on at `time`, by its place in `plan.shots`; the last one
/// stays on at the very end. Null while there is none.
pub fn shotAt(plan: *const Plan, time: f64) ?usize {
    const end = upperBound(file_mod.Shot, plan.shots, time);
    if (end == 0) return null;
    const shot = &plan.shots[end - 1];
    if (time < shot.until or shot.until >= plan.length) return end - 1;
    return null;
}

/// What the camera of the time line sees at `time`, or null when the picture
/// is the player's own: no shot is on, or the last one has given it back.
pub fn pictureAt(plan: *const Plan, time: f64, stage: Stage) ?View {
    const index = shotAt(plan, time) orelse return null;
    if (isPlayers(plan, index, time)) return null;
    var view = shotView(plan, index, time, stage, 0) orelse return null;
    for (plan.shakes, 0..) |*shake, seed| {
        if (shake.on > time) break;
        const seconds = shake.row.@"for";
        if (!(seconds > 0) or time >= shake.row.at + seconds) continue;
        const along = (time - shake.row.at) / seconds;
        view = camera_rig.swayed(view, sway.shake(time, along, shake.row.strength, @intCast(seed)));
    }
    return view;
}

/// Whether the shot is the player's camera with nothing left to glide.
fn isPlayers(plan: *const Plan, index: usize, time: f64) bool {
    const shot = &plan.shots[index];
    return shot.row.givesBack() and time - shot.on >= shot.row.blend;
}

fn shotView(plan: *const Plan, index: usize, time: f64, stage: Stage, depth: usize) ?View {
    const shot = &plan.shots[index];
    const here = camera_rig.view(&shot.row, time, stage, @intCast(index));
    const since = time - shot.on;
    if (since >= shot.row.blend or depth >= max_glides) return here;
    const amount: f32 = @floatCast(ease_mod.apply(shot.row.ease, since / shot.row.blend));
    // From the shot before, which goes on moving under the glide; from the
    // player's camera when there was none.
    const before = if (index > 0 and plan.shots[index - 1].until >= shot.on)
        shotView(plan, index - 1, time, stage, depth + 1)
    else
        stage.camera(stage.ctx, file_mod.Shot.game_camera);
    return camera_rig.blend(before orelse return here, here, amount);
}

/// Whether the picture jumps between two times: a cut, not a glide. What is
/// drawn between them must not be mixed (docs/RENDERING.md → "Smooth motion").
pub fn cutsBetween(plan: *const Plan, before: ?f64, now: f64) bool {
    const index = shotAt(plan, now);
    const previous = if (before) |time| shotAt(plan, time) else null;
    if (index == null) {
        const left = previous orelse return false;
        return !isPlayers(plan, left, before.?);
    }
    if (previous != null and previous.? == index.?) return false;
    return plan.shots[index.?].row.blend <= 0;
}

/// How much of the dark bars is in, 0 to 1: they come in with the film and go
/// as the picture is given back to the player.
pub fn barsAt(plan: *const Plan, time: f64) f32 {
    if (plan.bars == null) return 0;
    const back = plan.handBack();
    const comes = time / bars_seconds;
    const goes = 1 - (time - back) / bars_seconds;
    return @floatCast(ease_mod.apply(.smooth, @min(comes, goes)));
}

/// Seconds the bars take to come in and to go.
const bars_seconds: f64 = 0.5;

pub const Cover = struct { color: [3]f32 = .{ 0, 0, 0 }, amount: f32 = 0 };

/// The colour over the picture at `time`.
pub fn coverAt(plan: *const Plan, time: f64) Cover {
    const fade = latest(file_mod.Fade, plan.fades, time) orelse return .{};
    const seconds = fade.row.@"for";
    const progress = if (seconds > 0) std.math.clamp((time - fade.row.at) / seconds, 0, 1) else 1;
    const from: f64 = fade.row.from;
    const to: f64 = fade.row.to;
    return .{ .color = fade.row.color, .amount = @floatCast(from + (to - from) * progress) };
}

/// Seconds the picture is covered for at least, or it is a flash.
const flash_seconds: f64 = 0.5;

/// Whether what covers the picture at `time` comes and is gone again so soon that it
/// blinks: a bolt or a blow, and not the dark a film begins in, ends in or has between
/// two places.
pub fn isFlashAt(plan: *const Plan, time: f64) bool {
    var first = upperBound(file_mod.Fade, plan.fades, time);
    if (first == 0) return false;
    first -= 1;
    var last = first;
    while (first > 0 and plan.fades[first - 1].row.to > 0) first -= 1;
    while (plan.fades[last].row.to > 0) {
        last += 1;
        if (last == plan.fades.len) return false;
    }
    const start = plan.fades[first].row.at;
    const end = plan.fades[last].row.at + plan.fades[last].row.@"for";
    return start > 0 and end - start < flash_seconds;
}

test {
    _ = @import("timeline_eval_tests.zig");
}
