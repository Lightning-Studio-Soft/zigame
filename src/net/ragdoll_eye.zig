//! **What a machine of a match draws of a character**, tick by tick, for the
//! tests of falls over the network (docs/NETWORKING.md → "Characters that
//! fall"): where every joint of its body is, how far the fastest went, whether
//! any of them jumped, and when it fell, rose and stood.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const body_sample = @import("../animation/body_sample.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const body_plan = @import("../physics/body_plan.zig");
const ragdoll_fixture = @import("../physics/ragdoll_fixture.zig");
const Session = @import("../ops/ops.zig").Session;

const Vec = math.Vec;
const State = components.ragdoll_mod.State;
const max_parts = body_plan.max_parts;

/// Where a character's joints are drawn: the place each part starts at.
pub const Joints = struct {
    at: [max_parts]Vec = @splat(math.vec3_zero),
    count: usize = 0,

    pub fn of(scratch: std.mem.Allocator, session: *Session, model: u32) !Joints {
        const mesh = body_sample.meshOf(&session.world, model) orelse return error.NoModel;
        const body = session.animation_library.body(mesh, "") orelse return error.NoBody;
        const matrices = try ragdoll_fixture.drawnIn(scratch, &session.world, &session.animation_library, model);
        var out = Joints{ .count = body.plan.count };
        for (body.plan.list(), 0..) |*part, index| out.at[index] = limb_ik.positionOf(matrices[part.bone]);
        return out;
    }

    /// How far the joint that is farthest from its place in `other` is from it.
    pub fn from(self: *const Joints, other: *const Joints) f32 {
        var most: f32 = 0;
        for (self.at[0..self.count], other.at[0..self.count]) |here, there| most = @max(most, math.length3(here - there)[0]);
        return most;
    }
};

/// What one machine draws of one character.
pub const Look = struct {
    last: ?Joints = null,
    state: State = .animated,
    going: ragdoll_fixture.Going = .{},
    /// The joint that jumped the farthest.
    jumper: [32]u8 = @splat(' '),
    /// Where it lay before it got up.
    lay: ?Joints = null,
    fell_at: u64 = 0,
    rose_at: u64 = 0,
    stood_at: u64 = 0,
    falls: u32 = 0,

    /// The model of name `name` as `session` draws it after `tick`.
    pub fn at(self: *Look, scratch: std.mem.Allocator, tick: u64, session: *Session, name: []const u8) !void {
        const model = session.findEntityByName(name) orelse return error.NoSuchCharacter;
        const ragdoll = session.world.getComponent(model, components.Ragdoll) orelse return error.NoRagdoll;
        const joints = try Joints.of(scratch, session, model);
        const jumped = self.going.jump;
        self.going.step(tick, joints.at[0..joints.count]);
        if (self.going.jump > jumped) {
            const mesh = body_sample.meshOf(&session.world, model).?;
            self.jumper = @splat(' ');
            const joint = ragdoll_fixture.jointNamed(&session.animation_library, mesh, self.going.jumper);
            const kept = @min(joint.len, self.jumper.len);
            @memcpy(self.jumper[0..kept], joint[0..kept]);
        }
        if (ragdoll.state != self.state) {
            switch (ragdoll.state) {
                .limp => {
                    self.falls += 1;
                    self.fell_at = tick;
                },
                .getting_up => {
                    self.rose_at = tick;
                    self.lay = self.last;
                },
                .animated => self.stood_at = tick,
            }
            self.state = ragdoll.state;
        }
        self.last = joints;
    }

    /// The name of the joint that jumped the farthest.
    pub fn jumperName(self: *const Look) []const u8 {
        return std.mem.trimEnd(u8, &self.jumper, " ");
    }
};
