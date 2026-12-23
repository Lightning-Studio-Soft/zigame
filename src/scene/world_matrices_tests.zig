//! `scene/world_matrices.zig` against the rule it has to agree with
//! (`scene/hierarchy.zig`), the case only it can answer (a chain deeper than
//! `hierarchy.max_depth`), the generation rule, and the cost at 5,000
//! entities.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const hierarchy = @import("hierarchy.zig");
const world_matrices = @import("world_matrices.zig");
const smooth_motion = @import("smooth_motion.zig");
const serialization = @import("serialization.zig");
const bench = @import("../harness/bench.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const steady_memory = @import("../util/steady_memory.zig");
const Transform = @import("../math/transform.zig").Transform;

const World = world_mod.World;
const Entity = world_mod.Entity;
const Mat = math.Mat;
const allocator = std.testing.allocator;

fn expectMatNear(expected: Mat, actual: Mat, tolerance: f32) !void {
    for (0..4) |row| {
        // Runtime `@Vector` indexing needs a `[N]T` copy on this master
        // (zig-toolchain skill, master facts).
        const want: [4]f32 = expected[row];
        const got: [4]f32 = actual[row];
        for (0..4) |column| {
            std.testing.expectApproxEqAbs(want[column], got[column], tolerance) catch |err| {
                std.debug.print("mismatch at [{d}][{d}]\n", .{ row, column });
                return err;
            };
        }
    }
}

fn spawn(world: *World, name: []const u8, transform: Transform, parent: ?Entity) !Entity {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, transform);
    if (parent) |live| try world.setParent(entity, live);
    return entity;
}

fn rotated(degrees: f32, axis: math.Vec) math.Quat {
    return math.quatFromAxisAngle(axis, math.toRadians(degrees));
}

test "the pass agrees with hierarchy.worldTransform to 1e-6" {
    var world = World.init(allocator);
    defer world.deinit();

    const root = try spawn(&world, "Root", .{
        .position = math.vec3(1.35, 0.5, -2.0),
        .rotation = rotated(37, math.vec3_up),
        .scale = math.vec3(1.4, 1.4, 1.4),
    }, null);
    const middle = try spawn(&world, "Middle", .{
        .position = math.vec3(-0.75, 2.25, 0.5),
        .rotation = rotated(-64, math.vec3(0.3, 0.8, 0.5)),
        .scale = math.vec3(0.6, 0.6, 0.6),
    }, root);
    const leaf = try spawn(&world, "Leaf", .{
        .position = math.vec3(3.0, -1.0, 4.5),
        .rotation = rotated(123, math.vec3_right),
        .scale = math.vec3(2.0, 2.0, 2.0),
    }, middle);
    // An entity with no `Transform` still passes its parent's frame down.
    const hinge = try world.createNamedEntity("Hinge");
    try world.setParent(hinge, middle);
    const tip = try spawn(&world, "Tip", .{ .position = math.vec3(0, 1, 0) }, hinge);
    const loose = try spawn(&world, "Loose", .{ .position = math.vec3(9, 9, 9) }, null);

    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();
    try std.testing.expect(try pass.update(&world));

    for ([_]Entity{ root, middle, leaf, hinge, tip, loose }) |entity| {
        try expectMatNear(hierarchy.worldMatrix(&world, entity), pass.worldOf(entity), 1e-6);
        const expected = hierarchy.worldTransform(&world, entity);
        const actual = pass.transformOf(entity);
        try std.testing.expectApproxEqAbs(expected.position[0], actual.position[0], 1e-6);
        try std.testing.expectApproxEqAbs(expected.position[1], actual.position[1], 1e-6);
        try std.testing.expectApproxEqAbs(expected.position[2], actual.position[2], 1e-6);
        const want_rotation: [4]f32 = expected.rotation;
        const got_rotation: [4]f32 = actual.rotation;
        const want_scale: [4]f32 = expected.scale;
        const got_scale: [4]f32 = actual.scale;
        for (0..4) |lane| {
            try std.testing.expectApproxEqAbs(want_rotation[lane], got_rotation[lane], 1e-6);
        }
        for (0..3) |lane| {
            try std.testing.expectApproxEqAbs(want_scale[lane], got_scale[lane], 1e-6);
        }
        // The stateless door has to answer the same thing as the cached one.
        try expectMatNear(world_matrices.worldOf(&world, entity), pass.worldOf(entity), 1e-6);
    }
}

test "moving a parent moves its children in world space" {
    var world = World.init(allocator);
    defer world.deinit();

    const pile = try spawn(&world, "Pile", .{}, null);
    const crate = try spawn(&world, "Crate", .{ .position = math.vec3(0, 0.5, 0) }, pile);

    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();
    _ = try pass.update(&world);
    try std.testing.expectApproxEqAbs(@as(f32, 0), pass.positionOf(crate)[0], 1e-6);

    // The gate's move: the parent by (1.35, 0, 0).
    world.getComponentMut(pile, Transform).?.position = math.vec3(1.35, 0, 0);
    try std.testing.expect(try pass.update(&world));
    try std.testing.expectApproxEqAbs(@as(f32, 1.35), pass.positionOf(crate)[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), pass.positionOf(crate)[1], 1e-6);
    // The stored local never moved — that is the whole contract.
    try std.testing.expectApproxEqAbs(@as(f32, 0), world.getComponent(crate, Transform).?.position[0], 1e-6);
}

test "a rotated, scaled parent carries its child around" {
    var world = World.init(allocator);
    defer world.deinit();

    const arm = try spawn(&world, "Arm", .{
        .rotation = rotated(90, math.vec3_up),
        .scale = math.vec3(2, 2, 2),
    }, null);
    const hand = try spawn(&world, "Hand", .{ .position = math.vec3(1, 0, 0) }, arm);

    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();
    _ = try pass.update(&world);

    // +X scaled by 2, then turned 90° about +Y: (2, 0, 0) → (0, 0, -2).
    const position = pass.positionOf(hand);
    try std.testing.expectApproxEqAbs(@as(f32, 0), position[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), position[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -2), position[2], 1e-5);
    // And the world scale is the product.
    try std.testing.expectApproxEqAbs(@as(f32, 2), pass.transformOf(hand).scale[0], 1e-5);
}

test "an unchanged world costs one comparison and no recompute" {
    var world = World.init(allocator);
    defer world.deinit();

    const root = try spawn(&world, "Root", .{ .position = math.vec3(1, 0, 0) }, null);
    _ = try spawn(&world, "Child", .{ .position = math.vec3(0, 1, 0) }, root);

    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();

    try std.testing.expect(try pass.update(&world));
    try std.testing.expectEqual(@as(u64, 1), pass.recomputes);
    const revision = pass.revision;

    // Nothing moved: no recompute, no new revision.
    try std.testing.expect(!(try pass.update(&world)));
    try std.testing.expect(!(try pass.update(&world)));
    try std.testing.expectEqual(@as(u64, 1), pass.recomputes);
    try std.testing.expectEqual(revision, pass.revision);

    // Every input that can move a matrix is watched.
    world.getComponentMut(root, Transform).?.position = math.vec3(2, 0, 0);
    try std.testing.expect(try pass.update(&world));
    try std.testing.expect(!(try pass.update(&world)));

    const late = try spawn(&world, "Late", .{ .position = math.vec3(0, 0, 3) }, null);
    try std.testing.expect(try pass.update(&world));

    world.clearParent(late);
    try std.testing.expect(!(try pass.update(&world))); // it had no parent to clear
    try world.setParent(late, root);
    try std.testing.expect(try pass.update(&world));

    // Losing the component makes the local the identity, which is a change
    // exactly when the transform was not already the identity.
    world.removeComponent(late, Transform);
    try std.testing.expect(try pass.update(&world));

    world.destroyEntity(late);
    try std.testing.expect(try pass.update(&world));
    try std.testing.expect(!pass.covers(late));
    try expectMatNear(math.identity(), pass.worldOf(late), 1e-6);
}

test "an unwritten world is one integer compare: no snapshot, no recompute" {
    var world = World.init(allocator);
    defer world.deinit();
    const root = try spawn(&world, "Root", .{ .position = math.vec3(1, 0, 0) }, null);
    const child = try spawn(&world, "Child", .{ .position = math.vec3(0, 1, 0) }, root);

    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();
    try std.testing.expect(try pass.update(&world));
    try std.testing.expectEqual(@as(u64, 1), pass.snapshots);

    // Nobody wrote: `World.write_revision` is where it was, so the pass does
    // not even look at the transforms.
    for (0..10) |_| try std.testing.expect(!(try pass.update(&world)));
    try std.testing.expectEqual(@as(u64, 1), pass.snapshots);
    try std.testing.expectEqual(@as(u64, 1), pass.recomputes);

    // A write that cannot move a matrix (a name) costs the snapshot and the
    // comparison, and still no recompute: `revision` holds for the consumers
    // keyed on it.
    const revision = pass.revision;
    try world.setName(child, "Renamed");
    try std.testing.expect(!(try pass.update(&world)));
    try std.testing.expectEqual(@as(u64, 2), pass.snapshots);
    try std.testing.expectEqual(revision, pass.revision);

    // A write that does move one recomputes, once.
    world.getComponentMut(root, Transform).?.position = math.vec3(3, 0, 0);
    try std.testing.expect(try pass.update(&world));
    try std.testing.expect(!(try pass.update(&world)));
    try std.testing.expectEqual(@as(u64, 3), pass.snapshots);
    try std.testing.expectApproxEqAbs(@as(f32, 3), pass.positionOf(child)[0], 1e-6);
}

test "a different world is never mistaken for the one the pass last saw" {
    // Two worlds with the same content at the same address in turn: the
    // revision is unique per world, so the second one is looked at.
    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();
    {
        var world = World.init(allocator);
        defer world.deinit();
        _ = try spawn(&world, "Here", .{ .position = math.vec3(1, 0, 0) }, null);
        try std.testing.expect(try pass.update(&world));
    }
    var world = World.init(allocator);
    defer world.deinit();
    const moved = try spawn(&world, "Here", .{ .position = math.vec3(5, 0, 0) }, null);
    try std.testing.expect(try pass.update(&world));
    try std.testing.expectApproxEqAbs(@as(f32, 5), pass.positionOf(moved)[0], 1e-6);

    // And swapping between two live worlds (a renderer screenshotting another
    // Session) answers each one's own matrices.
    var other = World.init(allocator);
    defer other.deinit();
    const there = try spawn(&other, "There", .{ .position = math.vec3(0, 0, 7) }, null);
    try std.testing.expect(try pass.update(&other));
    try std.testing.expectApproxEqAbs(@as(f32, 7), pass.positionOf(there)[2], 1e-6);
    try std.testing.expect(try pass.update(&world));
    try std.testing.expectApproxEqAbs(@as(f32, 5), pass.positionOf(moved)[0], 1e-6);
}

test "a NaN transform reads as unchanged instead of rebuilding every frame" {
    var world = World.init(allocator);
    defer world.deinit();
    const entity = try spawn(&world, "Broken", .{ .position = math.vec3(std.math.nan(f32), 0, 0) }, null);
    _ = entity;

    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();
    try std.testing.expect(try pass.update(&world));
    // `std.meta.eql` would say "changed" here forever (NaN != NaN); the byte
    // comparison says what the author means: nothing moved.
    try std.testing.expect(!(try pass.update(&world)));
}

test "invalidate forces the next update to recompute" {
    var world = World.init(allocator);
    defer world.deinit();
    _ = try spawn(&world, "Root", .{ .position = math.vec3(1, 2, 3) }, null);

    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();
    try std.testing.expect(try pass.update(&world));
    try std.testing.expect(!(try pass.update(&world)));
    pass.invalidate();
    try std.testing.expect(try pass.update(&world));
}

test "a 5,000-deep chain composes exactly, past hierarchy.max_depth" {
    const depth: usize = 5000;
    var world = World.init(allocator);
    defer world.deinit();

    var chain = try allocator.alloc(Entity, depth);
    defer allocator.free(chain);
    var index: usize = 0;
    while (index < depth) : (index += 1) {
        chain[index] = try spawn(
            &world,
            "Link",
            .{ .position = math.vec3(1, 0, 0) },
            if (index == 0) null else chain[index - 1],
        );
    }

    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();
    try std.testing.expect(try pass.update(&world));

    // Each link offsets +1 on X, so link n is at x = n + 1.
    try std.testing.expectApproxEqAbs(@as(f32, 1), pass.positionOf(chain[0])[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 64), pass.positionOf(chain[63])[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, depth), pass.positionOf(chain[depth - 1])[0], 1e-2);

    // And this is the case the stateless walk cannot answer: it stops at
    // `hierarchy.max_depth` ancestors, so it reports 65 rather than 5000.
    const capped = hierarchy.worldMatrix(&world, chain[depth - 1]);
    try std.testing.expectApproxEqAbs(
        @as(f32, hierarchy.max_depth + 1),
        world_matrices.translationOf(capped)[0],
        1e-3,
    );
}

test "5,000 entities cost one pass, and an unchanged frame costs no pass" {
    const count: usize = 5000;
    var world = World.init(allocator);
    defer world.deinit();

    // A realistic shape rather than one chain: 500 parents of 9 children each.
    var index: usize = 0;
    var parent: ?Entity = null;
    while (index < count) : (index += 1) {
        const is_root = index % 10 == 0;
        const entity = try spawn(
            &world,
            "Node",
            .{ .position = math.vec3(@floatFromInt(index % 10), 0.5, @floatFromInt(index / 10)) },
            if (is_root) null else parent,
        );
        if (is_root) parent = entity;
    }
    try std.testing.expectEqual(count, world.entityCount());

    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();

    var timer = bench.Stopwatch.start(std.testing.io);
    try std.testing.expect(try pass.update(&world));
    const first = timer.lap();

    try std.testing.expect(!(try pass.update(&world)));
    const unchanged = timer.lap();
    // Nothing wrote: no snapshot either (`World.write_revision`).
    try std.testing.expectEqual(@as(u64, 1), pass.snapshots);

    // A write that moves nothing: the snapshot and the compare, no recompute.
    try world.setName(0, "Renamed");
    _ = timer.lap();
    try std.testing.expect(!(try pass.update(&world)));
    const written = timer.lap();
    try std.testing.expectEqual(@as(u64, 2), pass.snapshots);

    try std.testing.expectEqual(count, pass.count());
    try std.testing.expectEqual(@as(u64, 1), pass.recomputes);

    // Guards against an accidental O(n²). Measured on a test machine in
    // a Debug build: the full pass 2.8 ms, a written-but-unmoved frame 1.5 ms
    // (the snapshot), an unwritten one under a microsecond — it was 1.5 ms
    // too before `World.write_revision`. The bounds are ~700x those numbers
    // so a slow CI box still passes while a quadratic walk (~25 M matrix
    // multiplies) cannot.
    try std.testing.expect(first < 2 * std.time.ns_per_s);
    try std.testing.expect(written < first + std.time.ns_per_s);
    try std.testing.expect(unchanged < written + std.time.ns_per_s);
    if (dump_timings) {
        std.debug.print("world_matrices: {d} entities, first {d} ns, written {d} ns, unchanged {d} ns\n", .{ count, first, written, unchanged });
    }
}

/// Flip to print the cost numbers the bounds above are set from.
const dump_timings = false;

test "a parent cycle is survived rather than looped on" {
    var world = World.init(allocator);
    defer world.deinit();
    const first = try spawn(&world, "First", .{ .position = math.vec3(1, 0, 0) }, null);
    const second = try spawn(&world, "Second", .{ .position = math.vec3(0, 1, 0) }, null);
    const outside = try spawn(&world, "Outside", .{ .position = math.vec3(0, 0, 5) }, null);

    // `World.setParent` rejects this, so the cycle is planted straight into the
    // parent store — the point is that the pass terminates even on a world no
    // supported path can build.
    try world.parents.insert(first, .{ .entity = second });
    try world.parents.insert(second, .{ .entity = first });

    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();
    try std.testing.expect(try pass.update(&world));
    try std.testing.expect(pass.covers(first));
    try std.testing.expect(pass.covers(second));
    // The untangled entity is unaffected by its neighbours' knot.
    try std.testing.expectApproxEqAbs(@as(f32, 5), pass.positionOf(outside)[2], 1e-6);
}

test "a scene round-trip keeps the locals while the pass reports the worlds" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    var world = World.init(allocator);
    defer world.deinit();
    const pile = try spawn(&world, "Pile", .{ .position = math.vec3(1.35, 0, 0) }, null);
    const crate = try spawn(&world, "Crate", .{ .position = math.vec3(0, 0.5, 0) }, pile);

    const json = try serialization.worldToJson(allocator, &world, &registry);
    defer allocator.free(json);

    var restored = World.init(allocator);
    defer restored.deinit();
    try serialization.worldFromJson(allocator, &restored, &registry, json);

    // The file stores the LOCAL transform (docs/PROJECT_FORMAT.md).
    try std.testing.expectApproxEqAbs(
        @as(f32, 0),
        restored.getComponent(crate, Transform).?.position[0],
        1e-6,
    );
    try std.testing.expectEqual(pile, restored.getParent(crate).?);

    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();
    _ = try pass.update(&restored);
    try std.testing.expectApproxEqAbs(@as(f32, 1.35), pass.positionOf(crate)[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), pass.positionOf(crate)[1], 1e-6);
}

/// The entities `changes` names, ascending; `error.Everything` for `.all`.
fn named(changes: world_mod.Changes, into: *std.ArrayList(Entity)) ![]const Entity {
    into.clearRetainingCapacity();
    var asked = changes;
    switch (asked) {
        .none => {},
        .all => return error.Everything,
        .some => |*some| while (some.next()) |entity| try into.append(allocator, entity),
    }
    return into.items;
}

test "one thing moved composes that one and what hangs from it, and says who" {
    var world = World.init(allocator);
    defer world.deinit();
    var found: std.ArrayList(Entity) = .empty;
    defer found.deinit(allocator);
    // Three hundred still things around an arm with a hand and a finger.
    for (0..150) |index| _ = try spawn(&world, "Still", .{ .position = math.vec3(@floatFromInt(index), 0, 0) }, null);
    const arm = try spawn(&world, "Arm", .{ .position = math.vec3(0, 1, 0) }, null);
    const hand = try spawn(&world, "Hand", .{ .position = math.vec3(1, 0, 0) }, arm);
    const finger = try spawn(&world, "Finger", .{ .position = math.vec3(0.1, 0, 0) }, hand);
    for (0..150) |index| _ = try spawn(&world, "Still", .{ .position = math.vec3(@floatFromInt(index), 0, 5) }, null);

    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();
    try std.testing.expect(try pass.update(&world));
    try std.testing.expectEqual(@as(u64, 303), pass.composed);

    // The leaf: one matrix.
    var revision = pass.revision;
    world.getComponentMut(finger, Transform).?.position = math.vec3(0.2, 0, 0);
    try std.testing.expect(try pass.update(&world));
    try std.testing.expectEqual(@as(u64, 304), pass.composed);
    try std.testing.expectEqualSlices(Entity, &.{finger}, try named(pass.movedSince(revision), &found));

    // The arm: itself, the hand and the finger, and each of them once though
    // the finger was written as well.
    revision = pass.revision;
    world.getComponentMut(arm, Transform).?.position = math.vec3(0, 2, 0);
    world.getComponentMut(finger, Transform).?.position = math.vec3(0.3, 0, 0);
    try std.testing.expect(try pass.update(&world));
    try std.testing.expectEqual(@as(u64, 307), pass.composed);
    try std.testing.expectEqualSlices(Entity, &.{ arm, hand, finger }, try named(pass.movedSince(revision), &found));
    try std.testing.expectApproxEqAbs(@as(f32, 1.3), pass.positionOf(finger)[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2), pass.positionOf(finger)[1], 1e-6);

    // Asked for and left alone, or renamed: nobody moved.
    revision = pass.revision;
    _ = world.getComponentMut(arm, Transform).?;
    try world.setName(hand, "Glove");
    try std.testing.expect(!(try pass.update(&world)));
    try std.testing.expect(pass.movedSince(revision) == .none);
    try std.testing.expectEqual(@as(u64, 307), pass.composed);

    // The hand gone: it is named, and so is the finger it let go of.
    world.destroyEntity(hand);
    try std.testing.expect(try pass.update(&world));
    try std.testing.expectEqualSlices(Entity, &.{ hand, finger }, try named(pass.movedSince(revision), &found));
    try std.testing.expect(!pass.covers(hand));
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), pass.positionOf(finger)[0], 1e-6);

    // A pass told to forget has no list to give.
    revision = pass.revision;
    pass.invalidate();
    try std.testing.expect(pass.movedSince(revision) == .all);
}

test "what keeps moving is looked at once a frame, and what stopped once more" {
    var world = World.init(allocator);
    defer world.deinit();
    for (0..200) |index| _ = try spawn(&world, "Still", .{ .position = math.vec3(@floatFromInt(index), 0, 0) }, null);
    var movers: [40]Entity = undefined;
    for (&movers, 0..) |*mover, index| mover.* = try spawn(&world, "Mover", .{ .position = math.vec3(0, 0, @floatFromInt(index)) }, null);

    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    _ = try pass.update(&world);
    for (0..7) |step| {
        // From the sixth step on only ten of them go on.
        const going = movers[0..if (step < 5) 40 else 10];
        motion.beginStep(&world);
        for (going) |mover| world.getComponentMut(mover, Transform).?.position += math.vec3(0.1, 0, 0);
        motion.endStep(&world);
        // Two frames of one step, then the next.
        for ([_]f32{ 0.25, 0.75 }) |alpha| {
            const before = pass.looked;
            _ = try pass.updateWith(&world, motion.presentation(alpha));
            const stopped: u64 = if (step == 5 and alpha == 0.25) 30 else 0;
            try std.testing.expectEqual(going.len + stopped, pass.looked - before);
            const drawn = @as(f32, @floatFromInt(step)) * 0.1 + alpha * 0.1;
            try std.testing.expectApproxEqAbs(drawn, pass.positionOf(movers[0])[0], 1e-5);
        }
        try std.testing.expectApproxEqAbs(@as(f32, if (step < 5) @as(f32, @floatFromInt(step)) * 0.1 + 0.075 else 0.5), pass.positionOf(movers[39])[0], 1e-5);
    }
}

test "through a long random run, the pass is to the bit what composing everything from scratch gives" {
    const id_count = 900;
    var world = World.init(allocator);
    defer world.deinit();
    var prng = std.Random.DefaultPrng.init(0x3a7e);
    const random = prng.random();
    var motion = smooth_motion.Motion.init(allocator);
    defer motion.deinit();
    var pass = world_matrices.WorldMatrices.init(allocator);
    defer pass.deinit();
    var before: [id_count]Mat = @splat(math.identity());
    var covered: [id_count]bool = @splat(false);
    var moved = try std.DynamicBitSetUnmanaged.initEmpty(allocator, id_count);
    defer moved.deinit(allocator);
    for (0..160) |round| {
        const revision = pass.revision;
        const stepped = random.boolean();
        if (stepped) motion.beginStep(&world);
        for (0..random.uintLessThan(usize, 60)) |_| {
            const entity = random.uintLessThan(u32, id_count);
            if (!world.isAlive(entity)) {
                try world.createEntityWithId(entity);
                if (random.uintLessThan(u32, 4) != 0) try world.setComponent(entity, Transform, randomTransform(random));
                continue;
            }
            switch (random.uintLessThan(u32, 8)) {
                0 => world.destroyEntity(entity),
                1 => try world.setComponent(entity, Transform, randomTransform(random)),
                2, 3 => if (world.getComponentMut(entity, Transform)) |local| {
                    local.position += math.vec3(0.05, 0, 0.01);
                },
                4 => world.removeComponent(entity, Transform),
                5, 6 => world.setParent(entity, random.uintLessThan(u32, id_count)) catch |err| switch (err) {
                    error.EntityNotAlive, error.HierarchyCycle, error.TooManyChildren => {},
                    else => return err,
                },
                else => world.clearParent(entity),
            }
        }
        if (round == 90) world.clear();
        if (stepped) motion.endStep(&world);
        const view = if (random.boolean()) motion.presentation(random.float(f32)) else null;
        _ = try pass.updateWith(&world, view);

        var fresh = world_matrices.WorldMatrices.init(allocator);
        defer fresh.deinit();
        _ = try fresh.updateWith(&world, view);
        moved.unsetAll();
        var changes = pass.movedSince(revision);
        switch (changes) {
            .none => {},
            .all => moved.setAll(),
            .some => |*some| while (some.next()) |entity| moved.set(entity),
        }
        for (0..id_count) |index| {
            const entity: Entity = @intCast(index);
            errdefer std.debug.print("round {d}, entity {d}\n", .{ round, entity });
            try std.testing.expectEqual(fresh.covers(entity), pass.covers(entity));
            const matrix = pass.worldOf(entity);
            try std.testing.expectEqualSlices(u8, std.mem.asBytes(&fresh.worldOf(entity)), std.mem.asBytes(&matrix));
            // Whoever's answer is another than last time was named.
            if (pass.covers(entity) != covered[index] or !std.mem.eql(u8, std.mem.asBytes(&before[index]), std.mem.asBytes(&matrix))) {
                try std.testing.expect(moved.isSet(index));
            }
            before[index] = matrix;
            covered[index] = pass.covers(entity);
        }
    }
}

fn randomTransform(random: std.Random) Transform {
    return .{
        .position = math.vec3(random.float(f32) * 20 - 10, random.float(f32) * 4, random.float(f32) * 20 - 10),
        .rotation = rotated(random.float(f32) * 360, math.vec3_up),
        .scale = math.vec3(0.5 + random.float(f32), 0.5 + random.float(f32), 0.5 + random.float(f32)),
    };
}

test "a look that runs out of memory starts over, it does not keep half a world" {
    var world = World.init(allocator);
    defer world.deinit();
    for (0..40) |index| _ = try spawn(&world, "Thing", .{ .position = math.vec3(@floatFromInt(index), 0, 0) }, null);
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{ .fail_index = fail_index });
        var pass = world_matrices.WorldMatrices.init(failing.allocator());
        defer pass.deinit();
        _ = pass.update(&world) catch {
            // The memory is back: the next look has everything.
            failing.fail_index = std.math.maxInt(usize);
            _ = try pass.update(&world);
            for (0..40) |index| try std.testing.expectEqual(@as(f32, @floatFromInt(index)), pass.positionOf(@intCast(index))[0]);
            continue;
        };
        break;
    }
    try std.testing.expect(fail_index > 3);
}
