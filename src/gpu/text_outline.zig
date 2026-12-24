//! **Where the copies of a round outline go** (docs/HUD.md -> "Weight, outline
//! and shadow"). Pure arithmetic, no GPU: `hud_dvui.zig` draws what this says.
//!
//! An outline `radius` pixels thick is the letters grown by a disc of that
//! radius. Eight copies of the letters stamped `radius` away (up, down, the
//! sides and the diagonals) are a square, not a disc: a round letter gets a
//! flat edge, a corner reaches 1.41 times too far, and a stroke thinner than
//! the outline leaves a gap between the letter and its copy. Every whole pixel
//! of the disc as a copy would be right, and about 3 r² copies.
//!
//! So the outline is grown in **passes**, each one copying the picture the
//! last one made: the centre plus a ring of offsets, the rings' radii adding up
//! to `radius`. A pass's ring may be at most about twice as far out as what is
//! already grown, or a thin stroke shows a gap between its copies, so each
//! ring is 2.5 times the one before: 1, 2.5, 6.25… (five passes reach 39 px).
//! Its points are close enough together that the scallops between two copies
//! stay under a tenth of a pixel. Offsets are whole pixels, so every copy is
//! exact (no filtering softens an edge), and each ring makes up for how far
//! the passes before it fell short of round in its own direction.
//!
//! `text_outline_tests.zig` grows a single pixel by every radius the HUD can
//! ask for and checks the result is the disc to within a pixel, with no hole.
const std = @import("std");

/// The thickest outline drawn, in pixels of the target. The thickest a game
/// may author (16 at 1080p) is 64 on an 8K frame; a thicker one is drawn this
/// thick, which also caps the picture an outline needs.
pub const max_radius: u32 = 128;

/// Passes enough for `max_radius` (1, 2.5, 6.25… passes 128 on the seventh).
pub const max_passes: usize = 8;

/// The most offsets one pass copies the picture at: the centre and its ring.
pub const max_offsets: usize = 1 + max_ring;

/// The most points on one ring.
const max_ring: usize = 64;

/// The fewest points on one ring.
const min_ring: usize = 8;

/// How much farther out each ring is than the one before.
const growth: f64 = 2.5;

/// The deepest scallop allowed between two neighbouring copies, in pixels.
const scallop: f64 = 0.1;

/// One copy of the picture, this many whole pixels right (`x`) and down (`y`).
pub const Offset = struct {
    x: i32,
    y: i32,
};

/// One pass: the picture so far, copied at each of `offsets` (the first is
/// always the centre) into a new picture.
pub const Pass = struct {
    offsets: [max_offsets]Offset = undefined,
    len: usize = 0,

    /// The offsets this pass copies at.
    pub fn items(self: *const Pass) []const Offset {
        return self.offsets[0..self.len];
    }

    fn add(self: *Pass, offset: Offset) void {
        for (self.items()) |existing| {
            if (existing.x == offset.x and existing.y == offset.y) return;
        }
        self.offsets[self.len] = offset;
        self.len += 1;
    }

    /// How far this pass carries the picture in direction `angle`.
    fn reach(self: *const Pass, angle: f64) f64 {
        const along_x = @cos(angle);
        const along_y = @sin(angle);
        var farthest: f64 = 0;
        for (self.items()) |offset| {
            const here = @as(f64, @floatFromInt(offset.x)) * along_x + @as(f64, @floatFromInt(offset.y)) * along_y;
            farthest = @max(farthest, here);
        }
        return farthest;
    }
};

/// Every pass of one outline, in order.
pub const Plan = struct {
    passes: [max_passes]Pass = undefined,
    len: usize = 0,

    /// The passes, first to last.
    pub fn items(self: *const Plan) []const Pass {
        return self.passes[0..self.len];
    }

    /// How far the outline reaches in direction `angle` (radians, +y down):
    /// the passes' reaches add up.
    pub fn reach(self: *const Plan, angle: f64) f64 {
        var total: f64 = 0;
        for (self.items()) |*pass| total += pass.reach(angle);
        return total;
    }

    /// How far past the letters the outline reaches along either axis, in
    /// whole pixels: the margin the picture it is grown in needs.
    pub fn margin(self: *const Plan) u32 {
        var farthest: f64 = 0;
        for ([_]f64{ 0, 0.5, 1, 1.5 }) |turns| farthest = @max(farthest, self.reach(turns * std.math.pi));
        return @intFromFloat(@ceil(farthest - 1e-6));
    }

    /// The first passes done at once, as copies of the letters themselves
    /// (`Stamped`), as many as `max_stamps` allows.
    pub fn stamped(self: *const Plan) Stamped {
        var result: Stamped = .{};
        result.offsets[0] = .{ .x = 0, .y = 0 };
        result.len = 1;
        for (self.items()) |*pass| {
            var next: Stamped = .{ .passes_done = result.passes_done + 1 };
            for (result.items()) |base| {
                for (pass.items()) |step| {
                    const sum: Offset = .{ .x = base.x + step.x, .y = base.y + step.y };
                    if (next.contains(sum)) continue;
                    if (next.len == max_stamps) return result;
                    next.offsets[next.len] = sum;
                    next.len += 1;
                }
            }
            result = next;
        }
        return result;
    }
};

/// The most copies of the letters drawn straight into the picture an outline
/// is grown from. Each is one draw of the words, and a few dozen cost less
/// than one more pass (a picture of its own).
pub const max_stamps: usize = 48;

/// **The first passes of a plan, done as one**: the letters drawn at each of
/// `offsets` — every sum of one offset from each of those passes — make the
/// same picture those passes would have made of them. A thin outline (3 px
/// and under) is all stamps, with no pass left; a thick one leaves two or
/// three. `passes_done` says how many passes the stamps stand for.
pub const Stamped = struct {
    offsets: [max_stamps]Offset = undefined,
    len: usize = 0,
    passes_done: usize = 0,

    /// Where the letters are drawn.
    pub fn items(self: *const Stamped) []const Offset {
        return self.offsets[0..self.len];
    }

    fn contains(self: *const Stamped, offset: Offset) bool {
        for (self.items()) |existing| {
            if (existing.x == offset.x and existing.y == offset.y) return true;
        }
        return false;
    }
};

/// The passes that grow letters into an outline `radius` pixels thick (at
/// most `max_radius`). Zero is no pass at all.
pub fn plan(radius: u32) Plan {
    var result: Plan = .{};
    const thickness = @min(radius, max_radius);
    if (thickness == 0) return result;

    // The first pass is the four neighbours: it fills every pixel next to a
    // letter, so no later ring can leave every other pixel empty.
    var first: Pass = .{};
    for ([_]Offset{ .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 0 }, .{ .x = -1, .y = 0 }, .{ .x = 0, .y = 1 }, .{ .x = 0, .y = -1 } }) |offset| first.add(offset);
    // One pixel thick, it is all of the outline, and then the corners are in it
    // too: a round outline covers 78 % of each, and small letters lose half of
    // their outline without them. A thicker one's next ring reaches them.
    if (thickness == 1) {
        for ([_]Offset{ .{ .x = 1, .y = 1 }, .{ .x = -1, .y = 1 }, .{ .x = 1, .y = -1 }, .{ .x = -1, .y = -1 } }) |corner| first.add(corner);
    }
    result.passes[0] = first;
    result.len = 1;
    if (thickness == 1) return result;

    // How far each pass would reach at full growth; the rings are then
    // scaled so the last one ends exactly on `radius`.
    const wanted: f64 = @floatFromInt(thickness);
    var ends: [max_passes]f64 = undefined;
    ends[0] = 1;
    var count: usize = 1;
    while (ends[count - 1] < wanted) : (count += 1) ends[count] = ends[count - 1] * growth;
    const share = (wanted - 1) / (ends[count - 1] - 1);

    var grown: f64 = 1;
    for (1..count) |index| {
        const ring = (ends[index] - ends[index - 1]) * share;
        const target = grown + ring;
        // Two copies `spacing` apart, around a shape already `grown` thick,
        // leave a scallop of about spacing² / (8 · grown) between them.
        const spacing = @sqrt(8 * scallop * (grown + 0.5));
        const points: usize = std.math.clamp(@as(usize, @intFromFloat(@ceil(2 * std.math.pi * ring / spacing))), min_ring, max_ring);
        // Every other ring turns by half a step, so no direction is always
        // between two points.
        const turn: f64 = if (index % 2 == 0) std.math.pi / @as(f64, @floatFromInt(points)) else 0;

        var pass: Pass = .{};
        pass.add(.{ .x = 0, .y = 0 });
        for (0..points) |point| {
            const angle = turn + 2 * std.math.pi * @as(f64, @floatFromInt(point)) / @as(f64, @floatFromInt(points));
            // What the passes so far reach this way is not exactly `grown`:
            // this ring makes up the difference.
            const distance = target - result.reach(angle);
            pass.add(.{ .x = @intFromFloat(@round(distance * @cos(angle))), .y = @intFromFloat(@round(distance * @sin(angle))) });
        }
        result.passes[result.len] = pass;
        result.len += 1;
        grown = target;
    }
    return result;
}

test {
    _ = @import("text_outline_tests.zig");
}
