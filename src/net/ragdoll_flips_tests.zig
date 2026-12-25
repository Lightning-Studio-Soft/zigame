//! **A host that lies** about a character that falls (docs/NETWORKING.md →
//! "Characters that fall"): packets with some of their bits turned over, and
//! with noise behind them. What can be read is played: nothing is drawn where no
//! number is, and the simulation never has a speed it cannot count with (a debug
//! build stops at one).
const std = @import("std");
const components = @import("../components/mod.zig");
const component_registry = @import("../ecs/component_registry.zig");
const math = @import("../math/vec.zig");
const quantize = @import("quantize.zig");
const ragdoll_fixture = @import("../physics/ragdoll_fixture.zig");
const replication = @import("replication.zig");
const zphy = @import("zphysics");

const Stage = ragdoll_fixture.Stage;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Jolt's own complaints, counted instead of fatal.
const Complaints = struct {
    var count: usize = 0;

    fn begin() void {
        count = 0;
        zphy.registerAssertFailed(&note);
    }

    fn note(_: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8, _: u32) callconv(.c) bool {
        count += 1;
        return false;
    }
};

/// The fastest any part of its body goes, m/s.
fn fastest(stage: *Stage) f32 {
    const record = stage.jolt().skeletons.find(stage.model) orelse return 0;
    var most: f32 = 0;
    for (record.parts[0..record.count]) |part| {
        const speed = part.body.getLinearVelocity();
        most = @max(most, math.length3(math.vec3(speed[0], speed[1], speed[2]))[0]);
    }
    return most;
}

/// A fall and a rise as a host tells them, `fields` of them.
fn told(stage: *Stage, layout: *const replication.Layout, records: *std.ArrayList(replication.Record)) !void {
    for (0..12) |round| {
        if (round == 2) stage.ragdoll().fall();
        stage.run(12);
        try records.append(allocator, try replication.capture(allocator, layout, &stage.world, stage.model, null, .{}));
    }
}

test "packets with bits turned over throw no body about that falls by a host's word" {
    for ([_][]const u8{ "Ragdoll", "Animator, Ragdoll", "Animator, LimbIk, PosedBones, Ragdoll" }) |fields| {
        errdefer std.debug.print("\n[{s}]\n", .{fields});
        var registry = component_registry.ComponentRegistry.init(allocator);
        defer registry.deinit();
        try components.registerBuiltins(&registry);
        var replicated = components.Replicated{ .velocity = false };
        replicated.setFields(fields);
        var layout = try replication.buildLayout(allocator, &registry, &replicated, null);
        defer layout.deinit(allocator);
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        var limbs = components.LimbIk{};
        const limb = limbs.add("LeftHand", "LeftHand").?;
        limb.mode = .reach;
        limb.target = math.vec3(0.3, 1.2, 0.4);
        limb.goal = limb.target;
        limb.shown = 1;
        try stage.world.setComponent(stage.model, components.LimbIk, limbs);
        var bones = components.PosedBones{};
        try bones.set("Neck", .{ .turn = .{ 12, 20, -40 } }, 0.1);
        try stage.world.setComponent(stage.model, components.PosedBones, bones);
        var records: std.ArrayList(replication.Record) = .empty;
        defer {
            for (records.items) |*record| record.deinit(allocator);
            records.deinit(allocator);
        }
        try told(stage, &layout, &records);
        var generator = std.Random.DefaultPrng.init(0x5ec07d);
        const random = generator.random();
        var buffer: [8192]u8 = undefined;
        try components.ragdoll_mod.awaitWord(&stage.world, stage.model);
        Complaints.begin();
        defer zphy.registerAssertFailed(null);
        var taken: usize = 0;
        var most: f32 = 0;
        for (0..6000) |round| {
            const from = &records.items[random.uintLessThan(usize, records.items.len)];
            const to = &records.items[random.uintLessThan(usize, records.items.len)];
            var writer = quantize.BitWriter.init(&buffer);
            replication.encode(&writer, &layout, to, from);
            const used = (writer.bit + 7) / 8;
            if (used == 0) continue;
            for (0..1 + random.uintLessThan(usize, 12)) |_| buffer[random.uintLessThan(usize, used)] ^= @as(u8, 1) << random.int(u3);
            const noise: usize = if (random.uintLessThan(u8, 4) == 0) 512 else 0;
            random.bytes(buffer[used..][0..noise]);
            var reader = quantize.BitReader.init(buffer[0 .. used + noise]);
            var heard = replication.decode(allocator, &reader, &layout, from) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer heard.deinit(allocator);
            taken += 1;
            components.ragdoll_mod.listen(&stage.world, stage.model);
            const toward: ?*const replication.Record = if (random.boolean()) to else null;
            try replication.apply(&stage.world, &layout, stage.model, &heard, .{ .toward = toward, .blend = random.float(f32) });
            if (stage.world.getComponent(stage.model, components.Ragdoll) != null) try components.ragdoll_mod.heard(&stage.world, stage.model, random.float(f32) * 0.3);
            if (round % 3 != 0) continue;
            errdefer std.debug.print("\n[packet {d}]\n", .{round});
            stage.tick();
            most = @max(most, fastest(stage));
            for (try stage.drawn()) |*matrix| for (matrix.*) |row| try expect(std.math.isFinite(@reduce(.Add, row)));
            _ = stage.arena.reset(.retain_capacity);
            stage.last = &.{};
        }
        std.debug.print("\n[bits turned over] {s}: {d} packets taken, no part faster than {d:.0} m/s, Jolt complains {d} times", .{ fields, taken, most, Complaints.count });
        try expectEqual(@as(usize, 0), Complaints.count);
        try expect(taken > 1000);
    }
    std.debug.print("\n", .{});
}
