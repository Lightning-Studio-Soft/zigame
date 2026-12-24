//! **Rough handling** of characters that fall (`jolt_skeletons.zig` and what is
//! beside it): anything a game may do to them, in any order, several things in
//! one step. They are told to fall and to get up, pushed, put elsewhere, made
//! bigger, given another model, taken out and put back; their files are read
//! again, their simulation begins anew, and a file or a script has written
//! numbers no sane hand writes. Whatever was done, no bone is anywhere that is
//! not a place, no body is left behind, and once it is over each falls, lies
//! and gets up as if nothing had been. Every run is the same: a failure says
//! which seed and which step it was, and what was done before.
const std = @import("std");
const math = @import("../math/vec.zig");
const component_meta = @import("../ecs/component_meta.zig");
const field_access = @import("../ecs/field_access.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const animation_system = @import("../animation/system.zig");
const body_sample = @import("../animation/body_sample.zig");
const library_mod = @import("../animation/library.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const fixture = @import("ragdoll_fixture.zig");
const ragdoll_control = @import("ragdoll_control.zig");
const PhysicsWorld = @import("world.zig").PhysicsWorld;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Entity = world_mod.Entity;
const Ragdoll = components.Ragdoll;
const Transform = components.Transform;
const Who = fixture.Who;

/// How many stand in it.
const count = 4;
/// Steps of rough handling, and how likely one of them does something more.
const rough_steps = 400;
const again = 0.45;
const nobody = std.math.maxInt(Entity);

const Doing = enum {
    fall,
    rise,
    push,
    push_wildly,
    put,
    throw_crate,
    take_out_model,
    take_out_hero,
    take_out_ragdoll,
    strength,
    loose,
    size,
    other_model,
    clip,
    begin_anew,
    read_again,
    numbers,
    state_by_hand,
    turn_bone,
    lead_limb,
    orphan,
    lead,
};

const Rough = struct {
    world: World,
    library: library_mod.Library,
    simulation: *PhysicsWorld,
    generator: std.Random.DefaultPrng,
    scratch: std.heap.ArenaAllocator,
    heroes: [count]Entity = @splat(nobody),
    models: [count]Entity = @splat(nobody),
    kinds: [count]Who = .{ .climber, .fighter, .fox, .swarmling },
    crate: Entity = 0,
    /// What was done last, the newest at the end.
    done: [12]struct { step: usize = 0, what: ?Doing = null, to: usize = 0 } = @splat(.{}),
    step: usize = 0,

    const World = world_mod.World;

    fn init(self: *Rough, seed: u64) !void {
        self.* = .{
            .world = World.init(allocator),
            .library = library_mod.Library.init(allocator),
            .simulation = try PhysicsWorld.create(allocator),
            .generator = std.Random.DefaultPrng.init(seed),
            .scratch = std.heap.ArenaAllocator.init(allocator),
        };
        errdefer self.deinit();
        for (Who.all) |who| try who.put(&self.library);
        const floor = try self.world.createNamedEntity("Floor");
        try self.world.setComponent(floor, Transform, .{});
        try self.world.setComponent(floor, components.RigidBody, .{ .motion = .static });
        try self.world.setComponent(floor, components.Collider, .{ .shape = .plane });
        // A ledge to go over, and a lid too low to stand under.
        for ([_]math.Vec{ math.vec3(0, 0.6, -2.5), math.vec3(3, 1.1, 2.5) }, [_]math.Vec{ math.vec3(3, 0.6, 1), math.vec3(1, 0.1, 1) }) |at, half| {
            const block = try self.world.createNamedEntity("Block");
            try self.world.setComponent(block, Transform, .{ .position = at });
            try self.world.setComponent(block, components.RigidBody, .{ .motion = .static });
            try self.world.setComponent(block, components.Collider, .{ .shape = .box, .size = half });
        }
        self.crate = try self.world.createNamedEntity("Crate");
        try self.world.setComponent(self.crate, Transform, .{ .position = math.vec3(-4, 0.3, 0) });
        try self.world.setComponent(self.crate, components.RigidBody, .{ .mass = 30 });
        try self.world.setComponent(self.crate, components.Collider, .{ .shape = .box, .size = math.vec3(0.3, 0.3, 0.3) });
        for (0..count) |which| try self.stand(which);
    }

    fn deinit(self: *Rough) void {
        self.simulation.destroy();
        self.world.deinit();
        self.library.deinit();
        self.scratch.deinit();
    }

    fn tick(self: *Rough) void {
        self.simulation.useModels(&self.library);
        self.simulation.sync(&self.world);
        self.simulation.step(fixture.step_seconds);
        self.simulation.writeBack(&self.world);
        animation_system.tickWith(&self.world, .{ .library = &self.library }, fixture.step_seconds);
        self.step += 1;
    }

    /// Character `which` stands in its place, on a hero that is there or not.
    fn stand(self: *Rough, which: usize) !void {
        if (self.heroes[which] == nobody) self.heroes[which] = try self.world.createNamedEntity("Hero");
        if (self.models[which] != nobody) self.takeOut(self.models[which]);
        const across: f32 = @floatFromInt(which);
        self.models[which] = try self.kinds[which].stand(&self.world, self.heroes[which], math.vec3(across * 1.5 - 2.25, 0, 0));
    }

    /// Destroy `entity`; a model outlives its hero. Its number is somebody
    /// else's next.
    fn takeOut(self: *Rough, entity: Entity) void {
        self.world.destroyEntity(entity);
        for ([_]*[count]Entity{ &self.heroes, &self.models }) |list| {
            for (list) |*known| if (known.* != nobody and !self.world.isAlive(known.*)) {
                known.* = nobody;
            };
        }
    }

    fn within(self: *Rough, least: f32, most: f32) f32 {
        return least + (most - least) * self.generator.random().float(f32);
    }

    fn place(self: *Rough) math.Vec {
        return math.vec3(self.within(-4, 4), self.within(-0.5, 3), self.within(-4, 4));
    }

    /// A number of a place, a turn, a size or a push: a file and a script may
    /// write any there.
    fn wild(self: *Rough) f32 {
        const numbers = [_]f32{ 0, 1, -1, 0.001, 0.25, 3, -40, 1e-30, 1e5, -1e5, 1e18, 1e38, -1e38 };
        return numbers[self.generator.random().uintLessThan(usize, numbers.len)];
    }

    fn wildly(self: *Rough) math.Vec {
        return math.vec3(self.wild(), self.wild(), self.wild());
    }

    /// Write a number a file may hold into one of a component's fields, often
    /// the least or the most of its range.
    fn write(self: *Rough, component: anytype, meta: component_meta.ComponentMeta) void {
        const random = self.generator.random();
        const field = &meta.fields[random.uintLessThan(usize, meta.fields.len)];
        if (field.field_type != .float) return;
        const share: f64 = switch (random.uintLessThan(u8, 4)) {
            0 => 0,
            1 => 1,
            2 => 1e-12,
            else => random.float(f64),
        };
        field_access.writeFloat(@ptrCast(component), field, field.min + (field.max - field.min) * share);
    }

    fn oneOf(self: *Rough, texts: []const []const u8) []const u8 {
        return texts[self.generator.random().uintLessThan(usize, texts.len)];
    }

    fn disturb(self: *Rough) !void {
        const random = self.generator.random();
        const which = random.uintLessThan(usize, count);
        const what = random.enumValue(Doing);
        std.mem.copyForwards(@TypeOf(self.done[0]), self.done[0 .. self.done.len - 1], self.done[1..]);
        self.done[self.done.len - 1] = .{ .step = self.step, .what = what, .to = which };
        if (self.models[which] == nobody) try self.stand(which);
        const model = self.models[which];
        const hero = self.heroes[which];
        if (!self.world.hasComponent(model, Ragdoll)) try self.world.setComponent(model, Ragdoll, .{});
        const ragdoll = self.world.getComponentMut(model, Ragdoll).?;
        switch (what) {
            .fall => ragdoll.fall(),
            .rise => ragdoll.rise(),
            .push, .push_wildly => {
                const character = ragdoll_control.of(&self.world, &self.library, model) orelse return;
                const hard = 60 * self.within(0, 1) * self.within(0, 10);
                const way = math.vec3(self.within(-1, 1), self.within(-0.3, 1), self.within(-1, 1));
                _ = ragdoll_control.push(&self.world, self.simulation, &character, .{
                    .impulse = if (what == .push) way * math.splat3(hard) else self.wildly(),
                    .part = random.uintLessThan(u8, 24),
                    .point = if (random.boolean()) (if (what == .push) self.place() else self.wildly()) else null,
                });
            },
            .put => {
                if (random.uintLessThan(u8, 4) == 0) {
                    self.world.getComponentMut(model, Transform).?.position = self.wildly();
                    return;
                }
                const at = self.place();
                const whom = if (random.boolean() and hero != nobody) hero else model;
                self.world.getComponentMut(whom, Transform).?.position = at;
            },
            .throw_crate => {
                self.world.getComponentMut(self.crate, Transform).?.position = self.place();
                _ = self.simulation.setVelocity(self.crate, math.vec3(self.within(-9, 9), 1, self.within(-9, 9)));
            },
            .take_out_model => self.takeOut(model),
            .take_out_hero => {
                if (hero != nobody) self.takeOut(hero);
                // Another has its number in the same step, half of the time.
                if (random.boolean()) try self.stand(which);
            },
            .take_out_ragdoll => self.world.removeComponent(model, Ragdoll),
            .strength => {
                if (random.uintLessThan(u8, 3) == 0) return self.world.removeComponent(model, components.ActiveRagdoll);
                var active = components.ActiveRagdoll{ .strength = self.within(0, 1.5), .limp = random.uintLessThan(u8, 4) == 0 };
                for (0..random.uintLessThan(u8, 4)) |_| self.write(&active, components.active_ragdoll_meta);
                try self.world.setComponent(model, components.ActiveRagdoll, active);
            },
            .loose => ragdoll.setLoose(self.oneOf(&.{ "", "left arm", "left arm, head 0.5", "LeftUpperArm, LeftForearm 0.2, Hips", "tail 0.4", "nobody", ",,, 5", "chest 1e9" })),
            .size => {
                const size = if (random.uintLessThan(u8, 4) == 0) self.wild() else self.kinds[which].scale() * self.within(0.4, 2);
                self.world.getComponentMut(model, Transform).?.scale = math.vec3(size, size, size);
            },
            .other_model => {
                self.kinds[which] = random.enumValue(Who);
                const file = if (random.uintLessThan(u8, 4) == 0) self.oneOf(&.{ "", "assets/none.glb", "assets/climber.glb#Head" }) else self.kinds[which].file();
                self.world.getComponentMut(model, components.MeshRenderer).?.setMesh(file);
            },
            .clip => {
                var animator = components.Animator{};
                animator.setClip(self.oneOf(&.{ "Idle", "Walk", "Survey", "idle", "walk", "no such clip", "" }));
                if (random.boolean()) self.write(&animator, components.animator_meta);
                try self.world.setComponent(model, components.Animator, animator);
            },
            .begin_anew => self.simulation.reset(),
            .read_again => {
                const who = random.enumValue(Who);
                self.library.invalidate(who.file());
                try who.put(&self.library);
            },
            .numbers => switch (random.uintLessThan(u8, 6)) {
                0 => ragdoll.setBody(self.oneOf(&.{ "", "assets/none.body.json" })),
                1 => for ([_]components.ragdoll_mod.Side{ .back, .front, .left, .right }) |side| ragdoll.setClip(side, self.oneOf(&.{ "", "Idle", "Walk", "no such clip" })),
                else => {
                    for (0..4) |_| self.write(ragdoll, components.ragdoll_meta);
                },
            },
            .state_by_hand => {
                ragdoll.state = random.enumValue(components.RagdollState);
                ragdoll.time = self.within(0, 3);
                ragdoll.side = random.enumValue(components.ragdoll_mod.Side);
                ragdoll.settled = random.boolean();
                ragdoll.position = if (random.boolean()) self.place() else self.wildly();
                ragdoll.rotation = .{ self.wild(), self.wild(), self.wild(), self.wild() };
                ragdoll.joint_count = random.uintAtMost(u8, components.ragdoll_mod.max_parts);
                for (&ragdoll.joints) |*joint| joint.* = .{ .part = random.uintLessThan(u8, components.ragdoll_mod.max_parts), .turn = .{ self.wild(), self.wild(), self.within(-1, 1), self.wild() } };
                ragdoll.pushes = random.int(u8);
                ragdoll.pushed_part = random.uintLessThan(u8, components.ragdoll_mod.max_parts);
                ragdoll.push = self.wildly();
            },
            .turn_bone => {
                if (!self.world.hasComponent(model, components.PosedBones)) try self.world.setComponent(model, components.PosedBones, .{});
                const bones = self.world.getComponentMut(model, components.PosedBones).?;
                bones.set(self.oneOf(&.{ "LeftUpperArm", "Head", "Hips", "none" }), .{ .turn = .{ self.within(-90, 90), 0, self.within(-90, 90) } }, 0.2) catch {};
            },
            .lead_limb => {
                var limbs = components.LimbIk{};
                limbs.limb_count = 1;
                limbs.limbs[0].setName("hand");
                limbs.limbs[0].setBone(self.oneOf(&.{ "LeftHand", "RightFoot", "none" }));
                limbs.limbs[0].target = self.place();
                try self.world.setComponent(model, components.LimbIk, limbs);
            },
            .orphan => if (self.world.getParent(model) != null) self.world.clearParent(model) else if (hero != nobody) try self.world.setParent(model, hero),
            .lead => {
                if (random.boolean()) return self.world.removeComponent(model, components.ragdoll_mod.Led);
                try components.ragdoll_mod.heard(&self.world, model, self.within(0, 0.3));
            },
        }
    }

    /// Every bone is somewhere, and every body belongs to somebody.
    fn check(self: *Rough) !void {
        const table = &self.simulation.backend.three_d.skeletons;
        var bodies: usize = 0;
        var records = table.records.valueIterator();
        while (records.next()) |record| bodies += record.*.count;
        try expectEqual(bodies, table.body_count);
        try expect(table.records.count() <= count);
        for (self.models, self.heroes) |model, hero| {
            if (hero != nobody) try expect(isPlace(self.world.getComponent(hero, Transform).?.position));
            if (model == nobody) continue;
            try expect(isPlace(self.world.getComponent(model, Transform).?.position));
            const ragdoll = self.world.getComponent(model, Ragdoll) orelse continue;
            if (table.records.get(model) != null and ragdoll.state != .animated) try expect(isPlace(ragdoll.position) and isPlace(ragdoll.rotation));
            const mesh = body_sample.meshOf(&self.world, model) orelse continue;
            if (self.library.get(mesh) == null) continue;
            // Where its own place or size is past counting, so is all of it.
            const stands = world_matrices.worldOf(&self.world, model);
            const past = for (stands) |row| {
                if (!(math.length3(row)[0] < 1e7)) break true;
            } else false;
            if (past) continue;
            _ = self.scratch.reset(.retain_capacity);
            for (try fixture.drawnIn(self.scratch.allocator(), &self.world, &self.library, model)) |matrix| {
                for (matrix) |row| try expect(isPlace(row));
            }
        }
    }

    fn isPlace(lanes: [4]f32) bool {
        for (lanes) |lane| if (!std.math.isFinite(lane)) return false;
        return true;
    }

    fn tell(self: *const Rough, seed: u64) void {
        std.debug.print("\nseed {d}, step {d}, after:", .{ seed, self.step });
        for (self.done) |done| if (done.what) |what| std.debug.print(" {d} {s} {d};", .{ done.step, @tagName(what), done.to });
        std.debug.print("\n", .{});
    }
};

// Of 180 seeds, three that each found a fault: a place and a size no body can
// have, a turn that lost its length, a push on what the clips hold.
test "whatever a game does to them, in any order, no bone is lost and no body left, and they fall and rise as before" {
    for ([_]u64{ 5, 28, 100 }) |seed| {
        var rough: Rough = undefined;
        try rough.init(seed);
        defer rough.deinit();
        errdefer rough.tell(seed);
        for (0..rough_steps) |_| {
            if (rough.generator.random().uintLessThan(u8, 4) == 0) {
                try rough.disturb();
                while (rough.generator.random().float(f32) < again) try rough.disturb();
            }
            rough.tick();
            try rough.check();
        }

        // Each as it was made, on the simulation that went through all of it.
        for (Who.all, 0..) |who, which| {
            rough.kinds[which] = who;
            if (rough.heroes[which] != nobody) rough.takeOut(rough.heroes[which]);
            try rough.stand(which);
        }
        rough.world.destroyEntity(rough.crate);
        for (0..60) |_| rough.tick();
        const table = &rough.simulation.backend.three_d.skeletons;
        try expectEqual(@as(usize, 0), table.body_count);
        for (rough.models) |model| rough.world.getComponentMut(model, Ragdoll).?.fall();
        for (0..400) |_| rough.tick();
        for (rough.models, rough.kinds) |model, who| {
            errdefer std.debug.print("\n{s} after it lay\n", .{@tagName(who)});
            const ragdoll = rough.world.getComponentMut(model, Ragdoll).?;
            try expectEqual(components.RagdollState.limp, ragdoll.state);
            try expect(ragdoll.settled);
            try expect(ragdoll.position[1] > 0 and ragdoll.position[1] < 0.8);
            ragdoll.rise();
        }
        for (0..240) |_| rough.tick();
        for (rough.models) |model| try expectEqual(components.RagdollState.animated, rough.world.getComponent(model, Ragdoll).?.state);
        try rough.check();
        for (rough.models) |model| rough.takeOut(model);
        rough.tick();
        try expectEqual(@as(usize, 0), table.body_count);
        try expectEqual(@as(usize, 0), table.records.count());
    }
}
