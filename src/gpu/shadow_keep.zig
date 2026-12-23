//! **What of a shadow map has to be drawn this frame** (docs/RENDERING.md →
//! "Kept shadow maps"): the bookkeeping, without a GPU. Every map (a cascade of
//! the sun, a spot's, one face of a lamp's cube) remembers what it was drawn
//! with; `Map.plan` compares that with what the frame wants and answers with the
//! rectangles to draw again, most often none.
//!
//! Two pictures there are of a map: the **front**, which the lit shader reads,
//! and, only for one that things move about in, the **back**: the casters that
//! stand still alone. Where a moving caster was, the front is filled from the
//! back again, and the moving casters are drawn over it.
//!
//! **A sun's map is a torus.** Its window moves over the light's plane by whole
//! texels, and a texel of that plane keeps its place in the map for as long as
//! it is inside, at its number modulo the map's side: what comes in at one edge
//! is drawn where what left at the other was. A rectangle here is in the texels
//! of that plane, counted from the map's own first corner, and `tiles` cuts it
//! where it goes round.
const std = @import("std");
const math = @import("../math/vec.zig");
const caster_changes = @import("caster_changes.zig");
const culling = @import("culling.zig");
const constants = @import("constants.zig");
const shadow = @import("shadow_system.zig");

const Mat = math.Mat;
const Vec = math.Vec;

/// Texels `[x0, x1)` by `[y0, y1)`, y downwards as in the map.
pub const Rect = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    pub fn square(side: u32) Rect {
        return .{ .x0 = 0, .y0 = 0, .x1 = @intCast(side), .y1 = @intCast(side) };
    }

    pub fn isEmpty(self: Rect) bool {
        return self.x0 >= self.x1 or self.y0 >= self.y1;
    }

    pub fn area(self: Rect) u64 {
        if (self.isEmpty()) return 0;
        return @as(u64, @intCast(self.x1 - self.x0)) * @as(u64, @intCast(self.y1 - self.y0));
    }

    pub fn both(self: Rect, other: Rect) Rect {
        return .{ .x0 = @min(self.x0, other.x0), .y0 = @min(self.y0, other.y0), .x1 = @max(self.x1, other.x1), .y1 = @max(self.y1, other.y1) };
    }

    pub fn within(self: Rect, other: Rect) Rect {
        return .{ .x0 = @max(self.x0, other.x0), .y0 = @max(self.y0, other.y0), .x1 = @min(self.x1, other.x1), .y1 = @min(self.y1, other.y1) };
    }

    pub fn holds(self: Rect, other: Rect) bool {
        return self.x0 <= other.x0 and self.y0 <= other.y0 and self.x1 >= other.x1 and self.y1 >= other.y1;
    }

    fn moved(self: Rect, across: i32, down: i32) Rect {
        return .{ .x0 = self.x0 + across, .y0 = self.y0 + down, .x1 = self.x1 + across, .y1 = self.y1 + down };
    }
};

/// A few rectangles; one too many is joined to the one it makes grow least.
pub const Region = struct {
    rects: [most]Rect = undefined,
    count: u8 = 0,

    pub const most = 6;
    pub const none: Region = .{};

    pub fn of(rect: Rect) Region {
        var out = Region{};
        out.add(rect);
        return out;
    }

    pub fn slice(self: *const Region) []const Rect {
        return self.rects[0..self.count];
    }

    pub fn isEmpty(self: *const Region) bool {
        return self.count == 0;
    }

    pub fn area(self: *const Region) u64 {
        var sum: u64 = 0;
        for (self.slice()) |rect| sum += rect.area();
        return sum;
    }

    pub fn add(self: *Region, rect: Rect) void {
        if (rect.isEmpty()) return;
        var joined = rect;
        // Two that lie in or nearly in each other are one. What it grew into
        // may touch another now, so all of them are asked again.
        var index: usize = 0;
        while (index < self.count) {
            const known = self.rects[index];
            if (known.holds(joined)) return;
            const whole = known.both(joined);
            if (whole.area() <= known.area() + joined.area()) {
                joined = whole;
                self.count -= 1;
                self.rects[index] = self.rects[self.count];
                index = 0;
            } else index += 1;
        }
        if (self.count < most) {
            self.rects[self.count] = joined;
            self.count += 1;
            return;
        }
        var least: usize = 0;
        var growth: u64 = std.math.maxInt(u64);
        for (self.slice(), 0..) |known, place| {
            const grows = known.both(joined).area() - known.area();
            if (grows < growth) {
                growth = grows;
                least = place;
            }
        }
        self.rects[least] = self.rects[least].both(joined);
    }

    pub fn addAll(self: *Region, other: *const Region) void {
        for (other.slice()) |rect| self.add(rect);
    }

    /// What of it is inside `rect`.
    pub fn within(self: *const Region, rect: Rect) Region {
        var out = Region{};
        for (self.slice()) |mine| out.add(mine.within(rect));
        return out;
    }
};

/// A part of a map that does not go round: `rect` in the map's own texels, and
/// how many whole maps from the first the light's plane is there.
pub const Tile = struct {
    across: i32,
    down: i32,
    rect: Rect,
};

/// `rect` cut where the map goes round. At most four of what one map holds.
pub fn tiles(rect: Rect, side: u32, out: *[4]Tile) []const Tile {
    const size: i32 = @intCast(side);
    var count: usize = 0;
    if (rect.isEmpty()) return out[0..0];
    var down = @divFloor(rect.y0, size);
    while (down * size < rect.y1) : (down += 1) {
        var across = @divFloor(rect.x0, size);
        while (across * size < rect.x1) : (across += 1) {
            if (count == out.len) return out;
            const whole = Rect.square(side).moved(across * size, down * size);
            out[count] = .{ .across = across, .down = down, .rect = rect.within(whole).moved(-across * size, -down * size) };
            count += 1;
        }
    }
    return out[0..count];
}

/// Where `box` is in the map `view_proj` draws, `side` texels wide: null when it
/// throws nothing into it. All of `window` when there is no telling.
pub fn rectOf(box: culling.Box, view_proj: Mat, side: u32, window: Rect) ?Rect {
    const rows = [4][4]f32{ view_proj[0], view_proj[1], view_proj[2], view_proj[3] };
    var low = [3]f32{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32) };
    var high = [3]f32{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
    var behind: u32 = 0;
    for (0..8) |corner| {
        const place = [3]f32{
            if (corner & 1 == 0) box.min[0] else box.max[0],
            if (corner & 2 == 0) box.min[1] else box.max[1],
            if (corner & 4 == 0) box.min[2] else box.max[2],
        };
        var clip: [4]f32 = rows[3];
        for (0..3) |axis| for (0..4) |lane| {
            clip[lane] += place[axis] * rows[axis][lane];
        };
        if (!(clip[3] > 1e-4)) {
            if (std.math.isNan(clip[3])) return window;
            behind += 1;
            continue;
        }
        for (0..3) |axis| {
            const value = clip[axis] / clip[3];
            if (!std.math.isFinite(value)) return window;
            low[axis] = @min(low[axis], value);
            high[axis] = @max(high[axis], value);
        }
    }
    if (behind == 8) return null;
    if (behind > 0) return window;
    // Before the map's depth begins, or after it ends: clipped away.
    if (high[2] < -depth_slack or low[2] > 1 + depth_slack) return null;
    const half = @as(f32, @floatFromInt(side)) * 0.5;
    const rect = (Rect{
        .x0 = texel((low[0] + 1) * half - 1),
        .y0 = texel((1 - high[1]) * half - 1),
        .x1 = texel((high[0] + 1) * half + 2),
        .y1 = texel((1 - low[1]) * half + 2),
    }).within(window);
    return if (rect.isEmpty()) null else rect;
}

const depth_slack = 1e-4;

fn texel(value: f32) i32 {
    return @intFromFloat(std.math.clamp(@floor(value), -1e8, 1e8));
}

/// The volume that throws a shadow into `rect` (the map's own texels, a texel
/// more on each side) of the map `view_proj` draws.
pub fn volumeOf(view_proj: Mat, rect: Rect, side: u32) [6][4]f32 {
    const size: f32 = @floatFromInt(side);
    const left = @as(f32, @floatFromInt(rect.x0 - 1)) / size * 2 - 1;
    const right = @as(f32, @floatFromInt(rect.x1 + 1)) / size * 2 - 1;
    const top = 1 - @as(f32, @floatFromInt(rect.y0 - 1)) / size * 2;
    const bottom = 1 - @as(f32, @floatFromInt(rect.y1 + 1)) / size * 2;
    var out: [6][4]f32 = undefined;
    for (0..4) |row| {
        const clip: [4]f32 = view_proj[row];
        out[0][row] = clip[0] - left * clip[3];
        out[1][row] = right * clip[3] - clip[0];
        out[2][row] = clip[1] - bottom * clip[3];
        out[3][row] = top * clip[3] - clip[1];
        out[4][row] = clip[2];
        out[5][row] = clip[3] - clip[2];
    }
    // As long as one another, so one slack does for all of them.
    for (&out) |*plane| {
        const length = @sqrt(plane[0] * plane[0] + plane[1] * plane[1] + plane[2] * plane[2]);
        if (length > 0 and std.math.isFinite(length)) {
            for (plane) |*value| value.* /= length;
        } else plane.* = .{ 0, 0, 0, 1 };
    }
    return out;
}

// ─── The sun ────────────────────────────────────────────────────────────────

/// Metres a kept cascade reaches further than it has to, before and behind, once
/// its camera has moved: how far along the light it may go on moving.
pub const sun_slack: f32 = 32;
/// How much of its size a cascade may differ by and still be the same one: a
/// camera's own numbers shake by up to a ten-thousandth as it moves and turns.
/// The window's edge may then be a texel of the largest map short.
const same_radius: f32 = 5e-4;
/// Shadows this long, in metres, are what a turning sun is judged by.
pub const turn_reach: f32 = 10;
/// So many texels such a shadow's end may be off before its cascade waits for
/// its turn, and before it is drawn whether or not it is its turn.
pub const turn_texels: f32 = 0.5;
pub const most_turn_texels: f32 = 2;

/// One cascade as it stands in its kept map.
pub const Sun = struct {
    /// Texel for texel what the first corner of the map is.
    anchor: shadow.SunShadow,
    side: u32,
    /// Metres it reaches further than it has to: none until its camera moved
    /// along the light.
    slack: f32 = 0,

    pub const Use = struct {
        /// What the shader looks the shadow up with.
        cascade: shadow.SunShadow,
        /// The part of the light's plane the map holds.
        window: Rect,
    };

    /// `wanted` looked up in this map; null when the map can't hold it.
    pub fn use(self: *const Sun, wanted: *const shadow.SunShadow, side: u32) ?Use {
        const anchor = &self.anchor;
        if (side != self.side) return null;
        if (!(@abs(wanted.radius - anchor.radius) <= same_radius * anchor.radius)) return null;
        // What the wanted map would hold along the light, held by this one.
        const middle = math.dot3(wanted.center, anchor.direction)[0];
        const eye = middle - wanted.radius - constants.SUN_CASTER_EXTENT;
        if (eye + 1e-3 < anchor.along) return null;
        if (middle + wanted.radius > anchor.along + anchor.far + 1e-3) return null;
        const grid = anchor.texelOf(wanted.center);
        const across = grid[0] - anchor.grid[0];
        const up = grid[1] - anchor.grid[1];
        if (!(@abs(across) < most_slid and @abs(up) < most_slid)) return null;
        return .{ .cascade = anchor.slid(grid), .window = Rect.square(side).moved(@intFromFloat(across), @intFromFloat(-up)) };
    }

    /// Texels after which a map starts anew: numbers this large are still whole.
    const most_slid: f32 = 1 << 20;

    /// By how many texels the end of a shadow `turn_reach` metres long is off,
    /// now that the sun shines along `direction`.
    pub fn turnedBy(self: *const Sun, direction: Vec) f32 {
        const off = math.length3(math.normalize3(direction) - self.anchor.direction)[0];
        return off * turn_reach / self.anchor.texel_world;
    }

    /// Where in the map, as a part of it, the window's first corner is.
    pub fn offset(window: Rect, side: u32) [2]f32 {
        const size: i32 = @intCast(side);
        const whole: f32 = @floatFromInt(side);
        return .{
            @as(f32, @floatFromInt(@mod(window.x0, size))) / whole,
            @as(f32, @floatFromInt(@mod(window.y0, size))) / whole,
        };
    }
};

// ─── A map ──────────────────────────────────────────────────────────────────

/// What a frame wants of a map.
pub const Want = struct {
    /// What the map's first corner is drawn with; another matrix is another map.
    view_proj: Mat,
    side: u32,
    window: Rect,
    /// `Casters.changes.count`, and what changed since the map's own mark.
    mark: u64,
    changes: caster_changes.Changes,
    /// Where something that moves is.
    movers: Region = .none,
    /// Triangles of the casters that stand still: what drawing all of them costs.
    triangles: u64 = 0,
    worth_a_back: u64 = worth_a_back,
    /// Whether there is memory for a back. Without one the casters that stand
    /// still are drawn again where something moves, however many they are.
    room: bool = true,
};

/// What to draw of it.
pub const Plan = struct {
    /// Of the back: the casters that stand still, over nothing.
    back: Region = .none,
    /// Of the front, the same; or taken from the back when `backed`.
    front: Region = .none,
    backed: bool = false,
    /// Where the moving casters are drawn, last.
    movers: Region = .none,

    pub fn isEmpty(self: *const Plan) bool {
        return self.back.isEmpty() and self.front.isEmpty() and self.movers.isEmpty();
    }
};

/// Triangles, by the part of the map they are drawn in again, from which on a
/// map that things move in is worth a back of its own.
pub const worth_a_back: u64 = 60_000;
/// Frames without anything moving after which the back is let go stale.
pub const back_rest = 240;

/// One map from frame to frame.
pub const Map = struct {
    /// False until it was drawn, and after its picture was lost.
    drawn: bool = false,
    view_proj: Mat = undefined,
    side: u32 = 0,
    window: Rect = undefined,
    mark: u64 = 0,
    /// Where the front shows moving casters.
    over: Region = .none,
    /// The back is the front without them.
    backed: bool = false,
    /// Frames since something last moved in it.
    rested: u32 = 0,

    pub fn forget(self: *Map) void {
        self.* = .{};
    }

    /// The mark to ask the changes since; anything when it was never drawn.
    pub fn since(self: *const Map) u64 {
        return self.mark;
    }

    /// What to draw, taking it as drawn. When it is not after all (a GPU error),
    /// `forget`.
    pub fn plan(self: *Map, want: *const Want) Plan {
        const same = self.drawn and self.side == want.side and std.mem.eql(u8, std.mem.asBytes(&self.view_proj), std.mem.asBytes(&want.view_proj));
        var still = Region.none;
        if (!same or want.changes.all) {
            still = .of(want.window);
        } else {
            addEntered(&still, self.window, want.window);
            for (want.changes.boxes) |boxes| for (boxes) |box| {
                if (rectOf(box, want.view_proj, want.side, want.window)) |rect| still.add(rect);
                if (still.count == 1 and still.rects[0].holds(want.window)) break;
            };
        }
        if (same) self.over = self.over.within(want.window) else {
            self.over = .none;
            self.backed = false;
        }
        const moving = !want.movers.isEmpty();
        self.rested = if (moving) 0 else self.rested +| 1;
        if (self.rested > back_rest or !want.room) self.backed = false;
        var out = Plan{ .movers = want.movers };
        const again = self.over;
        if (!self.backed and (moving or !again.isEmpty())) {
            // What it costs to draw those that stand still again under those
            // that move, frame after frame.
            const share = @as(f64, @floatFromInt(@max(want.movers.area(), again.area()))) / @as(f64, @floatFromInt(@max(want.window.area(), 1)));
            if (want.room and moving and share * @as(f64, @floatFromInt(want.triangles)) >= @as(f64, @floatFromInt(want.worth_a_back))) {
                self.backed = true;
                out.back = .of(want.window);
            }
        } else if (self.backed) out.back = still;
        out.backed = self.backed;
        out.front = still;
        out.front.addAll(&again);
        self.* = .{
            .drawn = true,
            .view_proj = want.view_proj,
            .side = want.side,
            .window = want.window,
            .mark = want.mark,
            .over = want.movers,
            .backed = self.backed,
            .rested = self.rested,
        };
        return out;
    }

    /// What of `now` was not in `before`.
    fn addEntered(region: *Region, before: Rect, now: Rect) void {
        const stays = before.within(now);
        if (stays.isEmpty()) return region.add(now);
        for ([_]Rect{
            .{ .x0 = now.x0, .y0 = now.y0, .x1 = stays.x0, .y1 = now.y1 },
            .{ .x0 = stays.x1, .y0 = now.y0, .x1 = now.x1, .y1 = now.y1 },
            .{ .x0 = stays.x0, .y0 = now.y0, .x1 = stays.x1, .y1 = stays.y0 },
            .{ .x0 = stays.x0, .y0 = stays.y1, .x1 = stays.x1, .y1 = now.y1 },
        }) |strip| region.add(strip);
    }
};

test {
    _ = @import("shadow_keep_tests.zig");
}
