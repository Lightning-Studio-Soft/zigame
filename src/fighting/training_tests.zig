const std = @import("std");
const frame_data = @import("frame_data.zig");
const motion = @import("motion.zig");
const match_mod = @import("match.zig");
const training = @import("training.zig");

const rei_json = @embedFile("fixtures/rei.moves.json");

fn parseRei(arena: std.mem.Allocator) !frame_data.Moveset {
    var diagnostic: frame_data.Diagnostic = .{};
    return frame_data.parse(arena, rei_json, &diagnostic);
}

test "every move's measured frame data matches what its file says" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rei = try parseRei(arena_state.allocator());
    for (rei.moves, 0..) |move, index| {
        const measured = training.measure(&rei, @intCast(index));
        errdefer std.debug.print("{s}: measured {any}, file startup {d} active {d} recovery {d} total {d}\n", .{ move.name, measured, move.startup(), move.active(), move.recovery(), move.total });
        try std.testing.expectEqual(move.startup(), measured.startup);
        try std.testing.expectEqual(move.active(), measured.active);
        if (!move.from.airborne or move.from.standing) {
            try std.testing.expectEqual(move.recovery(), measured.recovery);
            try std.testing.expectEqual(move.total, measured.total);
        }
    }
}

test "the frame-advantage readout agrees with the file's advantage" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rei = try parseRei(arena_state.allocator());
    const sets = [2]*const frame_data.Moveset{ &rei, &rei };
    const cases = [_]struct { name: []const u8, letter: u8, blocked: bool }{
        .{ .name = "5L", .letter = 'L', .blocked = false },
        .{ .name = "5L", .letter = 'L', .blocked = true },
        .{ .name = "5M", .letter = 'M', .blocked = false },
        .{ .name = "5M", .letter = 'M', .blocked = true },
        .{ .name = "5H", .letter = 'H', .blocked = true },
    };
    for (cases) |case| {
        const move = rei.moves[rei.find(case.name).?];
        // Stand so the first active frame is the one that connects.
        var reach: frame_data.Unit = 0;
        for (move.boxes) |timed| {
            if (timed.kind == .hit) reach = timed.box.x + timed.box.width;
        }
        var fight = match_mod.Match.start(sets, .{ .start_distance = reach - 2500 + 200 });
        var readout: training.Advantage = .{};
        const block: match_mod.Input = if (case.blocked) .{ .stick = .{ .right = true } } else .{};
        for (0..2) |_| {
            fight.step(sets, .{ .{}, block });
            readout.observe(&fight);
        }
        fight.step(sets, .{ .{ .buttons = rei.buttonBit(case.letter).? }, block });
        readout.observe(&fight);
        for (0..120) |_| {
            fight.step(sets, .{ .{}, block });
            readout.observe(&fight);
        }
        errdefer std.debug.print("{s} blocked={}: readout {?d}, file {d}\n", .{ case.name, case.blocked, readout.last, move.advantage(case.blocked) });
        try std.testing.expectEqual(@as(?i32, move.advantage(case.blocked)), readout.last);
    }
}

test "the dummy blocks everything, low against a low" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rei = try parseRei(arena_state.allocator());
    const sets = [2]*const frame_data.Moveset{ &rei, &rei };
    var dummy: training.Dummy = .{ .mode = .block_all };
    const attacks = [_]match_mod.Input{
        .{ .buttons = rei.buttonBit('M').? },
        .{ .stick = .{ .down = true }, .buttons = rei.buttonBit('L').? },
    };
    for (attacks) |attack| {
        var fight = match_mod.Match.start(sets, .{ .start_distance = 7_000 });
        var blocked = false;
        var hit = false;
        for (0..40) |frame| {
            const first: match_mod.Input = if (frame == 2) attack else .{ .stick = attack.stick };
            const second = dummy.input(&fight, sets, 1, .{});
            fight.step(sets, .{ first, second });
            for (fight.frameEvents()) |event| {
                blocked = blocked or event.kind == .block;
                hit = hit or event.kind == .hit;
            }
        }
        try std.testing.expect(blocked);
        try std.testing.expect(!hit);
    }
}

test "a recording plays back the same from the other side" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rei = try parseRei(arena_state.allocator());
    const sets = [2]*const frame_data.Moveset{ &rei, &rei };
    var dummy: training.Dummy = .{};
    dummy.startRecording();
    var fight = match_mod.Match.start(sets, .{ .start_distance = 20_000 });
    // Recorded as the right-hand fighter (facing left): walk forward = hold left.
    for (0..10) |_| {
        const input = dummy.input(&fight, sets, 1, .{ .stick = .{ .left = true } });
        fight.step(sets, .{ .{}, input });
    }
    try std.testing.expectEqual(@as(u16, 10), dummy.length);
    for (dummy.directions[0..dummy.length]) |dir| try std.testing.expectEqual(@as(motion.Direction, 6), dir);
    // Played back as the left-hand fighter it still walks forward: right.
    dummy.startPlayback();
    var other = match_mod.Match.start(sets, .{ .start_distance = 20_000 });
    const played = dummy.input(&other, sets, 0, .{});
    try std.testing.expect(played.stick.right and !played.stick.left);
}

test "a command's inputs perform it" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rei = try parseRei(arena_state.allocator());
    var buffer: [64]match_mod.Input = undefined;
    for (rei.moves) |move| {
        const inputs = training.commandInputs(move.command, &buffer);
        var input_buffer: motion.Buffer = .{};
        input_buffer.push(5, 0);
        var held: motion.Buttons = 0;
        for (inputs) |input| {
            held = input.buttons;
            input_buffer.push(motion.direction(input.stick, .right), held);
        }
        errdefer std.debug.print("{s}\n", .{move.name});
        try std.testing.expect(motion.matches(&input_buffer, move.command));
    }
}

test "a move the fighter can never start is measured as nothing, never forever (the read-only fighter_frames hung)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var rei = try parseRei(arena_state.allocator());
    const moves = try arena_state.allocator().dupe(frame_data.Move, rei.moves);
    // More meter than the fighter can ever hold: the move never starts.
    moves[0].meter_cost = std.math.maxInt(u16);
    rei.moves = moves;
    const measured = training.measure(&rei, 0);
    try std.testing.expectEqual(@as(u16, 0), measured.startup);
    try std.testing.expectEqual(@as(u16, 0), measured.total);
}
