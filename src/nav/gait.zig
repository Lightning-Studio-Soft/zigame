//! How a body walks: its size, what stops it and what it can do beside
//! walking (docs/NAVIGATION.md → "Sizes").
const std = @import("std");
const components = @import("../components/mod.zig");
const layers = @import("../physics/layers.zig");
const world_mod = @import("../ecs/world.zig");
const settings_mod = @import("settings.zig");
const link_mod = @import("link.zig");
const Rules = @import("rules.zig").Rules;

const NavAgent = components.NavAgent;

pub const Gait = struct {
    size: settings_mod.AgentSize,
    /// The collision layers that are ground or in the way, a bit each.
    mask: u16,
    /// A body that is no agent opens doors and climbs ladders, and does not leap.
    abilities: link_mod.Abilities = .{},
    /// From the middle of its `CharacterBody` down to its feet.
    feet: ?f32 = null,

    /// How `entity` walks: as its body and its `NavAgent` say, and as the
    /// level says for one that has neither.
    pub fn of(world: *const world_mod.World, matrix: *const layers.Matrix, rules: *const Rules, entity: world_mod.Entity) Gait {
        var gait: Gait = .{ .size = rules.size, .mask = rules.mask };
        const agent = world.getComponent(entity, NavAgent);
        if (world.getComponent(entity, components.CharacterBody)) |body| {
            gait.size = .{ .radius = body.radius, .height = heightOf(body), .step = body.step_height, .max_slope_deg = body.max_slope_deg };
            gait.mask &= matrix.mask[matrix.indexOrDefault(body.getLayer())];
            gait.feet = @min(@max(body.height, 0), 1e4) * 0.5;
        } else if (agent != null) {
            gait.size.radius = 0.4;
            gait.size.height = 1.8;
        }
        if (agent) |own| gait.told(own);
        gait.size = gait.size.clean();
        return gait;
    }

    /// How far under somebody's origin their feet are, as their components say.
    pub fn feetUnder(world: *const world_mod.World, entity: world_mod.Entity) f32 {
        if (world.getComponent(entity, components.CharacterBody)) |body| return body.height * 0.5;
        const agent = world.getComponent(entity, NavAgent) orelse return 0;
        return agent.overGround() orelse 0;
    }

    /// How tall a body is now: crouched as soon as it is told to be, and until
    /// it has room to stand up again.
    pub fn heightOf(body: *const components.CharacterBody) f32 {
        return @min(body.askedHeight(), body.capsuleHeight());
    }

    fn told(self: *Gait, agent: *const NavAgent) void {
        if (agent.radius > 0) self.size.radius = agent.radius;
        if (agent.height > 0) self.size.height = agent.height;
        self.abilities = .{
            .jump_far = @max(agent.jump_far, 0),
            .jump_up = @max(agent.jump_up, 0),
            .drop = @max(agent.drop, 0),
        };
        if (!agent.ladders) self.abilities.uses &= ~(@as(u8, 1) << @backingInt(link_mod.Kind.ladder));
        if (!agent.doors) self.abilities.uses &= ~(@as(u8, 1) << @backingInt(link_mod.Kind.door));
    }

    /// How far off the edges of the ground its mesh is looked over for ways.
    pub fn leaps(self: *const Gait, rules: *const Rules) settings_mod.Leaps {
        if (!rules.links) return .{};
        return .{ .far = self.abilities.jump_far, .up = self.abilities.jump_up, .drop = self.abilities.drop };
    }
};
