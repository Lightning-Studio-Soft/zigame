const std = @import("std");
const frame_data = @import("frame_data.zig");
const motion = @import("motion.zig");

const rei_json = @embedFile("fixtures/rei.moves.json");

fn parseRei(arena: std.mem.Allocator) !frame_data.Moveset {
    var diagnostic: frame_data.Diagnostic = .{};
    return frame_data.parse(arena, rei_json, &diagnostic) catch |err| {
        std.debug.print("{s}: {s}\n", .{ diagnostic.pathText(), diagnostic.messageText() });
        return err;
    };
}

fn expectRefusal(text: []const u8, path: []const u8, message_part: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diagnostic: frame_data.Diagnostic = .{};
    try std.testing.expectError(error.InvalidMoveset, frame_data.parse(arena_state.allocator(), text, &diagnostic));
    std.testing.expectEqualStrings(path, diagnostic.pathText()) catch |err| {
        std.debug.print("message: {s}\n", .{diagnostic.messageText()});
        return err;
    };
    if (std.mem.indexOf(u8, diagnostic.messageText(), message_part) == null) {
        std.debug.print("message: {s}\n", .{diagnostic.messageText()});
        return error.TestUnexpectedResult;
    }
}

test "the sample fighter parses with distances in tenths of a millimetre" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rei = try parseRei(arena_state.allocator());
    try std.testing.expectEqualStrings("Rei", rei.name);
    try std.testing.expectEqual(@as(i32, 1000), rei.health);
    try std.testing.expectEqual(@as(frame_data.Unit, 350), rei.walk_forward);
    try std.testing.expectEqual(@as(frame_data.Unit, 45), rei.gravity);
    try std.testing.expectEqual(@as(frame_data.Unit, -2500), rei.standing.hurt[0].x);
    try std.testing.expectEqual(@as(frame_data.Unit, 17000), rei.standing.hurt[0].height);
    try std.testing.expectEqual(@as(usize, 11), rei.moves.len);
}

test "startup, active, recovery and advantage come from the boxes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rei = try parseRei(arena_state.allocator());
    const jab = rei.moves[rei.find("5L").?];
    try std.testing.expectEqual(@as(u16, 5), jab.startup());
    try std.testing.expectEqual(@as(u16, 3), jab.active());
    try std.testing.expectEqual(@as(u16, 9), jab.recovery());
    try std.testing.expectEqual(@as(i32, 3), jab.advantage(false));
    try std.testing.expectEqual(@as(i32, -1), jab.advantage(true));

    const super = rei.moves[rei.find("Afterimage").?];
    try std.testing.expectEqual(@as(u16, 5), super.startup());
    try std.testing.expectEqual(@as(u16, 14), super.active());
    try std.testing.expectEqual(@as(u16, 42), super.recovery());
    try std.testing.expect(super.invincibleOn(1));
    try std.testing.expect(super.invincibleOn(6));
    try std.testing.expect(!super.invincibleOn(7));
}

test "commands are tried supers first, then specials, throws, command normals, normals" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rei = try parseRei(arena_state.allocator());
    var previous_rank: u8 = 0;
    for (rei.order) |index| {
        const rank: u8 = switch (rei.moves[index].level) {
            .super => 0,
            .special => 1,
            .throw => 2,
            .command_normal => 3,
            .normal => 4,
        };
        try std.testing.expect(rank >= previous_rank);
        previous_rank = rank;
    }
    try std.testing.expectEqualStrings("Afterimage", rei.moves[rei.order[0]].name);
}

test "a cancel into a level names every move of that level" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rei = try parseRei(arena_state.allocator());
    const jab = rei.moves[rei.find("5L").?];
    const into = jab.cancels[0].into;
    const bit = struct {
        fn of(set: frame_data.Moveset, name: []const u8) u64 {
            return @as(u64, 1) << @intCast(set.find(name).?);
        }
    }.of;
    try std.testing.expect(into & bit(rei, "Dash Strike") != 0);
    try std.testing.expect(into & bit(rei, "Rising Blade") != 0);
    try std.testing.expect(into & bit(rei, "Afterimage") != 0);
    try std.testing.expect(into & bit(rei, "5L") != 0);
    try std.testing.expect(into & bit(rei, "5H") == 0);
    try std.testing.expect(jab.cancels[0].on.hit and jab.cancels[0].on.block and !jab.cancels[0].on.whiff);
}

test "commands use the moveset's button letters" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rei = try parseRei(arena_state.allocator());
    const throw = rei.moves[rei.find("throw").?];
    try std.testing.expectEqual(@as(motion.Buttons, 0b0011), throw.command.buttons);
    try std.testing.expect(throw.command.all_buttons);
    const super = rei.moves[rei.find("Afterimage").?];
    try std.testing.expectEqual(@as(motion.Buttons, 0b1000), super.command.buttons);
    try std.testing.expectEqual(@as(usize, 3), super.command.steps.len);
}

test "a bad moveset names the place and the reason" {
    try expectRefusal("[1]", "", "expected an object");
    try expectRefusal("{\"moves\": [{\"name\": \"a\", \"command\": \"L\"}]}", "moves[0]", "frames");
    try expectRefusal("{\"moves\": [{\"name\": \"a\", \"frames\": 10, \"command\": \"236X\"}]}", "moves[0].command", "not a command");
    try expectRefusal("{\"moves\": [{\"name\": \"a\", \"frames\": 10, \"command\": \"L\", \"boxes\": [{\"frames\": [4, 12], \"kind\": \"hit\", \"box\": [0, 0, 1, 1]}]}]}", "moves[0].boxes[0]", "past the move's 10 frames");
    try expectRefusal("{\"moves\": [{\"name\": \"a\", \"frames\": 10, \"command\": \"L\", \"boxes\": [{\"frames\": [1, 2], \"kind\": \"hit\", \"box\": [0, 0, 0, 1]}]}]}", "moves[0].boxes[0]", "positive width");
    try expectRefusal("{\"moves\": [{\"name\": \"a\", \"frames\": 10, \"command\": \"L\", \"boxes\": [{\"frames\": [1, 2], \"kind\": \"slap\", \"box\": [0, 0, 1, 1]}]}]}", "moves[0].boxes[0]", "slap");
    try expectRefusal("{\"moves\": [{\"name\": \"a\", \"frames\": 10, \"command\": \"L\", \"cancels\": [{\"frames\": [1, 2], \"into\": [\"b\"]}]}]}", "moves[0].cancels[0].into", "no move or level named \"b\"");
    try expectRefusal("{\"moves\": [{\"name\": \"a\", \"frames\": 10, \"command\": \"L\"}, {\"name\": \"a\", \"frames\": 5, \"command\": \"M\"}]}", "moves[1]", "a second move named");
    try expectRefusal("{\"buttons\": \"LLM\"}", "buttons", "listed twice");
    try expectRefusal("{\"moves\": [{\"name\": \"t\", \"level\": \"throw\", \"frames\": 10, \"command\": \"LM\", \"boxes\": [{\"frames\": [1, 2], \"kind\": \"hit\", \"box\": [0, 0, 1, 1]}]}]}", "moves[0]", "throw");
    try expectRefusal("{\"moves\": [{\"name\": \"a\", \"frames\": 10, \"command\": \"L\", \"level\": \"ultra\"}]}", "moves[0].level", "ultra");
    try expectRefusal("{\"walk_forward\": 1e300}", "walk_forward", "out of range");
    try expectRefusal("not json", "", "not JSON");
}

test "combo scaling keeps full damage, then falls to its floor" {
    const scaling: frame_data.Scaling = .{ .full_hits = 2, .step = 10, .minimum = 30 };
    try std.testing.expectEqual(@as(u16, 100), scaling.percent(1));
    try std.testing.expectEqual(@as(u16, 100), scaling.percent(2));
    try std.testing.expectEqual(@as(u16, 90), scaling.percent(3));
    try std.testing.expectEqual(@as(u16, 40), scaling.percent(8));
    try std.testing.expectEqual(@as(u16, 30), scaling.percent(9));
    try std.testing.expectEqual(@as(u16, 30), scaling.percent(50));
}

fn reiWith(arena: std.mem.Allocator, needle: []const u8, replacement: []const u8) ![]u8 {
    const changed = try std.mem.replaceOwned(u8, arena, rei_json, needle, replacement);
    if (std.mem.eql(u8, changed, rei_json)) return error.FixtureNeedleMissing;
    return changed;
}

test "a moveset whose numbers would overflow the match is refused at the door" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectRefusal(try reiWith(arena, "\"health\": 1000", "\"health\": -2147483648"), "", "health is 1 to");
    try expectRefusal(try reiWith(arena, "\"meter_max\": 1000", "\"meter_max\": 2147483647"), "", "meter_max is 0 to");
    try expectRefusal(try reiWith(arena, "\"gravity\": 0.0045", "\"gravity\": -0.0045"), "", "gravity pulls down");
    // 150 km: inside the old ±200 km, which `walk_forward * 3` overflowed.
    try expectRefusal(try reiWith(arena, "\"gravity\": 0.0045", "\"gravity\": 150000"), "gravity", "");
    try expectRefusal(try reiWith(arena, "\"from\": [\"standing\"], \"frames\": 16", "\"from\": [], \"frames\": 16"), "moves[0].from", "at least one");
}

test "adversarial-b3: frame_data.parse refuses oversized moveset files at the door and negative FightStage half_width never panics" {
    const oversized = try std.testing.allocator.alloc(u8, 512 * 1024 + 64);
    defer std.testing.allocator.free(oversized);
    @memset(oversized, ' ');
    oversized[0] = '{';
    oversized[oversized.len - 1] = '}';
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var diag: frame_data.Diagnostic = .{};
    try std.testing.expectError(error.InvalidMoveset, frame_data.parse(arena_state.allocator(), oversized, &diag));

    // A negative FightStage half_width is clamped safely by the fighting system.
    const components = @import("../components/mod.zig");
    const system_mod = @import("system.zig");
    const World = @import("../ecs/world.zig").World;
    const rei_path = "assets/fighters/rei.moves.json";

    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const fighter_a = try world.createNamedEntity("A");
    const fighter_b = try world.createNamedEntity("B");
    try world.setComponent(fighter_a, components.Transform, .{});
    try world.setComponent(fighter_b, components.Transform, .{});
    var comp_a = components.Fighter{ .player = 1 };
    comp_a.setMoveset(rei_path);
    var comp_b = components.Fighter{ .player = 2 };
    comp_b.setMoveset(rei_path);
    try world.setComponent(fighter_a, components.Fighter, comp_a);
    try world.setComponent(fighter_b, components.Fighter, comp_b);
    const stage_entity = try world.createNamedEntity("Stage");
    try world.setComponent(stage_entity, components.FightStage, .{
        .fighter_a = fighter_a,
        .fighter_b = fighter_b,
        .half_width = -50,
        .max_distance = -10,
        .start_distance = -5,
    });
    var library = system_mod.Library.init(std.testing.allocator);
    defer library.deinit();
    try library.put(rei_path, rei_json, &diag);
    system_mod.tick(&world, &library, system_mod.InputSource.none, null, 1.0 / 60.0);
    try std.testing.expect(world.getComponent(stage_entity, components.FightStage).?.ready);
}
