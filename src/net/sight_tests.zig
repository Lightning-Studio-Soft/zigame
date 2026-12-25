//! Line of sight on a small yard: one player, one box 10 m in front of them,
//! and what may stand between the two.
const std = @import("std");
const math = @import("../math/vec.zig");
const ops_mod = @import("../ops/ops.zig");
const ragdoll_fixture = @import("../physics/ragdoll_fixture.zig");
const sight = @import("sight.zig");
const sync_project = @import("state_sync_test_project.zig");
const test_match = @import("test_match.zig");
const world_matrices = @import("../scene/world_matrices.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Entity = u32;
const Eyes = sight.Eyes;
const Session = ops_mod.Session;
const Sight = sight.Sight;

const Yard = struct {
    made: sync_project.Created,
    session: *Session,
    player: Entity,
    box: Entity,
    sight: Sight = .{},
    /// How long ahead the player is looked for.
    lead: f32 = 0.3,
    tick: u64 = 0,

    /// The player and the box stand at x = -3, the box at z = -10; `between` is
    /// what is 5 m off, a wall that ends at x = 0 by default.
    fn start(between: []const u8) !Yard {
        var made = try sync_project.createWith(.{
            .players = 1,
            .crates = 0,
            .dropper = false,
            .extra = &.{
                .{ .name = "Box", .json = "{\"Transform\":{\"position\":[-3,1,-10]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"RigidBody\":{\"motion\":\"kinematic\"},\"Collider\":{\"size\":[0.5,0.5,0.5]}}" },
                .{ .name = "Between", .json = between },
            },
        });
        errdefer made.deinit();
        const session = try Session.open(allocator, std.testing.io, made.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.ops().setPlayState(.playing);
        try session.ops().step(1);
        return .{ .made = made, .session = session, .player = session.findEntityByName("One").?, .box = session.findEntityByName("Box").? };
    }

    fn deinit(self: *Yard) void {
        self.sight.deinit(allocator);
        self.session.deinit();
        self.made.deinit();
    }

    fn space(self: *Yard) sight.Space {
        return .{ .world = &self.session.world, .physics = self.session.physics };
    }

    /// Put something somewhere along x, and let physics know.
    fn move(self: *Yard, entity: Entity, x: f32) !void {
        const at: [4]f32 = world_matrices.positionOf(&self.session.world, entity);
        test_match.place(self.session, entity, .{ x, at[1], at[2] });
        try self.session.ops().step(1);
        try std.testing.expectApproxEqAbs(x, world_matrices.positionOf(&self.session.world, entity)[0], 0.2);
    }

    /// Ask again every `ask_every` ticks, `ticks` long; the last answer.
    fn sees(self: *Yard, ticks: u64) !bool {
        const eyes = Eyes.of(self.space(), self.player, self.lead);
        const until = self.tick + ticks;
        while (true) : (self.tick += 1) {
            var rays: u32 = 1000;
            const answer = try self.ask(&eyes, self.tick, &rays);
            // Asked twice in a tick it says the same.
            try expectEqual(answer, try self.ask(&eyes, self.tick, &rays));
            if (self.tick >= until) return answer == .seen;
        }
    }

    fn ask(self: *Yard, eyes: *const Eyes, tick: u64, rays: *u32) !sight.Answer {
        return self.sight.askNow(allocator, self.space(), eyes, self.box, tick, rays);
    }
};

const wall = "{\"Transform\":{\"position\":[-3,1.5,-5]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"size\":[3,1.5,0.2]}}";

test "a thing behind a wall is not seen, one that comes out is, and it stays a moment when it goes back" {
    var yard = try Yard.start(wall);
    defer yard.deinit();
    try expect(!try yard.sees(30));
    // Past the wall's end: from the player at -3 the line to 6 is free.
    try yard.move(yard.box, 6);
    try expect(try yard.sees(sight.ask_every));
    try yard.move(yard.box, -3);
    try expect(try yard.sees(sight.linger - sight.ask_every));
    try expect(!try yard.sees(2 * sight.ask_every));
}

test "a window, a fence only bodies feel and an open door hide nothing, a shut door does" {
    const Case = struct { json: []const u8, hidden: bool };
    const cases = [_]Case{
        .{ .json = "{\"Transform\":{\"position\":[-3,1.5,-5]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Material\":{\"alpha\":0.3},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"size\":[3,1.5,0.2]}}", .hidden = false },
        .{ .json = "{\"Transform\":{\"position\":[-3,1.5,-5]},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"size\":[3,1.5,0.2]}}", .hidden = false },
        .{ .json = "{\"Transform\":{\"position\":[-3,1.5,-5]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"RigidBody\":{\"motion\":\"kinematic\"},\"Collider\":{\"size\":[3,1.5,0.2]}}", .hidden = true },
        // Things that are pushed about hide nothing: they are gone in a moment.
        .{ .json = "{\"Transform\":{\"position\":[-3,1.5,-5]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"RigidBody\":{\"motion\":\"dynamic\",\"gravity_scale\":0},\"Collider\":{\"size\":[3,1.5,0.2]}}", .hidden = false },
    };
    for (cases, 0..) |case, index| {
        var yard = try Yard.start(case.json);
        defer yard.deinit();
        const seen = try yard.sees(12);
        if (seen == case.hidden) {
            std.debug.print("case {d}: seen {}\n", .{ index, seen });
            return error.TestUnexpectedResult;
        }
        if (!case.hidden or index != 2) continue;
        // The door slides open.
        try yard.move(yard.session.findEntityByName("Between").?, 20);
        try expect(try yard.sees(sight.ask_every));
    }
}

test "a character that lies is looked for where its limbs are, not where it would stand" {
    const stage = try ragdoll_fixture.Stage.init(.climber);
    defer stage.deinit();
    const space = sight.Space{ .world = &stage.world, .physics = stage.simulation };
    stage.run(5);
    try expect(sight.Size.of(space, stage.hero).?.up > 0.85);
    stage.ragdoll().fall();
    stage.run(240);
    const lying = sight.Size.of(space, stage.hero).?;
    const foot = try stage.boneAt("LeftFoot");
    const head = try stage.boneAt("Head");
    try expect(lying.up < 0.5);
    try expect(lying.side > 0.4);
    for ([_]math.Vec{ foot, head }) |joint| {
        const away = @abs(joint - lying.middle);
        try expect(away[0] <= lying.side + 0.01 and away[2] <= lying.side + 0.01 and away[1] <= lying.up + 0.01);
    }
}

test "what is round the corner is there before the player is, the sooner the slower their connection" {
    var yard = try Yard.start(wall);
    defer yard.deinit();
    const player = yard.player;
    // Past the wall's end the box's side is seen from x = 2.7, its middle from
    // 3.3. Standing 2.8 m short of that:
    try yard.move(player, 0.5);
    yard.tick += 100;
    const still = try yard.sees(12);
    // Running, they will see it in a moment.
    try expect(yard.session.physics.?.setVelocity(player, math.vec3(8, 0, 0)));
    yard.tick += 100;
    const soon = try yard.sees(sight.ask_every);
    try expect(yard.session.physics.?.setVelocity(player, math.vec3(-8, 0, 0)));
    yard.tick += 100;
    const away = try yard.sees(sight.ask_every);
    // Standing a step from it, and it is a longer one when the answer takes long.
    try yard.move(player, 2.2);
    yard.tick += 100;
    const leaning = try yard.sees(sight.ask_every);
    try yard.move(player, 1.2);
    yard.tick += 100;
    const further = try yard.sees(sight.ask_every);
    yard.lead = sight.leadFor(300);
    yard.tick += 100;
    const slow = try yard.sees(sight.ask_every);
    std.debug.print("a player beside the corner is told of the box: standing 2.8 m from where it is seen {}, running there {}, away {}, standing 1.1 m from there {}, 2.1 m {}, and with a ping of 300 ms {}\n", .{ still, soon, away, leaning, further, slow });
    try expect(!still and soon and !away and leaning and !further and slow);
}

test "a host with nothing left to cast keeps the last answer, and one without physics hides nothing" {
    var yard = try Yard.start(wall);
    defer yard.deinit();
    const eyes = Eyes.of(yard.space(), yard.player, 0.3);
    var none: u32 = 0;
    // Nobody looked: not known. Seen once: seen for a moment.
    try expectEqual(.unasked, try yard.ask(&eyes, 0, &none));
    try yard.move(yard.box, 6);
    try expect(try yard.sees(2 * sight.ask_every));
    try expectEqual(.seen, try yard.ask(&eyes, yard.tick + 20, &none));
    try expectEqual(.unasked, try yard.ask(&eyes, yard.tick + 20 + sight.linger, &none));
    yard.sight.forget(yard.box);
    try expectEqual(.unasked, try yard.ask(&eyes, yard.tick + 20, &none));
    try expectEqual(@as(u32, 0), none);

    // A pair takes one ray while it is seen, and all of them while it is not.
    yard.sight.forget(yard.box);
    var rays: u32 = 1000;
    try expectEqual(.seen, try yard.ask(&eyes, yard.tick + 40, &rays));
    try expectEqual(@as(u32, 999), rays);
    try yard.move(yard.box, -3);
    yard.sight.forget(yard.box);
    rays = 1000;
    try expectEqual(.hidden, try yard.ask(&eyes, yard.tick + 80, &rays));
    try expect(rays >= 1000 - sight.max_rays and rays < 999);

    const physics = yard.session.physics;
    defer yard.session.physics = physics;
    yard.session.physics = null;
    try expectEqual(.seen, try yard.ask(&eyes, yard.tick + 120, &rays));
}
