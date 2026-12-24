const std = @import("std");
const team = @import("team.zig");
const World = @import("../ecs/world.zig").World;

const expect = std.testing.expect;
const Team = team.Team;

fn named(side: []const u8, party: []const u8) Team {
    var made = Team{};
    made.setTeam(side);
    made.setParty(party);
    return made;
}

test "a team counts for what is under it, down to one of its own, and none is no team" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const player = try world.createEntity();
    const hand = try world.createEntity();
    const banner = try world.createEntity();
    const rival = try world.createEntity();
    const crate = try world.createEntity();
    try world.setParent(hand, player);
    try world.setParent(banner, hand);
    try world.setComponent(player, Team, named("red", "wolves"));
    try world.setComponent(banner, Team, named("blue", ""));
    try world.setComponent(rival, Team, named("blue", "wolves"));
    try world.setComponent(crate, Team, named("", ""));

    try std.testing.expectEqualStrings("red", team.of(&world, hand).?.getTeam());
    try expect(team.sameTeam(&world, player, hand) and team.sameParty(&world, player, hand));
    try expect(!team.sameTeam(&world, player, rival) and team.sameParty(&world, player, rival));
    try expect(team.sameTeam(&world, banner, rival) and !team.sameParty(&world, banner, rival));
    // Two with no team are not on one.
    try expect(!team.sameTeam(&world, crate, crate) and !team.sameParty(&world, crate, crate));
    try expect(team.of(&world, try world.createEntity()) == null);
}

test "a name too long is cut, and a shorter one leaves nothing of the last" {
    var made = named("a name of a team that is far too long", "x");
    try std.testing.expectEqual(team.max_name_len, made.getTeam().len);
    made.setTeam("red");
    try std.testing.expectEqualStrings("red", made.getTeam());
    try expect(std.mem.allEqual(u8, made.team[3..], 0));
}
