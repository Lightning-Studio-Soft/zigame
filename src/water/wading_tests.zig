//! Tests for `wading.zig`: a leg pushes a wave before it and leaves a hollow, one
//! that stands moves nothing, a foot that comes down throws water.
const std = @import("std");
const ripples = @import("ripples.zig");
const wading = @import("wading.zig");

const Field = ripples.Field;
const Limb = wading.Limb;
const expect = std.testing.expect;
const step: f32 = 1.0 / 60.0;

const Stage = struct {
    field: *Field,
    stirrer: *wading.Stirrer,

    fn init() !Stage {
        const field = try std.testing.allocator.create(Field);
        field.init();
        return .{ .field = field, .stirrer = try std.testing.allocator.create(wading.Stirrer) };
    }

    fn deinit(self: *Stage) void {
        std.testing.allocator.destroy(self.field);
        std.testing.allocator.destroy(self.stirrer);
    }

    /// Move `limb` by `speed` metres a second for `steps` steps; the last step's.
    fn walk(self: *Stage, limb: *Limb, speed: [3]f32, steps: usize) wading.Stirred {
        var out: wading.Stirred = .{};
        for (0..steps) |_| {
            var next = limb.*;
            for (&next.from, &next.to, speed) |*from, *to, along| {
                from.* += along * step;
                to.* += along * step;
            }
            out = self.stirrer.stir(self.field, &.{limb.*}, &.{next}, 1, step);
            limb.* = next;
            self.field.step(step);
        }
        return out;
    }

    fn heightAt(self: *const Stage, x: f32, z: f32) f32 {
        return self.field.height[self.field.cellAt(x, z).?];
    }

    fn foamNear(self: *const Stage, x: f32, z: f32) f32 {
        var most: f32 = 0;
        const at = self.field.cellAt(x, z).?;
        for (at / ripples.side - 5..at / ripples.side + 6) |row| for (at % ripples.side - 5..at % ripples.side + 6) |column| {
            most = @max(most, self.field.foam[row * ripples.side + column]);
        };
        return most;
    }
};

const shin = Limb.rod(.{ 0, -0.4, 0 }, .{ 0, 0.3, 0 }, 0.09);

test "ripples: a leg pushes the water up before it and leaves a hollow behind it" {
    var stage = try Stage.init();
    defer stage.deinit();
    var leg = shin;
    leg.from[0] = -1;
    leg.to[0] = -1;
    _ = stage.walk(&leg, .{ 1.2, 0, 0 }, 40);
    // Somewhere in the third of a metre before it, and behind it: a leg leaves a row
    // of small waves, and which of them is where is no matter.
    var before: f32 = 0;
    var behind: f32 = 0;
    for (1..6) |away| {
        const off = @as(f32, @floatFromInt(away)) * stage.field.cell;
        before = @max(before, stage.heightAt(leg.from[0] + off, 0));
        behind = @min(behind, stage.heightAt(leg.from[0] - off, 0));
    }
    errdefer std.debug.print("\n[ripples] before {d:.4}, behind {d:.4}\n", .{ before, behind });
    try expect(before > 0.05);
    try expect(behind < -0.05);
    // The same to both sides of it.
    try std.testing.expectApproxEqAbs(stage.heightAt(leg.from[0] - 0.03, 0.281), stage.heightAt(leg.from[0] - 0.03, -0.281), 0.02);
}

test "ripples: what stands, what is in the air and what is far down leave the water alone" {
    var stage = try Stage.init();
    defer stage.deinit();
    var standing = shin;
    try std.testing.expectEqual(@as(f32, 0), stage.walk(&standing, .{ 0, 0, 0 }, 5).hardest);
    var flying = Limb.ball(.{ 0, 0.5, 0 }, 0.3);
    _ = stage.walk(&flying, .{ 3, 0, 0 }, 5);
    var diving = Limb.ball(.{ 0, -3, 0 }, 0.5);
    _ = stage.walk(&diving, .{ 3, 0, 0 }, 5);
    // One that was put elsewhere was not moved there.
    var put = shin;
    put.from[0] += 3;
    put.to[0] += 3;
    _ = stage.stirrer.stir(stage.field, &.{shin}, &.{put}, 1, step);
    // Nor is one that is nowhere.
    put.to[1] = std.math.nan(f32);
    _ = stage.stirrer.stir(stage.field, &.{shin}, &.{put}, 1, step);
    try expect(stage.field.still);
    for (stage.field.height) |height| try expect(height == 0);
}

test "ripples: slow legs make rings, quick ones foam, a run throws water" {
    var stage = try Stage.init();
    defer stage.deinit();
    var slow = shin;
    const strolled = stage.walk(&slow, .{ 0.25, 0, 0 }, 30);
    try expect(stage.foamNear(slow.from[0], 0) < 0.05);
    try std.testing.expectEqual(@as(usize, 0), strolled.count);
    try expect(!stage.field.still);

    var quick = Limb.rod(.{ 0, -0.4, 3 }, .{ 0, 0.3, 3 }, 0.09);
    _ = stage.walk(&quick, .{ 1.5, 0, 0 }, 30);
    const foam = stage.foamNear(quick.from[0], 3);
    errdefer std.debug.print("\n[ripples] foam {d:.3}\n", .{foam});
    try expect(foam > 0.2);

    var running = Limb.rod(.{ -1, -0.4, -3 }, .{ -1, 0.3, -3 }, 0.09);
    const ran = stage.walk(&running, .{ 4.5, 0, 0 }, 20);
    try expect(ran.count > 0 and ran.splash > strolled.splash);
    // Before it, not after it: away from where it was.
    for (ran.list()) |thrown| try expect(thrown.at[0] > running.from[0] - 0.12);
}

test "ripples: a foot that comes down hard throws water, one put down softly does not" {
    var stage = try Stage.init();
    defer stage.deinit();
    const sole = [3]f32{ 0.06, 0.03, 0.14 };
    var hard: Limb = .{ .shape = .box, .from = .{ 0, 0.06, 0 }, .to = .{ 0, 0.06, 0 }, .half = sole };
    var most: f32 = 0;
    for (0..4) |_| most = @max(most, stage.walk(&hard, .{ 0, -2.6, 0 }, 1).splash);
    try expect(most > 0);
    var soft: Limb = .{ .shape = .box, .from = .{ 3, 0.06, 0 }, .to = .{ 3, 0.06, 0 }, .half = sole };
    for (0..20) |_| try std.testing.expectEqual(@as(usize, 0), stage.walk(&soft, .{ 0, -0.4, 0 }, 1).count);
}

test "ripples: a thigh over a shin takes the place of the same water once" {
    var one = try Stage.init();
    defer one.deinit();
    var both = try Stage.init();
    defer both.deinit();
    const moved = Limb.rod(.{ 0.05, -0.4, 0 }, .{ 0.05, 0.3, 0 }, 0.09);
    _ = one.stirrer.stir(one.field, &.{shin}, &.{moved}, 1, step);
    _ = both.stirrer.stir(both.field, &.{ shin, shin }, &.{ moved, moved }, 1, step);
    try std.testing.expectEqualSlices(f32, &one.field.height, &both.field.height);
}

test "ripples: a hull is a box wherever it is turned, and glides from cell to cell" {
    var stage = try Stage.init();
    defer stage.deinit();
    const turned = @sqrt(0.5);
    var hull: Limb = .{
        .shape = .box,
        .from = .{ -2, 0, 0 },
        .to = .{ -2, 0, 0 },
        .ways = .{ .{ turned, 0, turned }, .{ 0, 1, 0 }, .{ -turned, 0, turned } },
        .half = .{ 1, 0.2, 0.4 },
    };
    // Every step moves about as much water as the one before it.
    var least: f32 = std.math.inf(f32);
    var most: f32 = 0;
    for (0..24) |_| {
        const hardest = stage.walk(&hull, .{ 1, 0, 0 }, 1).hardest;
        least = @min(least, hardest);
        most = @max(most, hardest);
    }
    errdefer std.debug.print("\n[ripples] hull {d:.3} to {d:.3}\n", .{ least, most });
    try expect(least > most * 0.6);
    // And none of it is thrown: it glides, it does not hit it from above.
    try expect(most < wading.splashes_at);
}
