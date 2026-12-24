//! A clip made for one character on another (`retarget.zig`): the hero's clips
//! on somebody with half its legs, longer arms, other names and other rest
//! arms. A foot that stands stands still, on the ground; hands on the ground
//! stay on it; two that clap meet; who lies lies on the ground.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const math = @import("../math/vec.zig");
const bones_fixture = @import("bones_fixture.zig");
const figures = @import("figure_fixture.zig");
const limb_ik = @import("limb_ik.zig");
const pose_mod = @import("pose.zig");
const retarget = @import("retarget.zig");
const rig_mod = @import("rig.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;

const fox_glb = @embedFile("../assets/fixtures/Fox.glb");
const kai_glb = @embedFile("../templates/afterimage/assets/fighters/kai.glb");

/// Two characters and what one is lent.
const Loan = struct {
    arena: std.heap.ArenaAllocator,
    mine: gltf.Model,
    theirs: gltf.Model,
    way: retarget.Retarget,

    fn init(mine: []const u8, theirs: []const u8, options: retarget.Options) !*Loan {
        const self = try allocator.create(Loan);
        errdefer allocator.destroy(self);
        self.arena = std.heap.ArenaAllocator.init(allocator);
        errdefer self.arena.deinit();
        self.mine = try gltf.parse(allocator, mine, null, null);
        errdefer self.mine.deinit();
        self.theirs = try gltf.parse(allocator, theirs, null, null);
        errdefer self.theirs.deinit();
        self.way = try retarget.Retarget.init(self.arena.allocator(), &self.mine, &self.theirs, options);
        return self;
    }

    fn deinit(self: *Loan) void {
        self.mine.deinit();
        self.theirs.deinit();
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn theirClip(self: *Loan, name: []const u8) !*const gltf.Animation {
        for (self.theirs.animations) |*clip| if (std.mem.eql(u8, clip.name, name)) return clip;
        return error.NoSuchClip;
    }

    fn lend(self: *Loan, name: []const u8, fit: *retarget.Fit) !gltf.Animation {
        const memory = self.arena.allocator();
        return self.way.clip(memory, memory, try self.theirClip(name), name, fit);
    }

    fn standing(self: *Loan, model: *const gltf.Model, clip: *const gltf.Animation, time: f32) ![]math.Mat {
        const memory = self.arena.allocator();
        var pose = try pose_mod.Pose.initRest(memory, model);
        pose.sample(clip, time);
        return limb_ik.worldOf(memory, model, &pose);
    }

    /// Where the flesh of this model's that is `bone`'s is lowest, and where.
    fn lowest(self: *Loan, world: []const math.Mat, bones: []const []const u8) !math.Vec {
        var least = math.vec3(0, std.math.inf(f32), 0);
        for (self.way.mine.skin) |spot| {
            const name = self.mine.nodes[spot.node].name;
            const wanted = for (bones) |bone| {
                if (std.mem.eql(u8, bone, name)) break true;
            } else false;
            if (!wanted) continue;
            const point = self.way.mine.carried(world, spot);
            if (point[1] < least[1]) least = point;
        }
        return least;
    }
};

fn at(model: *const gltf.Model, world: []const math.Mat, bone: []const u8) !math.Vec {
    return limb_ik.positionOf(world[limb_ik.nodeNamed(model, bone) orelse return error.NoSuchBone]);
}

fn way(model: *const gltf.Model, world: []const math.Mat, from: []const u8, to: []const u8) !math.Vec {
    return limb_ik.normalized(try at(model, world, to) - try at(model, world, from));
}

test "retarget: a character's own clip comes back as it was" {
    const hero = try figures.heroGlb(allocator);
    defer allocator.free(hero);
    for ([_][]const u8{ hero, fox_glb, kai_glb }) |glb| {
        const loan = try Loan.init(glb, glb, .{});
        defer loan.deinit();
        try std.testing.expectApproxEqAbs(@as(f32, 1), loan.way.size, 1e-4);
        var most: f32 = 0;
        for (loan.theirs.animations[0..@min(loan.theirs.animations.len, 6)]) |*clip| {
            var fit: retarget.Fit = .{};
            const lent = try loan.lend(clip.name, &fit);
            try std.testing.expectApproxEqAbs(clip.duration, lent.duration, 1e-5);
            for (0..7) |part| {
                const time = @round(clip.duration * @as(f32, @floatFromInt(part)) / 6 * retarget.rate) / retarget.rate;
                const own = try loan.standing(&loan.theirs, clip, time);
                const other = try loan.standing(&loan.mine, &lent, time);
                for (loan.way.pairs.list) |*pair| {
                    const off = math.length3(limb_ik.positionOf(own[pair.bone]) - limb_ik.positionOf(other[pair.bone]))[0] / loan.way.mine.rig.size;
                    if (off > most) most = off;
                }
            }
        }
        std.debug.print("\n[retarget] {d} bones to itself: off by {d:.5} of its size at most", .{ loan.way.pairs.list.len, most });
        try expect(most < 0.004);
    }
}

test "retarget: a walk on short legs stands on its feet, at its own pace" {
    const hero = try figures.heroGlb(allocator);
    defer allocator.free(hero);
    const stocky = try figures.stockyGlb(allocator);
    defer allocator.free(stocky);
    for ([_]bool{ false, true }) |feet| {
        const loan = try Loan.init(stocky, hero, .{ .feet = feet });
        defer loan.deinit();
        const legs = figures.stocky_build.thigh + figures.stocky_build.shin;
        const theirs = figures.hero_build.thigh + figures.hero_build.shin;
        try std.testing.expectApproxEqAbs(legs / theirs, loan.way.size, 0.01);
        var fit: retarget.Fit = .{};
        const walk = try loan.lend("Walk", &fit);
        const pace = figures.walk_stride * legs * 2 / figures.walk_seconds;
        var slid: f32 = 0;
        var under: f32 = 0;
        var over: f32 = 0;
        const start = (try loan.standing(&loan.mine, &walk, 0));
        const first = try at(&loan.mine, start, "foot_l");
        for (0..15) |picture| {
            const time = @as(f32, @floatFromInt(picture)) / figures.rate;
            const world = try loan.standing(&loan.mine, &walk, time);
            slid = @max(slid, math.length3(try at(&loan.mine, world, "foot_l") + math.vec3(0, 0, pace * time) - first)[0]);
            const sole = (try loan.lowest(world, &.{ "foot_l", "ball_l" }))[1] - loan.way.mine.ground;
            under = @min(under, sole);
            over = @max(over, sole);
        }
        std.debug.print("\n[retarget] a walk on short legs, feet {}: a standing foot slides {d:.4} m, its sole from {d:.4} to {d:.4} m, short by {d:.4}", .{ feet, slid, under, over, fit.feet_off });
        if (!feet) {
            try expect(slid > 0.01);
            continue;
        }
        try expect(slid < 0.003);
        try expect(under > -0.002 and over < 0.002);
        try expect(fit.feet_off < 0.002);
    }
}

test "retarget: arms point where the other's do, whatever way they hang at rest" {
    const hero = try figures.heroGlb(allocator);
    defer allocator.free(hero);
    const stocky = try figures.stockyGlb(allocator);
    defer allocator.free(stocky);
    const loan = try Loan.init(stocky, hero, .{});
    defer loan.deinit();
    var most: f32 = 0;
    for ([_][]const u8{ "Idle", "Walk", "Get up back" }) |name| {
        var fit: retarget.Fit = .{};
        const lent = try loan.lend(name, &fit);
        for (0..12) |picture| {
            const time = lent.duration * @as(f32, @floatFromInt(picture)) / 12;
            const rounded = @round(time * retarget.rate) / retarget.rate;
            const world = try loan.standing(&loan.mine, &lent, rounded);
            const theirs = try loan.standing(&loan.theirs, try loan.theirClip(name), rounded);
            if (fit.grounded == 0) for ([_][4][]const u8{ .{ "upperarm_l", "lowerarm_l", "LeftArm", "LeftForeArm" }, .{ "lowerarm_r", "hand_r", "RightForeArm", "RightHand" } }) |bones| {
                most = @max(most, limb_ik.angleBetween(try way(&loan.mine, world, bones[0], bones[1]), try way(&loan.theirs, theirs, bones[2], bones[3])));
            };
        }
    }
    std.debug.print("\n[retarget] an arm points {d:.2} degrees from the other's at most", .{math.toDegrees(most)});
    try expect(most < math.toRadians(1));
}

test "retarget: hands on the ground stay on it, two that clap meet, and who lies lies on the ground" {
    const hero = try figures.heroGlb(allocator);
    defer allocator.free(hero);
    const stocky = try figures.stockyGlb(allocator);
    defer allocator.free(stocky);
    // Where its own arm puts the hand in each picture, on the ground or not.
    var by_itself: [64]math.Vec = @splat(math.vec3_zero);
    for ([_]bool{ false, true }) |hands| {
        const loan = try Loan.init(stocky, hero, .{ .hands = hands });
        defer loan.deinit();
        var fit: retarget.Fit = .{};
        const crawl = try loan.lend("Crawl", &fit);
        var off: f32 = 0;
        var slid: f32 = 0;
        var last: ?math.Vec = null;
        var beside = math.vec3_zero;
        var stands: f32 = 0;
        for (0..@as(usize, @intFromFloat(crawl.duration * retarget.rate))) |picture| {
            const time = @as(f32, @floatFromInt(picture)) / retarget.rate;
            const world = try loan.standing(&loan.mine, &crawl, time);
            const theirs = try loan.standing(&loan.theirs, try loan.theirClip("Crawl"), time);
            const hand = try at(&loan.theirs, theirs, "LeftHand");
            const low = try loan.lowest(world, &.{"hand_l"});
            // On the ground there: on it here.
            if (loan.way.theirs.lowest(theirs, loan.way.arms[0].their_skin).? > 0.02) continue;
            off = @max(off, @abs(low[1] - loan.way.mine.ground));
            const own = try at(&loan.mine, world, "hand_l");
            if (!hands) by_itself[picture] = own;
            beside += (own - by_itself[picture]) * math.vec3(1, 0, 1);
            stands += 1;
            const place = own - hand * math.splat3(loan.way.size);
            if (last) |before| slid = @max(slid, math.length3(place - before)[0]);
            last = place;
        }
        const clap = try loan.lend("Clap", &fit);
        const world = try loan.standing(&loan.mine, &clap, 0.25);
        const theirs = try loan.standing(&loan.theirs, try loan.theirClip("Clap"), 0.25);
        const apart = math.length3(loan.way.mine.carried(world, loan.way.arms[0].palm) - loan.way.mine.carried(world, loan.way.arms[1].palm))[0];
        const theirs_apart = math.length3(loan.way.theirs.carried(theirs, loan.way.arms[0].their_palm) - loan.way.theirs.carried(theirs, loan.way.arms[1].their_palm))[0];
        const from_own = math.length3(beside / math.splat3(stands))[0];
        std.debug.print("\n[retarget] hands {}: on the ground off by {d:.4} m, sliding {d:.4} m a picture, {d:.4} m from where its own arm has it; clapping palms {d:.3} m apart, the other's {d:.3}", .{ hands, off, slid, from_own, apart, theirs_apart });
        if (!hands) {
            try expect(off > 0.02 and apart > 1.5 * theirs_apart);
            continue;
        }
        try expect(off < 0.012);
        try expect(slid < 0.004);
        // The donor's arms are shorter: its hands stand elsewhere beside it.
        try expect(from_own < 0.02);
        try expect(apart < 1.2 * theirs_apart);
        try expect(fit.together > 0.2);
        const lies = try loan.lend("Get up back", &fit);
        const lying = try loan.standing(&loan.mine, &lies, 0);
        const back = loan.way.mine.lowest(lying, loan.way.trunk).? - loan.way.mine.ground;
        std.debug.print("; lying, its back is {d:.4} m over the ground", .{back});
        try expect(@abs(back) < 0.012);
    }
}

test "retarget: what one skeleton has no like for is said, not guessed" {
    const bare = try gltf.parse(allocator, @embedFile("../assets/fixtures/RiggedSimple.glb"), null, null);
    var model = bare;
    defer model.deinit();
    var plain = try gltf.parse(allocator, fox_glb, null, null);
    defer plain.deinit();
    plain.skins = &.{};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try std.testing.expectError(error.NoSkeleton, retarget.Retarget.init(arena.allocator(), &model, &plain, .{}));
}

test "retarget: bones that hang from each other in a circle lend and borrow like others" {
    // A node that hangs from itself, and the hips from it.
    var bones = bones_fixture.person ++ [_]bones_fixture.Bone{.{ .name = "Stray", .on = 11, .at = .{ 0, 0, 0 }, .thick = 0, .joint = false }};
    bones[0].on = 11;
    const turns = bones_fixture.Clip{ .name = "Wave", .tracks = &.{.{ .bone = 3, .path = .rotation, .values = &.{ 0, 0, 0, 1, 0, 0, 0.5, 0.866 } }} };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const loan = try Loan.init(try bones_fixture.glb(memory, &bones, &.{}), try bones_fixture.glb(memory, &bones, &.{turns}), .{});
    defer loan.deinit();
    var fit: retarget.Fit = .{};
    const clip = try loan.lend("Wave", &fit);
    try expect(clip.channels.len > 0);
}

test "retarget: a clip with a track that has no keys is lent for as long as it is" {
    const empty = bones_fixture.Track{ .bone = 3, .path = .rotation, .times = &.{}, .values = &.{}, .stepped = true };
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const memory = arena.allocator();
    const theirs = try bones_fixture.glb(memory, &bones_fixture.person, &.{
        .{ .name = "Empty", .tracks = &.{empty} },
        .{ .name = "Half", .tracks = &.{ empty, .{ .bone = 5, .path = .rotation, .values = &.{ 0, 0, 0, 1, 0, 0, 0.5, 0.866 }, .stepped = true } } },
    });
    const loan = try Loan.init(try bones_fixture.glb(memory, &bones_fixture.person, &.{}), theirs, .{});
    defer loan.deinit();
    var fit: retarget.Fit = .{};
    const nothing = try loan.lend("Empty", &fit);
    try std.testing.expectEqual(0, nothing.duration);
    try std.testing.expectEqual(0, nothing.channels.len);
    const half = try loan.lend("Half", &fit);
    try std.testing.expectEqual(1, half.duration);
    try expect(half.channels.len > 0);
}
