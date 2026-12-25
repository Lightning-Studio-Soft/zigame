//! Tests for `limb_chain.zig` on a model: the twelve-bone tail of the strider
//! (`figure_fixture.zig`) points at what goes past, within the joints its
//! fitted body gives it. The body cuts the tail into fewer parts than it has
//! bones, so most of its joints have their share of one of the body's.
const std = @import("std");
const math = @import("../math/vec.zig");
const body_fit = @import("../physics/body_fit.zig");
const body_plan = @import("../physics/body_plan.zig");
const bones_fixture = @import("bones_fixture.zig");
const figures = @import("figure_fixture.zig");
const library_mod = @import("library.zig");
const limb_chain = @import("limb_chain.zig");
const limb_ik = @import("limb_ik.zig");
const pose_mod = @import("pose.zig");

const Vec = math.Vec;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const mesh = "assets/strider.glb";

/// How many places it points at, from one side over its back to the other.
const places = 113;

/// What it points at: `far` metres from where the tail begins, `aside` degrees
/// from straight behind it, going round from one side over the back to the
/// other.
const Round = struct { far: f32, aside: f32 };

fn goalAt(index: usize, round: Round) Vec {
    const angle = (@as(f32, @floatFromInt(index)) / (places - 1) - 0.5) * std.math.pi * 0.9;
    const aside = std.math.degreesToRadians(round.aside);
    const way = math.vec3(@sin(aside) * @sin(angle), @sin(aside) * @cos(angle), -@cos(aside));
    return math.vec3(0, 0.94, -0.14) + way * math.splat3(round.far);
}

/// How it did over all of them.
const Outcome = struct {
    /// The farthest its end was from where it should point, metres.
    off: f32 = 0,
    /// The most a joint of its body was past its range, degrees.
    past: f32 = 0,
    /// The most a bone after the first turned against the one right above it,
    /// degrees.
    sharpest: f32 = 0,
    /// What each of them turned at most.
    turned: [limb_chain.max_bends]f32 = @splat(0),
    /// The farthest a joint went from one place to the next, metres.
    moved: f32 = 0,
};

const Strider = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    library: library_mod.Library,

    fn init(self: *Strider) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const root = self.buffer[0..try self.tmp.dir.realPath(std.testing.io, &self.buffer)];
        try self.tmp.dir.createDirPath(std.testing.io, "assets");
        const glb = try figures.striderGlb(allocator);
        defer allocator.free(glb);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = mesh, .data = glb });
        self.library = library_mod.Library.init(allocator);
        self.library.setRoot(root);
    }

    fn deinit(self: *Strider) void {
        self.library.deinit();
        self.tmp.cleanup();
    }

    fn point(self: *Strider, round: Round, within: bool) !Outcome {
        const model = &self.library.get(mesh).?.model;
        const body = self.library.body(mesh, "").?;
        const ranges = limb_chain.rangesOf(&body.plan, body.import_root);
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var outcome = Outcome{};
        var last: ?[limb_chain.max_bends + 1]Vec = null;
        for (0..places) |index| {
            _ = arena_state.reset(.retain_capacity);
            const arena = arena_state.allocator();
            var pose = try pose_mod.Pose.initRest(arena, model);
            pose.sample(model.findAnimation("Idle").?, 0);
            const goal = goalAt(index, round);
            var solve = limb_ik.Solve{ .count = 1 };
            solve.limbs[0] = .{ .end = limb_ik.nodeNamed(model, "Tail12").?, .bends = 11, .bend = std.math.pi, .goal = limb_ik.lanesOf(goal), .weight = 1, .limits = @intFromBool(within) };
            const rest = try limb_ik.restWorld(arena, model);
            const clip = try limb_ik.worldOf(arena, model, &pose);
            var buffer: [limb_ik.max_bends + 1]u32 = undefined;
            const joints = limb_ik.chainOf(model, solve.limbs[0].end, 11, &buffer).?;
            var before: [limb_ik.max_bends + 1]math.Quat = undefined;
            for (joints, before[0..joints.len]) |joint, *turn| turn.* = pose.rotations[joint];
            try limb_ik.applyWithin(arena, model, &pose, &solve, &ranges);
            const world = try limb_ik.worldOf(arena, model, &pose);
            const off = math.length3(limb_ik.contactOf(model, world, rest, &solve.limbs[0]).?.point - goal)[0];
            outcome.off = @max(outcome.off, off);
            var now: [limb_chain.max_bends + 1]Vec = @splat(math.vec3_zero);
            for (joints, 0..) |joint, place| {
                now[place] = limb_ik.positionOf(world[joint]);
                const turned = std.math.radiansToDegrees(2 * std.math.acos(@min(@abs(@reduce(.Add, before[place] * pose.rotations[joint])), 1)));
                if (place < 11) outcome.turned[place] = @max(outcome.turned[place], turned);
                if (place > 0) outcome.sharpest = @max(outcome.sharpest, turned);
                for (ranges.rows[0..ranges.count]) |*row| {
                    if (row.bone != joint) continue;
                    // What the clip itself bends is always allowed.
                    outcome.past = @max(outcome.past, pastOf(row, rest, world) - @max(pastOf(row, rest, clip), 0));
                }
            }
            if (last) |previous| for (previous, now) |was, is| {
                outcome.moved = @max(outcome.moved, math.length3(is - was)[0]);
            };
            last = now;
        }
        return outcome;
    }
};

/// How far a joint is past its range, degrees.
fn pastOf(row: *const limb_chain.Range, rest: []const math.Mat, world: []const math.Mat) f32 {
    const own = math.qmul(limb_ik.conjugate(limb_ik.rotationOf(rest[row.bone])), limb_ik.rotationOf(world[row.bone]));
    const above = math.qmul(limb_ik.conjugate(limb_ik.rotationOf(rest[row.above])), limb_ik.rotationOf(world[row.above]));
    const bent = row.joint.bentBy(math.qmul(own, limb_ik.conjugate(above)));
    var most: f32 = -std.math.pi;
    for ([_]f32{ bent.bend, bent.side, bent.twist }, [_][2]f32{ row.joint.bend, row.joint.side, row.joint.twist }) |angle, range| {
        most = @max(most, @max(range[0] - angle, angle - range[1]));
    }
    return std.math.radiansToDegrees(most);
}

test "a tail of twelve bones points at what goes past, no joint farther than its body lets it" {
    var strider: Strider = undefined;
    try strider.init();
    defer strider.deinit();
    // It is a metre and a half long: the nearer its goal, the more it has to
    // bend. Within a hundredth of its length of one, then a tenth, where
    // nearly every joint is as far as it goes.
    for ([_]Round{ .{ .far = 1.15, .aside = 50 }, .{ .far = 1, .aside = 70 }, .{ .far = 0.9, .aside = 80 } }, [_]f32{ 1e-3, 0.03, 0.2 }) |round, close| {
        const free = try strider.point(round, false);
        const within = try strider.point(round, true);
        std.debug.print("\n[chain] the strider's tail, {d:.2} m away: {d:.4} m off at most, {d:.1} degrees past a joint, {d:.1} the sharpest, {d:.4} m the longest step; without limits {d:.4} m, {d:.1}, {d:.1}, {d:.4} m", .{ round.far, within.off, within.past, within.sharpest, within.moved, free.off, free.past, free.sharpest, free.moved });
        errdefer std.debug.print("\n[chain] each at most {any}\nwithout {any}\n", .{ within.turned[0..11], free.turned[0..11] });
        try expect(free.off < 1e-3 and free.past > 5);
        try expect(within.off < close and within.past < 0.1 and within.moved < 0.05);
        // The body's joints go 40 degrees each way, and the bones between two
        // of them half of that.
        try expect(within.sharpest < 35);
    }
    std.debug.print("\n", .{});
}

/// A tail of ten bones, the tip first, as tools that write children before
/// their parents do; then `between` bare bones, and what it hangs from.
fn tailed(arena: std.mem.Allocator, between: usize) ![]const bones_fixture.Bone {
    var bones: std.ArrayList(bones_fixture.Bone) = .empty;
    for (0..10) |index| {
        const back = 0.15 + 0.12 * @as(f32, @floatFromInt(9 - index));
        try bones.append(arena, .{ .name = try std.fmt.allocPrint(arena, "Tail{d}", .{10 - index}), .on = if (index < 9) index + 1 else 10 + between, .at = .{ 0, 1, -back }, .to = .{ 0, 1, -back - 0.1 }, .thick = 0.04 });
    }
    for (0..between) |index| try bones.append(arena, .{ .name = try std.fmt.allocPrint(arena, "Bare{d}", .{index}), .on = 10 + between, .at = .{ 0, 1, 0 }, .thick = 0 });
    try bones.append(arena, .{ .name = "Hips", .at = .{ 0, 1, 0 }, .thick = 0.1 });
    return bones.items;
}

test "a tail kept within the joints of another model's body, which it was a step ago, is drawn" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var was = try bones_fixture.model(allocator, try tailed(arena, 12), &.{});
    defer was.deinit();
    var is = try bones_fixture.model(allocator, try tailed(arena, 0), &.{});
    defer is.deinit();
    const rest = try limb_ik.restWorld(arena, &was);
    const body = try body_fit.fit(arena, &was, math.identity(), .{});
    const plan = try body_plan.put(arena, &was, rest, &body, null);
    const ranges = limb_chain.rangesOf(&plan, was.import_root);
    // The first joint of the tail turns against the hips, which are past the
    // end of the smaller model.
    var above: u32 = 0;
    for (ranges.rows[0..ranges.count]) |*row| above = @max(above, row.above);
    try std.testing.expectEqual(22, above);
    try expect(above >= is.nodes.len);

    var solve = limb_ik.Solve{ .count = 1 };
    solve.limbs[0] = .{ .end = 0, .bends = 9, .bend = std.math.pi, .goal = .{ 0.5, 1.4, -0.7, 0 }, .weight = 1, .limits = 1 };
    var pose = try pose_mod.Pose.initRest(arena, &is);
    try limb_ik.applyWithin(arena, &is, &pose, &solve, &ranges);
    const world = try limb_ik.worldOf(arena, &is, &pose);
    try expect(math.length3(limb_ik.positionOf(world[0]) - math.vec3(0.5, 1.4, -0.7))[0] < 0.1);
}
