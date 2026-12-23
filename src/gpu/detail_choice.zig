//! **Which detail level of a mesh this frame draws** (docs/ASSETS.md →
//! "Detail levels"): the coarsest one that strays from the full mesh by less
//! than a pixel where it stands.
//!
//! - Going coarser waits until there is room to spare, going finer does not:
//!   a camera swaying on a boundary changes nothing.
//! - A change is a cross-fade through the screen door the occluder fade uses,
//!   `fade_frames` long: each frame one pixel in sixteen goes over.
//! - The first time a mesh is seen, and when the view jumps (a cut, a scope, a
//!   teleport), its level is simply the right one.
//!
//! Counted in frames, not in seconds: no clock, so the same frames draw the
//! same picture. Pure: no GPU; `gpu/world_detail.zig` asks.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// How long a cross-fade lasts: the steps of the 4 × 4 screen door.
pub const fade_frames = 16;
/// How much room a coarser level must have before it is taken.
const room = 1.2;
/// The view changed this much from one frame to the next: it jumped.
const jump = 1.5;
/// A mesh not drawn for this many frames is forgotten.
const forget_after = 240;

/// One primitive of one entity.
pub const Key = struct { entity: u64, primitive: u32 };

/// What to draw: `level` (0 is the full mesh), and while `fade_frames` has not
/// passed also the level it came from.
pub const Shown = struct {
    level: u8,
    /// The level on its way out, if any.
    leaving: ?u8 = null,
    /// The share of its pixels `leaving` has given up, 0 to 1. `level` draws those.
    gone: f32 = 1,
};

/// What is remembered of one mesh from frame to frame.
pub const State = struct {
    level: u8,
    from: u8,
    /// Frames since `from` began to leave.
    faded: u8 = fade_frames,
    allowed: f32,
    seen: u32,

    /// A mesh never shown: whatever it is allowed, it takes the right level.
    pub const unseen = State{ .level = 0, .from = 0, .allowed = std.math.nan(f32), .seen = 0 };

    /// The level in frame `frame` for a mesh whose levels stray by `errors`
    /// (finest first, the full mesh not among them) where it may stray by
    /// `allowed`.
    pub fn step(self: *State, errors: []const f32, allowed: f32, frame: u32) Shown {
        const known = self.level <= errors.len and self.from <= errors.len and
            frame -% self.seen <= 1 and allowed <= self.allowed * jump and allowed * jump >= self.allowed;
        if (!known) {
            const level = coarsest(errors, allowed);
            self.* = .{ .level = level, .from = level, .allowed = allowed, .seen = frame };
            return .{ .level = level };
        }
        // Asked twice in one frame (a second camera): the same answer.
        const again = self.seen == frame;
        self.seen = frame;
        self.allowed = allowed;
        if (!again and self.faded < fade_frames) self.faded += 1;
        if (self.faded == fade_frames) {
            const level = next(errors, allowed, self.level);
            if (level != self.level) {
                self.from = self.level;
                self.level = level;
                self.faded = 1;
            }
        }
        if (self.faded == fade_frames) return .{ .level = self.level };
        return .{ .level = self.level, .leaving = self.from, .gone = @as(f32, @floatFromInt(self.faded)) / fade_frames };
    }
};

/// How far a mesh may stray at one point of the view, in metres.
pub const View = struct {
    eye: [3]f32 = .{ 0, 0, 0 },
    /// Metres a pixel covers one metre away; with `flat`, anywhere.
    pixel: f32 = 0,
    /// An orthographic camera: distance changes nothing.
    flat: bool = false,

    /// From a view-projection matrix (row vectors) and the picture's height.
    pub fn of(view_proj: [4][4]f32, eye: [3]f32, height: u32) View {
        // The clip-space y of a metre upwards, and whether depth divides it.
        const up = @sqrt(view_proj[0][1] * view_proj[0][1] + view_proj[1][1] * view_proj[1][1] + view_proj[2][1] * view_proj[2][1]);
        const depth = @abs(view_proj[0][3]) + @abs(view_proj[1][3]) + @abs(view_proj[2][3]);
        const pixel = if (up > 0 and height > 0) 2 / (up * @as(f32, @floatFromInt(height))) else 0;
        return .{ .eye = eye, .pixel = if (std.math.isFinite(pixel)) pixel else 0, .flat = depth == 0 };
    }

    /// How far a mesh may stray, in its own units, for `pixels` on the screen.
    /// `center` and `radius` hold all of it, in the world; `scale` is how much
    /// larger it stands there than in its own units.
    pub fn allowed(self: View, center: [3]f32, radius: f32, scale: f32, pixels: f32) f32 {
        const away = if (self.flat) 1 else blk: {
            var sum: f32 = 0;
            for (center, self.eye) |c, e| sum += (c - e) * (c - e);
            break :blk @max(0, @sqrt(sum) - radius);
        };
        const answer = away * self.pixel * pixels / scale;
        return if (std.math.isFinite(answer)) answer else 0;
    }
};

/// What is remembered of every mesh. What is kept from frame to frame
/// (`gpu/kept_draws.zig`) carries its own along, and puts it back here when it is
/// forgotten (`WorldRenderer.forgetKept`).
pub const Choices = struct {
    states: std.AutoHashMapUnmanaged(Key, State) = .empty,
    frame: u32 = 0,

    pub fn deinit(self: *Choices, allocator: Allocator) void {
        self.states.deinit(allocator);
        self.* = undefined;
    }

    /// A new frame begins. Meshes long gone are forgotten.
    pub fn begin(self: *Choices) void {
        self.frame +%= 1;
        if (self.frame % forget_after != 0) return;
        var stale: [64]Key = undefined;
        while (true) {
            var found: usize = 0;
            var entries = self.states.iterator();
            while (entries.next()) |entry| {
                if (self.frame -% entry.value_ptr.seen < forget_after) continue;
                stale[found] = entry.key_ptr.*;
                found += 1;
                if (found == stale.len) break;
            }
            for (stale[0..found]) |key| _ = self.states.remove(key);
            if (found < stale.len) return;
        }
    }

    /// `State.step` for the mesh `key`, whose state is kept here.
    pub fn show(self: *Choices, allocator: Allocator, key: Key, errors: []const f32, allowed: f32) Allocator.Error!Shown {
        const slot = try self.states.getOrPut(allocator, key);
        if (!slot.found_existing) slot.value_ptr.* = .unseen;
        return slot.value_ptr.step(errors, allowed, self.frame);
    }
};

/// The coarsest level that strays by no more than `allowed`.
fn coarsest(errors: []const f32, allowed: f32) u8 {
    var level: u8 = 0;
    for (errors, 1..) |err, index| {
        if (err <= allowed) level = @intCast(index);
    }
    return level;
}

fn next(errors: []const f32, allowed: f32, current: u8) u8 {
    const now = coarsest(errors, allowed);
    if (now <= current) return now;
    return @max(current, coarsest(errors, allowed / room));
}

const testing = std.testing;
const levels = [_]f32{ 0.01, 0.02, 0.04 };
const one = Key{ .entity = 7, .primitive = 0 };

test "detail_choice: the right level at first sight, and a camera swaying on a boundary changes nothing" {
    var choices: Choices = .{};
    defer choices.deinit(testing.allocator);
    choices.begin();
    try testing.expectEqual(Shown{ .level = 2 }, try choices.show(testing.allocator, one, &levels, 0.021));
    for (0..200) |step| {
        choices.begin();
        const shown = try choices.show(testing.allocator, one, &levels, if (step % 2 == 0) 0.0205 else 0.0235);
        try testing.expectEqual(Shown{ .level = 2 }, shown);
    }
    // Just over the next boundary: not yet.
    for (0..20) |_| {
        choices.begin();
        try testing.expectEqual(Shown{ .level = 2 }, try choices.show(testing.allocator, one, &levels, 0.034));
    }
    choices.begin();
    try testing.expectEqual(@as(u8, 2), (try choices.show(testing.allocator, one, &levels, 0.041)).level);
    choices.begin();
    try testing.expectEqual(@as(u8, 3), (try choices.show(testing.allocator, one, &levels, 0.0481)).level);
}

test "detail_choice: a change is a fade of sixteen frames, and goes finer the moment it must" {
    var choices: Choices = .{};
    defer choices.deinit(testing.allocator);
    choices.begin();
    _ = try choices.show(testing.allocator, one, &levels, 0.021);
    for (1..fade_frames) |step| {
        choices.begin();
        const shown = try choices.show(testing.allocator, one, &levels, 0.0199);
        try testing.expectEqual(Shown{ .level = 1, .leaving = 2, .gone = @as(f32, @floatFromInt(step)) / fade_frames }, shown);
        // A second camera in the same frame moves nothing on.
        try testing.expectEqual(shown, try choices.show(testing.allocator, one, &levels, 0.0199));
    }
    choices.begin();
    try testing.expectEqual(Shown{ .level = 1 }, try choices.show(testing.allocator, one, &levels, 0.0199));
}

test "detail_choice: a cut, a scope and a mesh that was away snap; another mesh under the same key is safe" {
    var choices: Choices = .{};
    defer choices.deinit(testing.allocator);
    choices.begin();
    _ = try choices.show(testing.allocator, one, &levels, 0.05);
    choices.begin();
    try testing.expectEqual(Shown{ .level = 0 }, try choices.show(testing.allocator, one, &levels, 0.002));
    choices.begin();
    choices.begin();
    choices.begin();
    try testing.expectEqual(Shown{ .level = 1 }, try choices.show(testing.allocator, one, &levels, 0.0125));
    choices.begin();
    try testing.expectEqual(Shown{ .level = 0 }, try choices.show(testing.allocator, one, &.{}, 0.0125));
    // Nothing allowed at all (the camera inside it) is the full mesh.
    choices.begin();
    try testing.expectEqual(Shown{ .level = 0 }, try choices.show(testing.allocator, one, &levels, 0));
    for (0..2 * forget_after) |_| choices.begin();
    try testing.expectEqual(@as(u32, 0), choices.states.count());
}

test "detail_choice: what may stray grows with distance, shrinks with the picture's size and the mesh's" {
    // A camera at the origin looking along z: 90 degrees, so a metre at one
    // metre is half the picture.
    const perspective = [4][4]f32{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 1 }, .{ 0, 0, -0.1, 0 } };
    const view = View.of(perspective, .{ 0, 0, 0 }, 1000);
    try testing.expect(!view.flat);
    try testing.expectApproxEqRel(@as(f32, 0.002), view.pixel, 1e-5);
    try testing.expectApproxEqRel(@as(f32, 0.18), view.allowed(.{ 0, 0, 100 }, 10, 1, 1), 1e-5);
    try testing.expectApproxEqRel(@as(f32, 0.09), view.allowed(.{ 0, 0, 100 }, 10, 2, 1), 1e-5);
    try testing.expectEqual(@as(f32, 0), view.allowed(.{ 0, 0, 5 }, 10, 1, 1));
    try testing.expectEqual(@as(f32, 0), view.allowed(.{ 0, 0, std.math.nan(f32) }, 10, 0, 1));
    // Orthographic, ten metres from edge to edge.
    const flat = View.of(.{ .{ 0.2, 0, 0, 0 }, .{ 0, 0.2, 0, 0 }, .{ 0, 0, 0.01, 0 }, .{ 0, 0, 0, 1 } }, .{ 0, 0, 0 }, 1000);
    try testing.expect(flat.flat);
    try testing.expectApproxEqRel(@as(f32, 0.01), flat.allowed(.{ 0, 0, 500 }, 10, 1, 1), 1e-5);
}
