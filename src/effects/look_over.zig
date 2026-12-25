//! **What a strip of pictures says in numbers** (docs/EFFECTS.md -> "Looking
//! at one"): how much of each picture the effect covers, how bright it is and
//! where, held against the same picture without it — and, from all of them,
//! what somebody who looks at it would say first: nothing shows, it is faint,
//! it is all white, it never ends. An agent that cannot see still gets that
//! far. Whether it is cut off or too short, only a look at the picture tells.
const std = @import("std");
const definition_mod = @import("definition.zig");

const Allocator = std.mem.Allocator;
const Definition = definition_mod.Definition;

/// A pixel that changed by less than this (of 255) is as it was.
const changed_by = 10;
/// As bright as a screen gets.
const white = 250;
/// The share of a picture that is its edge.
const at_edge = 0.005;
/// What flew far from the rest is a few specks when it is less than one pixel
/// in so many of those that changed.
const specks_of = 5;

/// One picture of an effect against the same one without it.
pub const Frame = struct {
    /// Seconds after the effect began.
    seconds: f32 = 0,
    /// The share of the picture that is not as it was.
    covered: f32 = 0,
    /// How much the strongest fifth of those pixels changed, 0..1: a wide soft
    /// edge does not hide a strong middle.
    strong: f32 = 0,
    /// The share of them that is plain white.
    blown: f32 = 0,
    /// Where they are, as shares of the picture: left, top, right, bottom. The
    /// last few that lie far from the rest are left out.
    box: [4]f32 = .{ 1, 1, 0, 0 },

    pub fn shows(self: *const Frame) bool {
        return self.covered > 0.0004;
    }
};

/// Hold `picture` against `empty`, both RGBA8 of `width` by `height`.
pub fn measure(allocator: Allocator, empty: []const u8, picture: []const u8, width: usize, height: usize) error{OutOfMemory}!Frame {
    std.debug.assert(empty.len == picture.len and picture.len == width * height * 4);
    const lines = try allocator.alloc(Line, width + height);
    defer allocator.free(lines);
    @memset(lines, .{});
    const columns = lines[0..width];
    const rows = lines[width..];
    var changed: u64 = 0;
    var by: u64 = 0;
    var blown: u64 = 0;
    var by_strength: [256]u32 = @splat(0);
    for (0..width * height) |index| {
        var most: u32 = 0;
        var least: u32 = 255;
        for (empty[index * 4 ..][0..3], picture[index * 4 ..][0..3]) |before, after| {
            most = @max(most, @abs(@as(i32, before) - @as(i32, after)));
            least = @min(least, after);
        }
        if (most < changed_by) continue;
        changed += 1;
        by += most;
        by_strength[most] += 1;
        if (least >= white) blown += 1;
        for ([_]*Line{ &columns[index % width], &rows[index / width] }) |line| {
            line.by += most;
            line.changed += 1;
        }
    }
    var out: Frame = .{};
    if (changed == 0) return out;
    const all: f32 = @floatFromInt(width * height);
    const count: f32 = @floatFromInt(changed);
    out.covered = count / all;
    out.strong = strongest(&by_strength, @max(changed / 5, 1)) / 255;
    out.blown = @as(f32, @floatFromInt(blown)) / count;
    const across = spanOf(columns, .{ .by = by, .changed = changed });
    const down = spanOf(rows, .{ .by = by, .changed = changed });
    out.box = .{ across[0], down[0], across[1], down[1] };
    return out;
}

/// What of a picture's column or row is not as it was: how much all of its
/// pixels changed together, and how many did.
const Line = struct { by: u64 = 0, changed: u64 = 0 };

/// How much the `wanted` pixels that changed most did, on average, of a count
/// of pixels for each strength.
fn strongest(by_strength: *const [256]u32, wanted: u64) f32 {
    var left = wanted;
    var sum: u64 = 0;
    for (0..256) |down| {
        const strength = 255 - down;
        const taken = @min(left, by_strength[strength]);
        sum += taken * strength;
        left -= taken;
        if (left == 0) break;
    }
    return @as(f32, @floatFromInt(sum)) / @as(f32, @floatFromInt(wanted - left));
}

/// Where along `lines` it is: nearly all of it, or, when that is a dense part
/// and a few specks that flew far from it, the dense part with room round it.
/// Thin smoke over a bright fire is no speck: hardly any of the light, and
/// yet most of what there is.
fn spanOf(lines: []const Line, whole: Line) [2]f32 {
    const all = within(lines, whole.by, 60);
    const most = within(lines, whole.by, 8);
    const room = 0.35 * (most[1] - most[0]);
    if (most[1] - most[0] + 2 * room > 0.65 * (all[1] - all[0])) return all;
    const dense: [2]f32 = .{ @max(all[0], most[0] - room), @min(all[1], most[1] + room) };
    const long: f32 = @floatFromInt(lines.len);
    var outside: u64 = 0;
    for (lines, 0..) |line, index| {
        const at = (@as(f32, @floatFromInt(index)) + 0.5) / long;
        if (at < dense[0] or at > dense[1]) outside += line.changed;
    }
    return if (outside * specks_of > whole.changed) all else dense;
}

/// Between which shares of `lines` all but one part in `parts` at each end
/// lies, by how much they changed.
fn within(lines: []const Line, whole: u64, parts: u64) [2]f32 {
    const spare = whole / parts;
    var before: u64 = 0;
    var first: usize = 0;
    while (first + 1 < lines.len and before + lines[first].by <= spare) : (first += 1) before += lines[first].by;
    var after: u64 = 0;
    var last = lines.len;
    while (last > first + 1 and after + lines[last - 1].by <= spare) : (last -= 1) after += lines[last - 1].by;
    const long: f32 = @floatFromInt(lines.len);
    return .{ @as(f32, @floatFromInt(first)) / long, @as(f32, @floatFromInt(last)) / long };
}

/// The box round what `frames` cover together; null when nothing ever shows.
pub fn together(frames: []const Frame) ?[4]f32 {
    var out: [4]f32 = .{ 1, 1, 0, 0 };
    for (frames) |*frame| {
        if (!frame.shows()) continue;
        out = .{ @min(out[0], frame.box[0]), @min(out[1], frame.box[1]), @max(out[2], frame.box[2]), @max(out[3], frame.box[3]) };
    }
    return if (out[0] < out[2] and out[1] < out[3]) out else null;
}

/// Whether what lies in `box` goes on past the edge of the picture.
pub fn isCut(box: *const [4]f32) bool {
    return box[0] <= at_edge or box[1] <= at_edge or box[2] >= 1 - at_edge or box[3] >= 1 - at_edge;
}

/// Seconds after which nothing of `frames` shows any more: the first picture
/// after the last that does, or the last of all.
pub fn endOf(frames: []const Frame) f32 {
    var shown = frames.len;
    while (shown > 0 and !frames[shown - 1].shows()) shown -= 1;
    return frames[@min(shown, frames.len - 1)].seconds;
}

/// What stands out in `frames` of `definition`, the last of them `over` when
/// nothing of it was left to come; in sentences held by `arena`.
pub fn notes(arena: Allocator, definition: *const Definition, frames: []const Frame, over: bool) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var first: ?usize = null;
    var last: usize = 0;
    var most: Frame = .{};
    var blown: ?*const Frame = null;
    for (frames, 0..) |*frame, index| {
        if (!frame.shows()) continue;
        if (first == null) first = index;
        last = index;
        if (frame.covered * frame.strong > most.covered * most.strong) most = frame.*;
        if (frame.blown > 0.45 and (blown == null or frame.blown > blown.?.blown)) blown = frame;
    }
    const begins = first orelse {
        try out.append(arena, "nothing of it shows in any of these pictures: is it too small, too short, the colour of what is behind it, or behind something?");
        return out.items;
    };
    if (!definition.loop and begins > 0 and frames[begins].seconds > 0.3) try out.append(arena, try std.fmt.allocPrint(arena, "nothing shows before {d:.2} s: a player who triggers it waits that long", .{frames[begins].seconds}));
    if (most.strong < 0.09) try out.append(arena, try std.fmt.allocPrint(arena, "it is faint: at its strongest the picture changes by {d:.0} % where it is; more `glow`, a stronger colour or more particles help", .{most.strong * 100}));
    if (blown) |frame| try out.append(arena, try std.fmt.allocPrint(arena, "{d:.0} % of it is plain white at {d:.2} s, so its colour and its shape are lost there: less `glow`, or fewer particles over each other", .{ frame.blown * 100, frame.seconds }));
    if (!definition.loop and last + 1 == frames.len and !over) try out.append(arena, "it is still going in the last picture though it does not loop: look at more `seconds`");
    if (definition.loop and last + 1 < frames.len) try out.append(arena, "it loops, and yet nothing shows at the end: its parts stop before the time line starts again");
    return out.items;
}

test {
    _ = @import("look_over_tests.zig");
}
