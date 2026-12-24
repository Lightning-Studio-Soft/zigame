//! `.replay` files: the round trip, the header, and what a hand-written one may
//! leave out.
const std = @import("std");
const replay = @import("replay.zig");
const HostInput = @import("../runtime/input_map.zig").HostInput;

test "a recording round-trips through its own text form" {
    var recording = try replay.Replay.init(std.testing.allocator, .{
        .project = "Platformer",
        .project_hash = 0xdead_beef_1234_5678,
        .scene = "scenes/main.json",
        .seed = 7,
        .step = 1.0 / 60.0,
        .engine = "0.1.0",
        .viewport = .{ 800, 600 },
        .screens = blk: {
            var screens: [replay.max_initial_screens][]const u8 = @splat("");
            screens[0] = "title";
            screens[1] = "hud";
            break :blk screens;
        },
    });
    defer recording.deinit();
    try recording.addInput(0, .{ .kind = .action, .name = "right", .phase = .press, .frames = 30 });
    try recording.addInput(30, .{ .kind = .action, .name = "jump", .phase = .press, .frames = 1 });
    try recording.addInput(45, .{ .kind = .mouse_move, .x = 120, .y = 64 });
    try recording.addDigest(120, 0x0123_4567_89ab_cdef);

    const text = try recording.toOwnedText(std.testing.allocator);
    defer std.testing.allocator.free(text);

    var parsed = try replay.parse(std.testing.allocator, text);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("Platformer", parsed.header.project);
    try std.testing.expectEqualStrings("scenes/main.json", parsed.header.scene);
    try std.testing.expectEqual(@as(u64, 0xdead_beef_1234_5678), parsed.header.project_hash);
    try std.testing.expectEqual(@as(u64, 7), parsed.header.seed);
    try std.testing.expectEqual([2]u32{ 800, 600 }, parsed.header.viewport);
    try std.testing.expectEqualStrings("title", parsed.header.screens[0]);
    try std.testing.expectEqualStrings("hud", parsed.header.screens[1]);
    try std.testing.expectEqual(@as(usize, 4), parsed.entries.items.len);
    try std.testing.expectEqual(@as(u64, 120), parsed.lastFrame());

    const first = parsed.entries.items[0];
    try std.testing.expect(first.has_input);
    try std.testing.expectEqualStrings("right", first.name());
    try std.testing.expectEqual(@as(u32, 30), first.frames);
    try std.testing.expectEqual(replay.Entry.fromRequest(0, first.request()).kind, first.kind);

    const mouse = parsed.entries.items[2];
    try std.testing.expectApproxEqAbs(@as(f32, 120), mouse.x, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 64), mouse.y, 1e-6);

    const digest_row = parsed.entries.items[3];
    try std.testing.expect(!digest_row.has_input);
    try std.testing.expectEqual(@as(u64, 0x0123_4567_89ab_cdef), digest_row.digest.?);
}

test "a recording that starts with nine screens up says all nine" {
    var screens: [replay.max_initial_screens][]const u8 = @splat("");
    const names = [_][]const u8{ "hud", "chat", "map", "bag", "armour", "skills", "party", "quests", "pause" };
    for (names, 0..) |name, index| screens[index] = name;
    var recording = try replay.Replay.init(std.testing.allocator, .{ .project = "Windows", .screens = screens });
    defer recording.deinit();
    const text = try recording.toOwnedText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    var parsed = try replay.parse(std.testing.allocator, text);
    defer parsed.deinit();
    for (names, 0..) |name, index| try std.testing.expectEqualStrings(name, parsed.header.screens[index]);
    try std.testing.expectEqualStrings("", parsed.header.screens[names.len]);
}

test "a header with more screens than can be up is refused" {
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try text.writer.writeAll("{\"zigame_replay\":1,\"screens\":[");
    for (0..replay.max_initial_screens + 1) |index| {
        if (index != 0) try text.writer.writeAll(",");
        try text.writer.print("\"s{d}\"", .{index});
    }
    try text.writer.writeAll("]}");
    try std.testing.expectError(error.Malformed, replay.parse(std.testing.allocator, text.written()));
}

test "replay viewport metadata rejects malformed dimensions and screen names" {
    const bad = [_][]const u8{
        \\{"zigame_replay":1,"viewport":[0,600]}
        ,
        \\{"zigame_replay":1,"viewport":[800.5,600]}
        ,
        \\{"zigame_replay":1,"viewport":[4294967296,600]}
        ,
        \\{"zigame_replay":1,"viewport":[800]}
        ,
        \\{"zigame_replay":1,"screens":[1]}
        ,
        \\{"zigame_replay":1}
        \\{"frame":1,"viewport":[800,-1]}
        ,
    };
    for (bad) |text| try std.testing.expectError(error.Malformed, replay.parse(std.testing.allocator, text));
}

test "a turn of the wheel is one frame's, and the same turn again is written again" {
    var recording = try replay.Replay.init(std.testing.allocator, .{});
    defer recording.deinit();
    var previous: HostInput = .{};
    for ([_]f32{ 0, 2, 2, 0, -1, 0 }, 0..) |notches, index| {
        var current: HostInput = .{};
        current.setAxis("MouseWheel", notches);
        // A stick held over is one row, however long: only the wheel is let go.
        current.setAxis("righty", 0.5);
        try recording.recordHostInput(10 * index, 1, &previous, &current);
    }
    var turns: [16]struct { u64, f32 } = undefined;
    var count: usize = 0;
    for (recording.entries.items) |*entry| {
        if (!std.mem.eql(u8, entry.name(), "MouseWheel")) continue;
        turns[count] = .{ entry.frame, entry.value };
        count += 1;
    }
    try std.testing.expectEqualDeep(&[_]struct { u64, f32 }{ .{ 10, 2 }, .{ 11, 0 }, .{ 20, 2 }, .{ 21, 0 }, .{ 40, -1 }, .{ 41, 0 } }, turns[0..count]);
    try std.testing.expectEqual(count + 1, recording.entries.items.len);
}

test "rows are found by the frame they belong to" {
    var recording = try replay.Replay.init(std.testing.allocator, .{});
    defer recording.deinit();
    try recording.addInput(5, .{ .kind = .key, .name = "A" });
    try recording.addInput(5, .{ .kind = .key, .name = "B" });
    try recording.addInput(9, .{ .kind = .key, .name = "C" });

    var rows: [8]replay.Entry = undefined;
    const at_five = recording.entriesAt(5, &rows);
    try std.testing.expectEqual(@as(usize, 2), at_five.len);
    try std.testing.expectEqualStrings("A", at_five[0].name());
    try std.testing.expectEqualStrings("B", at_five[1].name());
    try std.testing.expectEqual(@as(usize, 0), recording.entriesAt(6, &rows).len);
}

test "a hand-written replay may be annotated and leave fields out" {
    const text =
        \\// the bug: the player falls through the floor after a long slide
        \\{"zigame_replay":1,"scene":"scenes/main.json","seed":1}
        \\
        \\{"frame":0,"kind":"action","name":"right","phase":"hold"}
        \\{"frame":240,"digest":"00000000000000ff"}
    ;
    var parsed = try replay.parse(std.testing.allocator, text);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.entries.items.len);
    try std.testing.expectEqualStrings("", parsed.header.project);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0 / 60.0), parsed.header.step, 1e-9);
    try std.testing.expectEqual(@as(u64, 0xff), parsed.entries.items[1].digest.?);
}

test "a file that is not a replay is refused, and so is a newer version" {
    try std.testing.expectError(error.NotAReplay, replay.parse(std.testing.allocator, ""));
    try std.testing.expectError(error.NotAReplay, replay.parse(std.testing.allocator, "{\"hello\":1}\n"));
    try std.testing.expectError(error.UnsupportedVersion, replay.parse(std.testing.allocator, "{\"zigame_replay\":99}\n"));
    try std.testing.expectError(error.Malformed, replay.parse(std.testing.allocator, "{\"zigame_replay\":1}\nnot json\n"));
    try std.testing.expectError(error.Malformed, replay.parse(std.testing.allocator, "{\"zigame_replay\":1}\n{\"frame\":1,\"kind\":\"telepathy\"}\n"));
}

test "a header or a row that nests without end is refused, listed and played alike" {
    // What the header says of the players is written out again, and writing
    // walks down every level (`util/json_depth.zig`): a crash in a file
    // somebody was sent, already when it was only listed.
    const allocator = std.testing.allocator;
    for ([_]usize{ 70, 300, 100_000 }) |levels| {
        for ([_][2][]const u8{
            .{ "{\"zigame_replay\":1,\"scene\":\"scenes/main.json\",\"player_settings\":", "}\n" },
            .{ "{\"zigame_replay\":1,\"scene\":\"scenes/main.json\",\"player_settings\":{\"players\":[{\"options\":", "}]}}\n" },
            .{ "{\"zigame_replay\":1,\"something\":", "}\n" },
        }) |around| {
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(allocator);
            try text.appendSlice(allocator, around[0]);
            try text.appendNTimes(allocator, '[', levels);
            try text.appendNTimes(allocator, ']', levels);
            try text.appendSlice(allocator, around[1]);
            try std.testing.expectError(error.Malformed, replay.parseHeader(allocator, text.items));
            try std.testing.expectError(error.Malformed, replay.parse(allocator, text.items));
        }
        // A row of one: it is no row, and nothing walks it.
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(allocator);
        try text.appendSlice(allocator, "{\"zigame_replay\":1}\n{\"frame\":1,\"kind\":");
        try text.appendNTimes(allocator, '[', levels);
        try text.appendNTimes(allocator, ']', levels);
        try text.appendSlice(allocator, "}\n");
        try std.testing.expectError(error.Malformed, replay.parse(allocator, text.items));
    }
    // What the engine writes there nests four deep.
    var recording = try replay.parse(allocator, "{\"zigame_replay\":1,\"player_settings\":{\"zigame_player_settings\":1,\"players\":[{\"controls\":{\"jump\":{\"keyboard\":[\"K\"]}}}]}}\n");
    defer recording.deinit();
    try std.testing.expect(recording.header.player_settings.len != 0);
}

test "an over-long name is cut to what a row can hold" {
    var recording = try replay.Replay.init(std.testing.allocator, .{});
    defer recording.deinit();
    const long: [80]u8 = @splat('k');
    try recording.addInput(0, .{ .kind = .key, .name = &long });
    try std.testing.expectEqual(replay.max_name_len, recording.entries.items[0].name().len);
}

test "the project hash reads a file larger than one chunk, and notices a change" {
    // The bug this guards: `hashFile` used to hand the reader its own buffer as
    // the read destination. The aliased `@memcpy` inside `readSliceShort`
    // survives on Windows and traps on Linux, and the only test that existed
    // hashed MISSING files — so the read loop never ran once. Anything here has
    // to be bigger than `hashFile`'s chunk so the loop runs many times.
    const io = @import("../util/blocking_io.zig").io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = path_buffer[0..len];

    const big = try std.testing.allocator.alloc(u8, 40_000);
    defer std.testing.allocator.free(big);
    for (big, 0..) |*byte, index| byte.* = @truncate(index);
    try tmp.dir.writeFile(io, .{ .sub_path = "project.json", .data = big });
    try tmp.dir.createDirPath(io, "scenes");
    try tmp.dir.writeFile(io, .{ .sub_path = "scenes/main.json", .data = "{}" });

    const first = replay.hashProject(io, root, "scenes/main.json");
    // Stable: the same bytes hash the same way twice.
    try std.testing.expectEqual(first, replay.hashProject(io, root, "scenes/main.json"));

    // And every byte counts, including ones far past the first chunk.
    big[39_999] = big[39_999] +% 1;
    try tmp.dir.writeFile(io, .{ .sub_path = "project.json", .data = big });
    try std.testing.expect(replay.hashProject(io, root, "scenes/main.json") != first);

    // A scene that is not there hashes differently from one that is.
    try std.testing.expect(replay.hashProject(io, root, "scenes/gone.json") != replay.hashProject(io, root, "scenes/main.json"));
}

test "the project hash notices a changed project and survives a missing one" {
    const io = @import("../util/blocking_io.zig").io();
    // A directory with no project.json hashes to the empty-input hash rather
    // than failing: a replay of a deleted scene still loads and reports a
    // mismatch, which is more useful than refusing to open it.
    const missing = replay.hashProject(io, "no-such-directory-here", "scenes/main.json");
    const missing_again = replay.hashProject(io, "no-such-other-directory", "scenes/other.json");
    try std.testing.expectEqual(missing, missing_again);
}

test "every number in a replay row is checked: huge frames saturate, a pointer past f32 is refused" {
    // `"frames": 1e300` went through `@intFromFloat` into an i64 and panicked
    // (found by the fuzz harness, docs/TESTING.md -> "Fuzzing").
    const allocator = std.testing.allocator;
    const header = "{\"zigame_replay\":1,\"scene\":\"scenes/main.json\"}\n";
    var held = try replay.parse(allocator, header ++ "{\"frame\":1e300,\"kind\":\"key\",\"name\":\"Space\",\"phase\":\"press\",\"frames\":1e300}\n");
    defer held.deinit();
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), held.entries.items[0].frames);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(i64)), held.entries.items[0].frame);
    var long = try replay.parse(allocator, header ++ "{\"frame\":2,\"kind\":\"key\",\"name\":\"A\",\"phase\":\"press\",\"frames\":5000000000}\n");
    defer long.deinit();
    try std.testing.expectEqual(@as(u32, std.math.maxInt(u32)), long.entries.items[0].frames);
    // A pointer position no f32 holds would be written back as `inf`.
    try std.testing.expectError(error.Malformed, replay.parse(allocator, header ++ "{\"frame\":0,\"kind\":\"mouse_move\",\"x\":1e300,\"y\":0}\n"));
}

test "a header the engine wrote reads back as written, however large its step" {
    // std.json writes the float 2^63 as `9223372036854775808`-style digits and
    // reads those back as a `number_string`, which the header ignored — so the
    // step came back as 1/60 (found by the fuzz harness's round trip).
    const allocator = std.testing.allocator;
    var recording = try replay.parse(allocator, "{\"zigame_replay\":1,\"step\":9223372036854775807}\n");
    defer recording.deinit();
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    var again = try replay.parse(allocator, text);
    defer again.deinit();
    try std.testing.expectEqual(recording.header.step, again.header.step);
    try std.testing.expectEqual(@as(f64, 9.223372036854775807e18), again.header.step);
}

test "a row for another player carries it, and a player-1 row writes exactly what it always did" {
    var recording = try replay.Replay.init(std.testing.allocator, .{ .project = "Two", .scene = "scenes/main.json" });
    defer recording.deinit();
    try recording.addInput(3, .{ .kind = .action, .name = "right", .phase = .hold });
    try recording.addInput(3, .{ .kind = .action, .name = "right", .phase = .hold, .player = 2 });
    try recording.addInput(9, .{ .kind = .gamepad_axis, .name = "leftx", .phase = .hold, .value = 0.5, .player = 4 });

    const text = try recording.toOwnedText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    // Player 1 is the default and is not written, so a one-player recording is
    // byte for byte the file it was before players existed.
    var lines = std.mem.splitScalar(u8, text, '\n');
    _ = lines.next();
    try std.testing.expectEqualStrings("{\"frame\":3,\"kind\":\"action\",\"name\":\"right\",\"phase\":\"hold\"}", lines.next().?);
    try std.testing.expectEqualStrings("{\"frame\":3,\"player\":2,\"kind\":\"action\",\"name\":\"right\",\"phase\":\"hold\"}", lines.next().?);

    var parsed = try replay.parse(std.testing.allocator, text);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u8, 1), parsed.entries.items[0].player);
    try std.testing.expectEqual(@as(u8, 2), parsed.entries.items[1].player);
    try std.testing.expectEqual(@as(u8, 4), parsed.entries.items[2].player);
    try std.testing.expectEqual(@as(u8, 4), parsed.entries.items[2].request().player);

    // A file from before players existed reads as player 1; a player the
    // engine has no slot for is refused rather than folded onto someone.
    var old = try replay.parse(std.testing.allocator,
        \\{"zigame_replay":1}
        \\{"frame":1,"kind":"action","name":"jump","phase":"press","frames":1}
    );
    defer old.deinit();
    try std.testing.expectEqual(@as(u8, 1), old.entries.items[0].player);
    try std.testing.expectError(error.Malformed, replay.parse(std.testing.allocator,
        \\{"zigame_replay":1}
        \\{"frame":1,"player":17,"kind":"action","name":"jump","phase":"press"}
    ));
    try std.testing.expectError(error.Malformed, replay.parse(std.testing.allocator,
        \\{"zigame_replay":1}
        \\{"frame":1,"player":0,"kind":"action","name":"jump","phase":"press"}
    ));
}

test "a recording says where the player's windows were, and one of a game that has none says nothing" {
    var plain = try replay.Replay.init(std.testing.allocator, .{ .project = "Windows" });
    defer plain.deinit();
    const before = try plain.toOwnedText(std.testing.allocator);
    defer std.testing.allocator.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "windows") == null);

    var recording = try replay.Replay.init(std.testing.allocator, .{ .project = "Windows" });
    defer recording.deinit();
    try std.testing.expect(recording.header.windows.put("bag", "Bag", .{ .offset = .{ 300, 100 } }));
    const text = try recording.toOwnedText(std.testing.allocator);
    defer std.testing.allocator.free(text);
    var again = try replay.parse(std.testing.allocator, text);
    defer again.deinit();
    try std.testing.expectEqual([2]f32{ 300, 100 }, again.header.windows.get("bag", "Bag").?.offset);
    // What was written of a header with them reads back the same.
    const twice = try again.toOwnedText(std.testing.allocator);
    defer std.testing.allocator.free(twice);
    try std.testing.expectEqualStrings(text, twice);
}

test "a recording says what of the player's window was covered, and that a phone was turned; one of a whole window says nothing" {
    const allocator = std.testing.allocator;
    var plain = try replay.Replay.init(allocator, .{ .project = "Notch" });
    defer plain.deinit();
    try plain.recordEdges(0, .{});
    try plain.recordEdges(40, .{});
    const before = try plain.toOwnedText(allocator);
    defer allocator.free(before);
    try std.testing.expect(std.mem.indexOf(u8, before, "edges") == null);

    var recording = try replay.Replay.init(allocator, .{ .project = "Notch" });
    defer recording.deinit();
    try recording.recordEdges(0, .{ .left = 47, .bottom = 21 });
    try recording.recordEdges(1, .{ .left = 47, .bottom = 21 });
    try recording.recordEdges(90, .{ .right = 47, .bottom = 21 });
    try recording.recordEdges(91, .{ .right = 47, .bottom = 21 });
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"edges\":[47,0,0,21]") != null);
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, text, "\n"), "{\"frame\":90,\"edges\":[0,0,47,21]}"));

    var again = try replay.parse(allocator, text);
    defer again.deinit();
    try std.testing.expectEqual(@as(f32, 47), again.header.edges.left);
    try std.testing.expectEqual(@as(usize, 1), again.entries.items.len);
    try std.testing.expectEqual(@as(f32, 47), again.entries.items[0].edges.?.right);
    const twice = try again.toOwnedText(allocator);
    defer allocator.free(twice);
    try std.testing.expectEqualStrings(text, twice);

    for ([_][]const u8{ "[1,2,3]", "[1,2,3,-1]", "\"left\"", "[1,2,3,1e40]" }) |wrong| {
        const line = try std.fmt.allocPrint(allocator, "{{\"zigame_replay\":1,\"edges\":{s}}}\n", .{wrong});
        defer allocator.free(line);
        try std.testing.expectError(error.Malformed, replay.parse(allocator, line));
    }
}

test "a recording says which language the game spoke, and nothing where it was the game's own" {
    const allocator = std.testing.allocator;
    var recording = try replay.Replay.init(allocator, .{ .project = "Languages" });
    defer recording.deinit();
    const own = try recording.toOwnedText(allocator);
    defer allocator.free(own);
    try std.testing.expect(std.mem.indexOf(u8, own, "language") == null);
    recording.header.language = .of("pt-BR");
    const text = try recording.toOwnedText(allocator);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"language\":\"pt-BR\"") != null);

    var again = try replay.parse(allocator, text);
    defer again.deinit();
    try std.testing.expectEqualStrings("pt-BR", again.header.language.?.get());
    const twice = try again.toOwnedText(allocator);
    defer allocator.free(twice);
    try std.testing.expectEqualStrings(text, twice);
    // A tag becomes a file's name.
    for ([_][]const u8{ "../../etc", "", "a language", "de/../fr" }) |wrong| {
        const line = try std.fmt.allocPrint(allocator, "{{\"zigame_replay\":1,\"language\":\"{s}\"}}\n", .{wrong});
        defer allocator.free(line);
        try std.testing.expectError(error.Malformed, replay.parse(allocator, line));
    }
}
