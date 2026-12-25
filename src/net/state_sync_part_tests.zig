//! A state that no snapshot carries, from one end to the other: parts that fit, that
//! never take anything away, that come to the whole of it, and that leave no row out
//! for ever.
const std = @import("std");
const components = @import("../components/mod.zig");
const component_registry = @import("../ecs/component_registry.zig");
const math = @import("../math/vec.zig");
const quantize = @import("quantize.zig");
const state_sync = @import("state_sync.zig");
const state_sync_part = @import("state_sync_part.zig");
const replication = @import("replication.zig");
const world_mod = @import("../ecs/world.zig");

const Entity = world_mod.Entity;
const Quests = components.Quests;
const Record = replication.Record;
const World = world_mod.World;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The host's entity with `Quests`, what the client said it has of it, and what the
/// client shows.
const Ends = struct {
    registry: component_registry.ComponentRegistry,
    layout: replication.Layout,
    world: World,
    entity: Entity,
    baseline: Record,
    shown: Record,
    from: usize = 0,

    fn init(self: *Ends, fields: []const u8) !void {
        self.registry = .init(allocator);
        try components.registerBuiltins(&self.registry);
        var spec: components.Replicated = .{ .velocity = false };
        spec.setFields(fields);
        self.layout = try replication.buildLayout(allocator, &self.registry, &spec, null);
        self.world = .init(allocator);
        self.entity = try self.world.createNamedEntity("Game");
        self.baseline = try replication.defaultRecord(allocator, &self.layout);
        self.shown = try self.baseline.clone(allocator);
        self.from = 0;
    }

    fn deinit(self: *Ends) void {
        self.shown.deinit(allocator);
        self.baseline.deinit(allocator);
        self.world.deinit();
        self.layout.deinit(allocator);
        self.registry.deinit();
    }

    fn now(self: *Ends) !Record {
        return replication.capture(allocator, &self.layout, &self.world, self.entity, null, .{});
    }

    /// One part, from the host to the client and back: false when there was none.
    fn send(self: *Ends, room: usize, splits: bool) !bool {
        var record = try self.now();
        defer record.deinit(allocator);
        const part = try state_sync_part.cut(allocator, &self.layout, &record, &self.baseline, self.from, room, splits) orelse return false;
        var sent = part.record;
        defer sent.deinit(allocator);
        var buffer: [4096]u8 = undefined;
        var writer = quantize.BitWriter.init(&buffer);
        replication.encodePart(&writer, &self.layout, &sent, &self.baseline);
        try expect(!writer.overflow and writer.bit <= room);
        var reader = quantize.BitReader.init(buffer[0..writer.byteLen()]);
        const read = try replication.decode(allocator, &reader, &self.layout, &self.baseline);
        errdefer {
            var gone = read;
            gone.deinit(allocator);
        }
        try expect(read.eql(&sent));
        const over = try state_sync_part.lay(allocator, &self.layout, &read, &self.baseline, &self.shown);
        self.shown.deinit(allocator);
        self.shown = over;
        self.baseline.deinit(allocator);
        self.baseline = read;
        self.from = part.next;
        return true;
    }

    /// What the client shows, as a component.
    fn seen(self: *Ends, world: *World) !*const Quests {
        const entity = try world.createEntity();
        try replication.apply(world, &self.layout, entity, &self.shown, .{});
        return world.getComponent(entity, Quests).?;
    }
};

fn fill(quests: *Quests, count: usize, steps: usize, code: u8) void {
    for (0..count) |index| {
        var buffer: [32]u8 = undefined;
        const row = quests.take(std.fmt.bufPrint(&buffer, "a_quest_with_a_long_name_{d:0>2}", .{index}) catch unreachable).?;
        quests.quests[row].state = .on;
        for (0..steps) |step| quests.quests[row].setStep(step, code);
    }
}

test "sixty-four quests come over in parts that fit, row by row, and no row is half there" {
    var ends: Ends = undefined;
    try ends.init("Quests");
    defer ends.deinit();
    var quests: Quests = .{};
    fill(&quests, 64, 32, 7);
    try ends.world.setComponent(ends.entity, Quests, quests);
    var parts: usize = 0;
    var rows: usize = 0;
    var all = try ends.now();
    defer all.deinit(allocator);
    while (!ends.baseline.eql(&all)) {
        try expect(try ends.send(7600, true));
        parts += 1;
        var world: World = .init(allocator);
        defer world.deinit();
        const seen = try ends.seen(&world);
        try expect(seen.all().len > rows or ends.baseline.eql(&all));
        rows = seen.all().len;
        for (seen.all(), quests.quests[0..rows]) |*quest, *wanted| try std.testing.expectEqualDeep(wanted.*, quest.*);
    }
    try expectEqual(@as(usize, 64), rows);
    // 64 rows of about 100 bytes, in parts of 950.
    try expect(parts >= 6 and parts <= 9);
    try expect(ends.shown.eql(&all));
}

test "a part takes nothing away of what the client has, and says nothing of rows that are gone" {
    var ends: Ends = undefined;
    try ends.init("Quests");
    defer ends.deinit();
    var quests: Quests = .{};
    fill(&quests, 64, 20, 3);
    try ends.world.setComponent(ends.entity, Quests, quests);
    // The client has all of it from elsewhere (its spawn), and has said so of nothing.
    ends.shown.deinit(allocator);
    ends.shown = try ends.now();
    quests.quests[60].setStep(0, 9);
    try ends.world.setComponent(ends.entity, Quests, quests);
    while (try ends.send(6000, true)) {
        var world: World = .init(allocator);
        defer world.deinit();
        const seen = try ends.seen(&world);
        try expectEqual(@as(usize, 64), seen.all().len);
        for (seen.all(), 0..) |*quest, index| {
            try expectEqual(components.quests_mod.State.on, quest.state);
            if (index != 60) try expectEqual(@as(u8, 3), quest.step(0));
        }
    }
    var world: World = .init(allocator);
    defer world.deinit();
    try expectEqual(@as(u8, 9), (try ends.seen(&world)).quests[60].step(0));
}

test "rows that change all the time leave none behind them waiting for ever" {
    var ends: Ends = undefined;
    try ends.init("Quests");
    defer ends.deinit();
    var quests: Quests = .{};
    fill(&quests, 64, 32, 1);
    for (2..40) |code| {
        // Every row but the last is another one in every snapshot.
        for (quests.quests[0..63]) |*quest| {
            for (0..32) |step| quest.setStep(step, @intCast(code));
        }
        try ends.world.setComponent(ends.entity, Quests, quests);
        try expect(try ends.send(7600, true));
        var world: World = .init(allocator);
        defer world.deinit();
        const seen = try ends.seen(&world);
        if (seen.all().len == 64) {
            try expectEqual(@as(u8, 1), seen.quests[63].step(31));
            return;
        }
    }
    return error.NeverCame;
}

test "a row that no snapshot carries goes in two, when there is room for much of it" {
    var ends: Ends = undefined;
    try ends.init("Quests");
    defer ends.deinit();
    var quests: Quests = .{};
    fill(&quests, 1, 32, 5);
    try ends.world.setComponent(ends.entity, Quests, quests);
    // 98 bytes, and 60 of room: that there are quests at all goes ahead, and the row
    // waits, unless it may be split.
    const room = ends.layout.slots.len + 60 * 8;
    try expect(try ends.send(room, false));
    try expect(!try ends.send(room, false));
    try expect(!try ends.send(10, true));
    var all = try ends.now();
    defer all.deinit(allocator);
    var parts: usize = 0;
    while (!ends.baseline.eql(&all)) : (parts += 1) try expect(try ends.send(ends.layout.slots.len + 68 * 8, true));
    try expectEqual(@as(usize, 2), parts);
    // Nothing is left to send.
    try expect(!try ends.send(8000, true));
}

test "what came in parts before a thing was here goes over what it was told with" {
    var ends: Ends = undefined;
    try ends.init("Quests");
    defer ends.deinit();
    var quests: Quests = .{};
    fill(&quests, 64, 20, 3);
    try ends.world.setComponent(ends.entity, Quests, quests);
    const told = try ends.now();
    // A step is done, and the two parts with it come while the picture is not there yet.
    quests.quests[1].setStep(0, 9);
    try ends.world.setComponent(ends.entity, Quests, quests);
    var plain = try ends.baseline.clone(allocator);
    defer plain.deinit(allocator);
    var remote = state_sync.client.Remote{ .local = ends.entity, .layout = &ends.layout, .mode = .waiting, .from = 8 };
    defer remote.deinit(allocator);
    for ([_]u32{ 4, 5 }, [_]u64{ 8, 10 }) |seq, tick| {
        try expect(try ends.send(6000, true));
        var shown = try ends.shown.clone(allocator);
        errdefer shown.deinit(allocator);
        const part = try ends.baseline.clone(allocator);
        try expect(remote.insert(allocator, .{ .seq = seq, .tick = tick, .record = shown, .part = part }));
    }
    try remote.begin(allocator, told, &plain);
    // The snapshot of the tick it was told of stays: the next may be the difference from it.
    try expectEqual(@as(usize, 2), remote.count);
    for (remote.history[0..2], [_]u32{ 4, 5 }) |*received, seq| {
        try expectEqual(@as(?u32, seq), received.seq);
        var world: World = .init(allocator);
        defer world.deinit();
        const entity = try world.createEntity();
        try replication.apply(&world, &ends.layout, entity, &received.record, .{});
        const seen = world.getComponent(entity, Quests).?;
        try expectEqual(@as(usize, 64), seen.all().len);
        for (seen.all(), 0..) |*quest, index| try expectEqual(@as(u8, if (index == 1) 9 else 3), quest.step(0));
    }
}

/// What a character has that takes more than a snapshot when it is sent whole.
const everything = "Animator, LimbIk, PosedBones, Ragdoll";

/// The host's one lies with both hands and feet held to something and every finger
/// bent by hand.
fn layDown(ends: *Ends) !void {
    const world = &ends.world;
    try world.setComponent(ends.entity, components.Animator, .{ .time = 1.25 });
    var limbs = components.LimbIk{};
    for ([_][]const u8{ "LeftHand", "RightHand", "LeftFoot", "RightFoot" }, 1..) |bone, number| {
        const limb = limbs.add(bone, bone).?;
        const at: f32 = @floatFromInt(number);
        limb.mode = .reach;
        limb.target = math.vec3(at, 1.234 * at, -at);
        limb.normal = math.vec3(0, 0, 1);
        limb.goal = limb.target;
        limb.goal_normal = limb.normal;
        limb.planted = true;
        limb.shown = 1;
    }
    try world.setComponent(ends.entity, components.LimbIk, limbs);
    var posed = components.PosedBones{};
    for (0..components.posed_bones_mod.max_bones) |number| {
        var name: [32]u8 = undefined;
        try posed.set(try std.fmt.bufPrint(&name, "LeftHandFinger{d}", .{number}), .{ .turn = .{ 12.5, @floatFromInt(number), -40.25 } }, 0.25);
    }
    try world.setComponent(ends.entity, components.PosedBones, posed);
    var ragdoll = components.Ragdoll{ .state = .limp, .time = 3, .settled = true, .position = math.vec3(3.21, 0.12, -4.5), .joint_count = 16 };
    for (ragdoll.joints[0..16], 0..) |*joint, number| joint.* = .{ .part = @intCast(number), .turn = math.quatFromNormAxisAngle(math.vec3(0, 1, 0), 0.1 * @as(f32, @floatFromInt(number))) };
    try world.setComponent(ends.entity, components.Ragdoll, ragdoll);
}

/// Whether what the client shows has the host's fall, all of it, and the first
/// `limbs` and `bones` of its other rows as they are there.
fn expectHeld(ends: *Ends, limbs: usize, bones: usize) !void {
    var now = try ends.now();
    defer now.deinit(allocator);
    for (ends.layout.tableList()) |*table| {
        const rows = if (!table.waits) table.capacity() else if (table.capacity() == components.limb_ik_mod.max_limbs) limbs else bones;
        for (0..rows) |row| try std.testing.expectEqualSlices(u64, table.valuesOf(row, now.values), table.valuesOf(row, ends.shown.values));
        if (!table.waits) try expectEqual(now.values[table.count], ends.shown.values[table.count]);
    }
}

test "a character that lies with all it has comes over in parts, the fall whole in the first" {
    var ends: Ends = undefined;
    try ends.init(everything);
    defer ends.deinit();
    try layDown(&ends);
    var all = try ends.now();
    defer all.deinit(allocator);
    var parts: usize = 0;
    var had: usize = 0;
    while (!ends.baseline.eql(&all)) : (parts += 1) {
        try expect(parts < 4);
        try expect(try ends.send(1000 * 8, true));
        var world: World = .init(allocator);
        defer world.deinit();
        const hero = try world.createEntity();
        try replication.apply(&world, &ends.layout, hero, &ends.shown, .{});
        const ragdoll = world.getComponent(hero, components.Ragdoll).?;
        try expectEqual(components.RagdollState.limp, ragdoll.state);
        try expectEqual(@as(usize, 16), ragdoll.list().len);
        // What it has of the rest are the first rows, each as it is there.
        const limbs = world.getComponent(hero, components.LimbIk).?;
        const bones = world.getComponent(hero, components.PosedBones).?.list();
        try expect(limbs.limb_count + bones.len > had);
        had = limbs.limb_count + bones.len;
        for (bones) |*bone| try expect(bone.getBone().len > 0);
        try expectHeld(&ends, limbs.limb_count, bones.len);
    }
    try expect(parts > 1);
    try expect(ends.shown.eql(&all));
}

test "a fall that has no room goes not at all, and nothing of the character without it" {
    var ends: Ends = undefined;
    try ends.init(everything);
    defer ends.deinit();
    try layDown(&ends);
    for ([_]usize{ 0, 200, 800 }) |room| {
        try expect(!try ends.send(room, false));
        try expect(!try ends.send(room, true));
    }
    // The bones may be next: the fall goes before them.
    ends.from = ends.layout.slots.len - 1;
    try expect(try ends.send(4000, false));
    try expectHeld(&ends, 0, 0);
}

test "however little room there is and whatever changes meanwhile, a client has all of it once it stays as it is" {
    var random = std.Random.DefaultPrng.init(3);
    const some = random.random();
    for (0..30) |round| {
        errdefer std.debug.print("\nround {d}\n", .{round});
        var ends: Ends = undefined;
        try ends.init(everything);
        defer ends.deinit();
        try layDown(&ends);
        for (0..12) |_| {
            const posed = ends.world.getComponentMut(ends.entity, components.PosedBones).?;
            if (some.boolean()) posed.bones[some.uintLessThan(usize, posed.bones.len)].turn[2] = some.float(f32) * 90;
            // Those that go leave what they were behind them.
            if (some.uintLessThan(u32, 4) == 0) posed.bone_count = some.uintAtMost(u8, components.posed_bones_mod.max_bones);
            const limbs = ends.world.getComponentMut(ends.entity, components.LimbIk).?;
            if (some.uintLessThan(u32, 4) == 0) limbs.limb_count = some.uintAtMost(u8, 4);
            const ragdoll = ends.world.getComponentMut(ends.entity, components.Ragdoll).?;
            if (some.boolean()) ragdoll.joints[some.uintLessThan(usize, 16)].turn = math.quatFromNormAxisAngle(math.vec3(1, 0, 0), some.float(f32));
            // The host may have to begin with what the client had at first.
            if (some.uintLessThan(u32, 8) == 0) {
                ends.baseline.deinit(allocator);
                ends.baseline = try replication.defaultRecord(allocator, &ends.layout);
            }
            if (try ends.send(some.intRangeAtMost(usize, 3000, 9000), some.boolean())) try expectHeld(&ends, 0, 0);
        }
        for (0..14) |_| {
            if (!try ends.send(4000, false)) break;
        } else return error.NeverWhole;
        var all = try ends.now();
        defer all.deinit(allocator);
        try expect(ends.baseline.eql(&all));
        try expectHeld(&ends, ends.world.getComponent(ends.entity, components.LimbIk).?.limb_count, ends.world.getComponent(ends.entity, components.PosedBones).?.bone_count);
    }
}

test "where a thing is goes in every part, however much of it is still on its way" {
    var ends: Ends = undefined;
    try ends.init("Transform.position, Quests");
    defer ends.deinit();
    var quests: Quests = .{};
    fill(&quests, 64, 32, 7);
    try ends.world.setComponent(ends.entity, Quests, quests);
    for (1..5) |step| {
        const at: f32 = @floatFromInt(step);
        try ends.world.setComponent(ends.entity, components.Transform, .{ .position = math.vec3(at, 0, -at) });
        try expect(try ends.send(7600, true));
        for ([3]f32{ at, 0, -at }, replication.positionOf(&ends.layout, &ends.shown).?) |wanted, shown| try std.testing.expectApproxEqAbs(wanted, shown, 1e-3);
        try expect(ends.from != 0);
    }
}

/// Wear what `wanted` says of `count` shapes, each with the name a face of a model has.
fn wearFace(ends: *Ends, first: usize, count: usize, at: f32) !void {
    const worn = ends.world.getComponentMut(ends.entity, components.BlendShapes).?;
    worn.clear();
    for (first..first + count) |index| {
        var name: [32]u8 = undefined;
        try worn.set(try std.fmt.bufPrint(&name, "Expression{d:0>8}", .{index}), 0.5 + 0.4 * @sin(at + @as(f32, @floatFromInt(index))));
    }
}

/// Send until the client has all of it, in snapshots of a thousand bytes.
fn sendFace(ends: *Ends) !usize {
    for (1..60) |parts| {
        var all = try ends.now();
        defer all.deinit(allocator);
        // Whole, as the host tries first.
        var buffer: [16384]u8 = undefined;
        var writer = quantize.BitWriter.init(&buffer);
        replication.encode(&writer, &ends.layout, &all, &ends.baseline);
        if (writer.bit <= 7900) return parts;
        if (!try ends.send(7900, true)) return error.NothingWent;
    }
    return error.NeverWhole;
}

test "a face that changes most of what it wears comes over in parts that fit" {
    var ends: Ends = undefined;
    try ends.init("BlendShapes");
    defer ends.deinit();
    try ends.world.setComponent(ends.entity, components.BlendShapes, .{});
    try wearFace(&ends, 0, 150, 0);
    _ = try sendFace(&ends);
    // The first sixty go, a hundred others come behind the rest.
    try wearFace(&ends, 60, 190, 1);
    _ = try sendFace(&ends);
}

test "a face whose first shapes come back comes over in parts that fit" {
    var ends: Ends = undefined;
    try ends.init("BlendShapes");
    defer ends.deinit();
    try ends.world.setComponent(ends.entity, components.BlendShapes, .{});
    try wearFace(&ends, 60, 190, 0);
    _ = try sendFace(&ends);
    try wearFace(&ends, 0, 150, 1);
    _ = try sendFace(&ends);
}
