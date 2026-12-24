//! Tests for `memory_report.zig`: what is named first, and in which words, on
//! numbers written by hand.
const std = @import("std");
const report = @import("memory_report.zig");
const advice_names = @import("advice_names_tests.zig");

const testing = std.testing;
const mb = 1024 * 1024;

const noise: report.Held = .{
    .kind = .textures,
    .name = "assets/noise.png",
    .room = .{ .card = 341 * mb },
    .about = .{ .texture = .{ .width = 8192, .height = 8192, .compress_off = true } },
};
const bark: report.Held = .{
    .kind = .textures,
    .name = "assets/bark.png",
    .room = .{ .card = 5 * mb },
    .about = .{ .texture = .{ .width = 2048, .height = 2048, .compressed = true } },
};
const knight_model: report.Held = .{
    .kind = .models,
    .name = "assets/knight.glb",
    .room = .{ .card = 3 * mb, .beside = 4 * mb },
    .about = .{ .model = .{ .triangles = 48_000 } },
};
const knight_pictures: report.Held = .{
    .kind = .textures,
    .name = "assets/knight.glb",
    .room = .{ .card = 42 * mb },
    .about = .{ .texture = .{ .width = 4096, .height = 4096, .pictures = 5, .compressed = true } },
};
const shadows: report.Held = .{
    .kind = .picture,
    .name = "the sun's shadows",
    .is_file = false,
    .room = .{ .card = 256 * mb },
};

fn trail(entries: u64) report.Held {
    return .{
        .kind = .scripts,
        .name = "scripts/player.lua",
        .room = .{ .beside = 100_000 + entries * 90 },
        .about = .{ .script = .{ .entity = 7, .who = "Player", .copies = 1, .table = "self.trail", .table_bytes = entries * 90, .entries = entries } },
    };
}

const Judged = struct {
    arena: std.heap.ArenaAllocator,
    found: report.Report,

    fn deinit(self: *Judged) void {
        self.arena.deinit();
    }

    fn expect(self: *Judged, verdict: []const u8, what: []const u8, next: []const u8) !void {
        try testing.expectEqualStrings(verdict, self.found.verdict);
        try testing.expectEqualStrings(what, if (self.found.culprit()) |first| first.what else "");
        try testing.expectEqualStrings(next, self.found.next());
    }
};

fn judged(facts: *const report.Facts) !Judged {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    const found = try report.judge(arena.allocator(), facts);
    return .{ .arena = arena, .found = found };
}

test "over its budget, a game hears which file has the most of it and what makes that smaller" {
    const held = [_]report.Held{ bark, shadows, noise, knight_model, knight_pictures };
    var said = try judged(&.{ .moments = &.{.{ .held = &held }}, .budget_bytes = 256 * mb });
    defer said.deinit();
    try testing.expect(said.found.over);
    try said.expect(
        "Too much memory: the game holds 395 MB, and the project's budget is 256 MB. With what the budget does not count it is 651 MB.",
        "The texture assets/noise.png takes 341 MB of the graphics card's memory: 8192 x 8192 pixels, not compressed.",
        "Set `compress` to true in assets/noise.png.import.json: where a material wears it, it then takes a quarter, 85 MB.",
    );
    // The shadow maps are larger than the rest, and nobody can put them right.
    for (said.found.findings) |finding| try testing.expect(finding.kind != .picture);
}

test "what grew at every look leads, however small it still is, and nobody claims that it should not have" {
    const moments = [_]report.Moment{
        .{ .seconds = 1, .held = &.{ noise, trail(60) } },
        .{ .seconds = 6, .held = &.{ noise, trail(6_000) } },
        .{ .seconds = 11, .held = &.{ noise, trail(12_000) } },
    };
    var said = try judged(&.{ .moments = &moments, .of_run = true, .longer = .{ .run = 2400 } });
    defer said.deinit();
    try testing.expect(said.found.grows);
    try said.expect(
        "It grew the whole time, by 1.0 MB in 10 seconds. It holds 342 MB: 341 MB on the graphics card and 1.1 MB of RAM.",
        "The script scripts/player.lua on Player keeps 1.1 MB, 1.0 MB more than 10 seconds earlier: 1.0 MB of it in `self.trail`, which has 12,000 entries.",
        "If `self.trail` should have stopped growing by now, take out of it what is not needed any more, in scripts/player.lua. " ++
            "To find out whether it stops, play longer: `zigame perf <dir> --memory --frames 2400` (`get_perf` with `memory` and `frames`).",
    );
    try testing.expectEqual(@as(?u32, 7), said.found.culprit().?.entity);
    try testing.expectEqual(@as(usize, 1), said.found.grew.len);
    try testing.expectEqual(@as(i64, 11_940 * 90), said.found.grew[0].grew);
}

test "what grows slower in the end is filling up, and is no more than told" {
    for ([_][3]u64{ .{ 100, 9_000, 14_000 }, .{ 0, 20_000, 34_000 } }) |entries| {
        const moments = [_]report.Moment{
            .{ .seconds = 1, .held = &.{trail(entries[0])} },
            .{ .seconds = 6, .held = &.{trail(entries[1])} },
            .{ .seconds = 11, .held = &.{trail(entries[2])} },
        };
        var said = try judged(&.{ .moments = &moments, .of_run = true });
        defer said.deinit();
        try testing.expect(!said.found.grows);
        try testing.expectEqualStrings("It holds", said.found.verdict[0..8]);
        try testing.expectEqual(@as(i64, @intCast((entries[2] - entries[0]) * 90)), said.found.grew[0].grew);
    }
    // By the clock: the looks at an open game are ever further apart.
    const later = [_]report.Moment{
        .{ .seconds = 0, .held = &.{trail(0)} },
        .{ .seconds = 60, .held = &.{trail(24_000)} },
        .{ .seconds = 80, .held = &.{trail(32_000)} },
        .{ .seconds = 100, .held = &.{trail(40_000)} },
    };
    var growing = try judged(&.{ .moments = &later, .longer = .look_again });
    defer growing.deinit();
    try testing.expectEqualStrings("It grew the whole time, by 3.4 MB in 2 minutes. It holds 3.5 MB.", growing.found.verdict);
}

test "what grew the whole time comes with a way to find out whether it stops" {
    const bullets = [_]report.Held{.{
        .kind = .entities,
        .name = "Bullet",
        .is_file = false,
        .room = .{ .beside = 6 * mb },
        .count = 8_000,
        .about = .{ .entities = .{ .entity = 3 } },
    }};
    const moments = [_]report.Moment{
        .{ .seconds = 0, .held = &.{.{ .kind = .entities, .name = "Bullet", .is_file = false, .room = .{ .beside = 2 * mb } }} },
        .{ .seconds = 5, .held = &.{.{ .kind = .entities, .name = "Bullet", .is_file = false, .room = .{ .beside = 4 * mb } }} },
        .{ .seconds = 10, .held = &bullets },
    };
    const begins = "If their number should have stopped growing by now, destroy Bullet when it is done with: give it a Lifetime, or call `zigame.world.destroy`.";
    for ([_]struct { report.Longer, []const u8 }{
        .{ .look_again, " To find out whether it stops, look again in a minute." },
        .{ .{ .run = 1200 }, " To find out whether it stops, play longer: `zigame perf <dir> --memory --frames 1200` (`get_perf` with `memory` and `frames`)." },
        .{ .recording, " A longer recording tells whether it stops." },
        .{ .none, "" },
    }) |case| {
        const longer, const ends = case;
        var said = try judged(&.{ .moments = &moments, .longer = longer });
        defer said.deinit();
        const next = try std.fmt.allocPrint(testing.allocator, "{s}{s}", .{ begins, ends });
        defer testing.allocator.free(next);
        try said.expect("It grew the whole time, by 4.0 MB in 10 seconds. It holds 6.0 MB.", "8,000 entities called Bullet take 6.0 MB, 4.0 MB more than 10 seconds earlier.", next);
    }
}

test "a picture is told to be smaller only for as far away as it was seen" {
    var cliffs = noise;
    cliffs.about.texture.compress_off = false;
    cliffs.about.texture.drawn_px = 90;
    for ([_]bool{ true, false }) |of_run| {
        var said = try judged(&.{ .moments = &.{.{ .held = &.{cliffs} }}, .of_run = of_run });
        defer said.deinit();
        try said.expect(
            "It holds 341 MB on the graphics card.",
            if (of_run)
                "The texture assets/noise.png takes 341 MB of the graphics card's memory: 8192 x 8192 pixels, not compressed, never more than 90 pixels tall in this run."
            else
                "The texture assets/noise.png takes 341 MB of the graphics card's memory: 8192 x 8192 pixels, not compressed, 90 pixels tall in the picture.",
            "Make assets/noise.png 128 pixels wide or tall at most, unless a player gets nearer to it: from this far it looks the same, and it takes 85 KB.",
        );
    }
}

test "a picture that is streamed is told by what is here of it, and by what keeps the rest away" {
    const words = @import("memory_report_words.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { why: report.Part.Why, what: []const u8, note: []const u8, next: []const u8 }{
        .{
            .why = .budget,
            .what = " The textures' budget keeps it small: the picture shows no more of it.",
            .note = ", kept small by the textures' budget",
            .next = "Lower `rendering.textures.budget_mb` in project.json: all textures together then take less, and what the picture shows stays sharp as long as it fits.",
        },
        .{
            .why = .blurred,
            .what = " It is blurred: the textures' budget has no room for what the picture shows of it.",
            .note = ", blurred: the textures' budget is full",
            .next = "Raise `rendering.textures.budget_mb` in project.json if the graphics card has the room, or make the textures of this scene smaller: half the width and height is a quarter of the memory.",
        },
        .{ .why = .coming, .what = " More of it is on its way.", .note = ", more on its way", .next = "Make assets/cliff.png smaller: half the width and height is a quarter of the memory." },
        .{ .why = .card, .what = " The graphics card takes no larger one.", .note = ", the largest this graphics card takes", .next = "Make assets/cliff.png smaller: half the width and height is a quarter of the memory." },
    }) |case| {
        errdefer std.debug.print("of one that is {t}\n", .{case.why});
        var cliff: report.Held = .{
            .kind = .textures,
            .name = "assets/cliff.png",
            .room = .{ .card = 8 * mb },
            .about = .{ .texture = .{ .width = 8192, .height = 4096, .compressed = true, .part = .{ .width = 4096, .height = 2048, .why = case.why } } },
        };
        const what = try std.fmt.allocPrint(arena, "The texture assets/cliff.png takes 8.0 MB of the graphics card's memory: 4096 x 2048 of its 8192 x 4096 pixels, compressed.{s}", .{case.what});
        try testing.expectEqualStrings(what, try words.what(arena, &cliff, null, false));
        try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "4096 x 2048 of its 8192 x 4096 pixels, compressed{s}", .{case.note}), try words.note(arena, &cliff));
        try testing.expectEqualStrings(case.next, try words.next(arena, &cliff, null, .none));
        try advice_names.expectKnown(case.next);

        cliff.about.texture.pictures = 3;
        const many = try std.fmt.allocPrint(arena, "The 3 pictures inside assets/cliff.png take 8.0 MB of the graphics card's memory: the largest is 4096 x 2048 of its 8192 x 4096 pixels, compressed.{s}", .{case.what});
        try testing.expectEqualStrings(many, try words.what(arena, &cliff, null, false));
        try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "3 pictures, the largest 4096 x 2048 of its 8192 x 4096 pixels, compressed{s}", .{case.note}), try words.note(arena, &cliff));
    }

    // What a smaller file would take is worked out from what is here.
    var far: report.Held = .{
        .kind = .textures,
        .name = "assets/far.png",
        .room = .{ .card = 8 * mb },
        .about = .{ .texture = .{ .width = 8192, .height = 8192, .compressed = true, .drawn_px = 700, .part = .{ .width = 2048, .height = 2048, .why = .coming } } },
    };
    try testing.expectEqualStrings("Make assets/far.png 1024 pixels wide or tall at most, unless a player gets nearer to it: from this far it looks the same, and it takes 2.0 MB.", try words.next(arena, &far, null, .none));
    // And one that nobody compressed says so first, whatever is here of it.
    far.about.texture.compressed = false;
    far.about.texture.compress_off = true;
    far.about.texture.part.?.why = .budget;
    try testing.expectEqualStrings("Set `compress` to true in assets/far.png.import.json: where a material wears it, it then takes a quarter, 2.0 MB.", try words.next(arena, &far, null, .none));
}

test "a picture whose levels come in look after look is not called growing" {
    var looks: [4]report.Held = undefined;
    var moments: [looks.len]report.Moment = undefined;
    for (&looks, &moments, 0..) |*held, *moment, index| {
        held.* = noise;
        held.room.card = @as(u64, 5 * mb) << @intCast(index * 2);
        moment.* = .{ .seconds = @floatFromInt(1 + index * 5), .held = held[0..1] };
    }
    var said = try judged(&.{ .moments = &moments, .of_run = true, .longer = .{ .run = 2400 } });
    defer said.deinit();
    try testing.expect(!said.found.grows);
    try testing.expectEqual(@as(?report.Growth, null), said.found.culprit().?.growth);
    // It is told all the same, with what it took before.
    try testing.expectEqual(@as(i64, 315 * mb), said.found.grew[0].grew);
}

test "what was loaded once and what comes and goes is not called growing" {
    const level = [_]report.Moment{
        .{ .seconds = 1, .held = &.{trail(9_000)} },
        .{ .seconds = 6, .held = &.{ trail(3_000), noise } },
        .{ .seconds = 11, .held = &.{ trail(9_000), noise } },
    };
    var said = try judged(&.{ .moments = &level, .of_run = true });
    defer said.deinit();
    try testing.expect(!said.found.grows);
    // It is told all the same: something is there that was not.
    try testing.expectEqualStrings("assets/noise.png", said.found.grew[0].name);
    try testing.expectEqual(@as(i64, 341 * mb), said.found.grew[0].grew);

    // Two moments cannot tell a load from a leak.
    var pair = try judged(&.{ .moments = &.{ .{ .seconds = 0, .held = &.{trail(0)} }, .{ .seconds = 1, .held = &.{trail(90_000)} } } });
    defer pair.deinit();
    try testing.expect(!pair.found.grows);
    try testing.expectEqual(@as(usize, 1), pair.found.grew.len);
}

test "what the next level loaded is not called growing, though every look has more of it" {
    const levels = [_]report.Moment{
        .{ .seconds = 1, .epoch = 1, .held = &.{trail(1_000)} },
        .{ .seconds = 6, .epoch = 2, .held = &.{trail(6_000)} },
        .{ .seconds = 11, .epoch = 3, .held = &.{trail(12_000)} },
    };
    var said = try judged(&.{ .moments = &levels });
    defer said.deinit();
    try testing.expect(!said.found.grows);
    try testing.expectEqual(@as(i64, 11_000 * 90), said.found.grew[0].grew);

    // The same within one level is, whatever the level before it had.
    const one_level = [_]report.Moment{
        .{ .seconds = 1, .epoch = 1, .held = &.{trail(20_000)} },
        .{ .seconds = 6, .epoch = 2, .held = &.{trail(1_000)} },
        .{ .seconds = 11, .epoch = 2, .held = &.{trail(6_000)} },
        .{ .seconds = 16, .epoch = 2, .held = &.{trail(12_000)} },
    };
    var growing = try judged(&.{ .moments = &one_level });
    defer growing.deinit();
    try testing.expect(growing.found.grows);
    try testing.expectEqual(@as(usize, 0), growing.found.grew.len);
}

test "what the engine keeps for itself is told, and never blamed" {
    const held = [_]report.Held{
        .{ .kind = .engine, .name = "the engine's own lists", .is_file = false, .room = .{ .beside = 90 * mb } },
        .{ .kind = .physics, .name = "bodies and their contacts", .is_file = false, .room = .{ .beside = 40 * mb } },
        .{ .kind = .models, .name = "the ground of Hills", .is_file = false, .room = .{ .card = 20 * mb }, .about = .{ .setting = "the `resolution` of its Terrain" } },
    };
    var said = try judged(&.{ .moments = &.{.{ .held = &held }} });
    defer said.deinit();
    try said.expect(
        "It holds 150 MB: 20 MB on the graphics card and 130 MB of RAM.",
        "The ground of Hills takes 20 MB of the graphics card's memory.",
        "Lower the `resolution` of its Terrain: it is made as large as that says.",
    );
    try testing.expectEqual(@as(usize, 1), said.found.findings.len);
    try testing.expectEqual(@as(usize, 3), said.found.others.len);
}

test "what a build does not count has a row that says so, and nobody is blamed for it" {
    const wall: report.Held = .{ .kind = .physics, .name = "assets/knight.glb", .room = .{ .beside = 2 * mb }, .about = .{ .shape = .{ .triangles = 48_000 } } };
    const bodies: report.Held = .{ .kind = .physics, .name = "bodies and their contacts", .is_file = false, .room = .{}, .about = .not_counted };
    for ([_][]const report.Held{ &.{ noise, bodies }, &.{ noise, wall, bodies } }) |held| {
        var said = try judged(&.{ .moments = &.{.{ .held = held }} });
        defer said.deinit();
        try testing.expectEqual(@as(usize, 1), said.found.findings.len);
        var text: std.Io.Writer.Allocating = .init(testing.allocator);
        defer text.deinit();
        try report.writeText(&text.writer, &said.found);
        // What is known of it and what is not make something nobody knows.
        for ([_][]const u8{
            "\n             -              ?  physics\n",
            "\n             ?  bodies and their contacts  this build does not count them\n",
        }) |line| {
            errdefer std.debug.print("{s}\n", .{text.written()});
            try testing.expect(std.mem.indexOf(u8, text.written(), line) != null);
        }
        var json: std.Io.Writer.Allocating = .init(testing.allocator);
        defer json.deinit();
        var out: std.json.Stringify = .{ .writer = &json.writer };
        try out.beginObject();
        try report.writeJson(&out, said.arena.allocator(), &said.found, .{});
        try out.endObject();
        try testing.expect(std.mem.indexOf(u8, json.written(), "{\"name\":\"bodies and their contacts\",\"counted\":false,\"note\":\"this build does not count them\"}") != null);
    }
}

test "without a graphics card the report says what is missing from it, and holds the budget to the game's own count" {
    var said = try judged(&.{ .moments = &.{.{ .held = &.{trail(100_000)} }}, .no_card = true, .budget_bytes = 16 * mb, .counted_bytes = 24 * mb });
    defer said.deinit();
    try testing.expectEqualStrings(
        "Too much memory: the game holds 24 MB, and the project's budget is 16 MB. What the graphics card holds is not in it: nothing can be drawn here.",
        said.found.verdict,
    );
}

test "a game that holds more than its budget counts is told how much of it that is" {
    var said = try judged(&.{ .moments = &.{.{ .held = &.{ bark, shadows } }}, .budget_bytes = 128 * mb, .counted_bytes = 40 * mb });
    defer said.deinit();
    try testing.expect(!said.found.over);
    try testing.expectEqualStrings("It holds 261 MB on the graphics card. The project's budget of 128 MB counts 40 MB of it.", said.found.verdict);
}

test "a script that keeps one long text is told so, and what is kept in many places is said to be" {
    const diary: report.Held = .{
        .kind = .scripts,
        .name = "scripts/diary.lua",
        .room = .{ .beside = 9 * mb },
        .about = .{ .script = .{ .entity = 7, .who = "Diary", .copies = 1, .table = "self.log", .table_bytes = 8 * mb, .is_text = true } },
    };
    const words = @import("memory_report_words.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("The script scripts/diary.lua on Diary keeps 9.0 MB: 8.0 MB of it in `self.log`, which is text.", try words.what(arena, &diary, null, false));
    try testing.expectEqualStrings("`self.log`: text", try words.note(arena, &diary));
    var crumbs = diary;
    crumbs.about = .{ .script = .{ .entity = 7, .who = "Diary", .copies = 1 } };
    try testing.expectEqualStrings("The script scripts/diary.lua on Diary keeps 9.0 MB, in many small tables and texts.", try words.what(arena, &crumbs, null, false));
}

test "what is many of something takes its bytes together" {
    const words = @import("memory_report_words.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_]struct { []const u8, []const u8 }{
        .{ "the chunks of Cave", "The chunks of Cave take 12 MB of the graphics card's memory." },
        .{ "the particles of Sparks", "The particles of Sparks take 12 MB of the graphics card's memory." },
        .{ "the water of Lakes", "The water of Lakes takes 12 MB of the graphics card's memory." },
    }) |case| {
        const held: report.Held = .{ .kind = .models, .name = case[0], .is_file = false, .room = .{ .card = 12 * mb }, .about = .{ .setting = "the `resolution` of it" } };
        try testing.expectEqualStrings(case[1], try words.what(arena_state.allocator(), &held, null, false));
    }
}

test "a small game is told that nothing has to be done" {
    const held = [_]report.Held{ trail(100), .{ .kind = .textures, .name = "assets/dot.png", .room = .{ .card = 1 * mb }, .about = .{ .texture = .{ .width = 512, .height = 512 } } } };
    var said = try judged(&.{ .moments = &.{.{ .held = &held }}, .budget_bytes = 64 * mb });
    defer said.deinit();
    try said.expect("It holds 1.1 MB: 1.0 MB on the graphics card and 106 KB of RAM, within the project's budget of 64 MB.", "", "Nothing has to be done.");
    var nothing = try judged(&.{ .moments = &.{} });
    defer nothing.deinit();
    try testing.expectEqualStrings("Nothing was measured yet.", nothing.found.verdict);
}

test "a file has one row, whatever is made of it, and what has no file has its own" {
    const wall: report.Held = .{ .kind = .physics, .name = "assets/knight.glb", .room = .{ .beside = 2 * mb }, .about = .{ .shape = .{ .triangles = 48_000 } } };
    const bullets: report.Held = .{ .kind = .entities, .name = "Bullet", .is_file = false, .count = 3_400, .room = .{ .beside = 1 * mb }, .about = .{ .entities = .{ .entity = 90 } } };
    const held = [_]report.Held{ knight_model, bark, bullets, shadows, wall, knight_pictures };
    var said = try judged(&.{ .moments = &.{.{ .held = &held }} });
    defer said.deinit();
    const files = said.found.files;
    try testing.expectEqual(@as(usize, 2), files.len);
    try testing.expectEqualStrings("assets/knight.glb", files[0].name);
    try testing.expectEqual(@as(u64, 45 * mb), files[0].room.card);
    try testing.expectEqual(@as(u64, 6 * mb), files[0].room.beside);
    try testing.expectEqualStrings("48,000 triangles, 48,000 triangles to bump into, 5 pictures, the largest 4096 x 4096 pixels, compressed", files[0].note);
    try testing.expectEqual(@as(usize, 2), said.found.others.len);
    try testing.expectEqualStrings("the sun's shadows", said.found.others[0].name);
    try testing.expectEqualStrings("Bullet x 3,400", said.found.others[1].name);

    var by_kind: std.EnumArray(report.Kind, u64) = .initFill(0);
    for (said.found.kinds) |row| by_kind.set(row.kind, row.room.total());
    try testing.expectEqual(@as(u64, 47 * mb), by_kind.get(.textures));
    try testing.expectEqual(@as(u64, 7 * mb), by_kind.get(.models));
    try testing.expectEqual(@as(u64, 2 * mb), by_kind.get(.physics));
}

test "the first line of the text is the answer, and the JSON holds the same" {
    const held = [_]report.Held{ noise, knight_model, knight_pictures, trail(100) };
    const moments = [_]report.Moment{ .{ .seconds = 0, .held = held[0..1] }, .{ .seconds = 4, .held = &held } };
    var said = try judged(&.{ .moments = &moments });
    defer said.deinit();
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try report.writeText(&text.writer, &said.found);
    try testing.expectEqualStrings(
        \\It holds 390 MB: 386 MB on the graphics card and 4.1 MB of RAM.
        \\The texture assets/noise.png takes 341 MB of the graphics card's memory: 8192 x 8192 pixels, not compressed.
        \\Next: Set `compress` to true in assets/noise.png.import.json: where a material wears it, it then takes a quarter, 85 MB.
        \\
        \\After that:
        \\  The 5 pictures inside assets/knight.glb take 42 MB of the graphics card's memory: the largest is 4096 x 4096 pixels, compressed.
        \\
        \\           GPU            RAM    grew in 4 s
        \\        383 MB              -         +42 MB  textures
        \\        3.0 MB         4.0 MB        +7.0 MB  models
        \\             -         106 KB        +106 KB  scripts
        \\
        \\What grew:
        \\        +49 MB  assets/knight.glb   48,000 triangles, 5 pictures, the largest 4096 x 4096 pixels, compressed
        \\       +106 KB  scripts/player.lua  `self.trail`: 100 entries
        \\
        \\By file:
        \\        341 MB  assets/noise.png    8192 x 8192 pixels, not compressed
        \\         49 MB  assets/knight.glb   48,000 triangles, 5 pictures, the largest 4096 x 4096 pixels, compressed
        \\        106 KB  scripts/player.lua  `self.trail`: 100 entries
        \\
    , text.written());

    var json: std.Io.Writer.Allocating = .init(testing.allocator);
    defer json.deinit();
    var out: std.json.Stringify = .{ .writer = &json.writer };
    try out.beginObject();
    try report.writeJson(&out, said.arena.allocator(), &said.found, .{ .rows = 2 });
    try out.endObject();
    const Parsed = struct {
        why: []const u8,
        next: []const u8,
        over_budget: bool,
        grew_at_every_look: bool,
        bytes: struct { gpu: u64, ram: u64, counted_by_budget: u64 },
        compared_over_seconds: f64,
        then: []const struct { what: []const u8, next: []const u8 },
        files: []const struct { name: []const u8, gpu: u64 = 0, ram: u64 = 0, grew: i64 = 0, note: []const u8 = "" },
        more_files: usize,
    };
    const parsed = try std.json.parseFromSlice(Parsed, testing.allocator, json.written(), .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const read = parsed.value;
    try testing.expect(std.mem.startsWith(u8, read.why, "It holds 390 MB: 386 MB on the graphics card and 4.1 MB of RAM. The texture assets/noise.png takes 341 MB"));
    try testing.expectEqualStrings(said.found.next(), read.next);
    try testing.expectEqual(@as(u64, 386 * mb), read.bytes.gpu);
    try testing.expectEqual(@as(usize, 2), read.files.len);
    try testing.expectEqual(@as(usize, 1), read.more_files);
    try testing.expectEqual(@as(i64, 49 * mb), read.files[1].grew);
    try testing.expectEqual(@as(usize, 1), read.then.len);
}
