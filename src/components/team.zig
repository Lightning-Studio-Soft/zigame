//! **Team** — whose side this is on: a team and a party, by name
//! (docs/NETWORKING.md → "Who is told").
//!
//! It counts for its entity and for everything under it, down to one with a
//! `Team` of its own. The two are words the game makes up: a team is a side of
//! the match (`red`), a party the few inside it who play together (`wolves`);
//! empty is none. `Replicated.audience` tells a thing to one of them only, and
//! a rule, a skill or an enemy asks the same question (`of`). Data only:
//! nothing ticks it.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;

pub const FieldDescriptor = component_meta.FieldDescriptor;

/// The longest name of a team or a party, in bytes.
pub const max_name_len: usize = 23;
/// Parents walked at most (a cycle in a stranger's scene ends here).
const max_depth: usize = 64;

pub const Team = struct {
    team: [max_name_len + 1]u8 = @splat(0),
    team_len: u8 = 0,
    party: [max_name_len + 1]u8 = @splat(0),
    party_len: u8 = 0,

    pub fn getTeam(self: *const Team) []const u8 {
        return self.team[0..self.team_len];
    }

    /// Cut at `max_name_len`.
    pub fn setTeam(self: *Team, name: []const u8) void {
        writeInto(&self.team, &self.team_len, name);
    }

    pub fn getParty(self: *const Team) []const u8 {
        return self.party[0..self.party_len];
    }

    /// Cut at `max_name_len`.
    pub fn setParty(self: *Team, name: []const u8) void {
        writeInto(&self.party, &self.party_len, name);
    }
};

fn writeInto(field: *[max_name_len + 1]u8, len: *u8, name: []const u8) void {
    const kept = name[0..@min(name.len, max_name_len)];
    field.* = @splat(0);
    @memcpy(field[0..kept.len], kept);
    len.* = @intCast(kept.len);
}

pub const fields = [_]FieldDescriptor{
    .{ .name = "team", .display_name = "Team", .field_type = .string, .len_field = "team_len", .tooltip = "Whose side this is on, by name (red), for it and everything under it. Empty is none." },
    .{ .name = "party", .display_name = "Party", .field_type = .string, .len_field = "party_len", .tooltip = "The few who play together, by name (wolves). Empty is none." },
};

pub const meta = component_meta.describe(Team, .{
    .name = "Team",
    .category = "General",
    .description = "Whose side this is on: a team and a party by name, for the entity and everything under it. Replicated's Audience tells a thing to one of them only.",
    .also = "faction friend enemy ally squad",
}, &fields);

/// The `Team` that counts for `entity`: its own, or the nearest one above it.
pub fn of(world: *const World, entity: Entity) ?*const Team {
    var current: ?Entity = entity;
    var depth: usize = 0;
    while (current) |at| : (depth += 1) {
        if (depth >= max_depth) return null;
        if (world.getComponent(at, Team)) |found| return found;
        current = world.getParent(at);
    }
    return null;
}

/// Whether the two are on one team (none is not one).
pub fn sameTeam(world: *const World, first: Entity, second: Entity) bool {
    const one = of(world, first) orelse return false;
    const other = of(world, second) orelse return false;
    return one.team_len > 0 and std.mem.eql(u8, one.getTeam(), other.getTeam());
}

/// Whether the two are in one party (none is not one).
pub fn sameParty(world: *const World, first: Entity, second: Entity) bool {
    const one = of(world, first) orelse return false;
    const other = of(world, second) orelse return false;
    return one.party_len > 0 and std.mem.eql(u8, one.getParty(), other.getParty());
}

test {
    _ = @import("team_tests.zig");
}
