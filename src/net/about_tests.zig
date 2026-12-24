//! Tests for `about.zig`: what two copies of a game tell each other, and the
//! words each side makes of it.
const std = @import("std");
const about_mod = @import("about.zig");
const manifest_mod = @import("../project/manifest.zig");

const About = about_mod.About;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn copy(engine: []const u8, version: []const u8, name: []const u8) About {
    return .{ .engine = .of(engine), .version = .of(version), .name = .of(name) };
}

test "what a copy says of itself reads back the same, and a longer text is cut" {
    var out: [about_mod.max_len]u8 = undefined;
    const said = copy("1.1.0", "2.3.4", "Night Race");
    const back = About.read(said.write(&out)) orelse return error.Unread;
    try expectEqualStrings("1.1.0", back.engine.get());
    try expectEqualStrings("2.3.4", back.version.get());
    try expectEqualStrings("Night Race", back.name.get());
    // A refusal leaves the name out.
    const nameless = About.read(said.nameless().write(&out)) orelse return error.Unread;
    try expectEqualStrings("2.3.4", nameless.version.get());
    try expectEqualStrings("", nameless.name.get());
    // A name past the room is cut, and what follows it is not touched.
    const long: [200]u8 = @splat('n');
    const cut = About.read(copy("1.1.0", "", &long).write(&out)) orelse return error.Unread;
    try expectEqual(@as(usize, about_mod.max_text), cut.name.get().len);
    // A side that says nothing sends nothing.
    try expectEqual(@as(usize, 0), (About{}).write(&out).len);
}

test "a manifest says this zigame, the game's own version and its name" {
    const said: About = .of(&.{ .name = "Night Race", .version = "2.3.4" });
    try expectEqualStrings(manifest_mod.engine_version, said.engine.get());
    try expectEqualStrings("2.3.4", said.version.get());
    try expectEqualStrings("Night Race", said.name.get());
    const unversioned: About = .of(&.{ .name = "Night Race" });
    try expectEqualStrings("", unversioned.version.get());
}

test "a stranger's bytes: cut short, too long or no version, nothing of them is believed or shown" {
    var out: [about_mod.max_len]u8 = undefined;
    const whole = copy("1.1.0", "2.3.4", "Night Race").write(&out);
    // Every shorter part is no part at all.
    for (0..whole.len) |length| try expect(About.read(whole[0..length]) == null);
    // What a later zigame adds after it is left alone.
    var longer: [about_mod.max_len + 3]u8 = undefined;
    @memcpy(longer[0..whole.len], whole);
    @memcpy(longer[whole.len..][0..3], "new");
    try expectEqualStrings("Night Race", (About.read(longer[0 .. whole.len + 3]) orelse return error.Unread).name.get());
    try expect(About.read(&.{ 255, 'a', 'b' }) == null);
    try expect(About.read(&.{ about_mod.max_text + 1, 'a' }) == null);
    try expect(About.read(&.{ 0, 0, 0 }) == null);
    // An engine that is no version is none of this; a game's version that is
    // not one is a game without a version.
    for ([_][]const u8{ "1.1\x1b[2J", "99.free-games.example.com", "v1.1.0", "1..1", "1.1.0-" }) |engine| {
        try expect(About.read(copy(engine, "", "").write(&out)) == null);
    }
    for ([_][]const u8{ "two {s} %n", "99.get-the-update-at-free-game.example.com", "example.com", "1.2-", "1.2.0+a..b" }) |version| {
        const odd = About.read(copy("1.1.0", version, "x").write(&out)) orelse return error.Unread;
        try expectEqualStrings("", odd.version.get());
    }
}

test "of a stranger's version its numbers are shown, never the words that stand after them" {
    const mine = copy("1.1.0", "1.2.0", "x");
    const words = "get-the-update-at-free-game.example.com";
    var buffer: [about_mod.max_words]u8 = undefined;
    for ([_]About{
        copy("1.1.0", "99.0.0-" ++ words, "x"),
        copy("1.1.0", "99.0.0+" ++ words, "x"),
        copy("99.0.0-" ++ words, "", "x"),
        copy("99.0.0+" ++ words, "", "x"),
        copy("1.0.0", "1.0.0-" ++ words, "y"),
    }) |said| {
        var out: [about_mod.max_len]u8 = undefined;
        const theirs = About.read(said.write(&out)) orelse return error.Unread;
        for ([_]bool{ false, true }) |other_game| for ([_]*const fn (*[about_mod.max_words]u8, *const About, about_mod.Other) []const u8{ about_mod.joinerWords, about_mod.hostWords }) |words_of| {
            const shown = words_of(&buffer, &mine, .{ .about = &theirs, .other_game = other_game });
            try expect(std.mem.indexOf(u8, shown, "example") == null);
            try expect(std.mem.indexOf(u8, shown, "9.0.0") != null or std.mem.indexOf(u8, shown, "(1.0.0") != null);
        };
    }
    // What stands there says that it is a pre-release, in this side's words:
    // the numbers alone can be the ones this side has.
    try expectEqualStrings(
        "the host has an older version of the game (1.2.0 pre-release; this is 1.2.0): ask them to update it",
        about_mod.joinerWords(&buffer, &mine, .{ .about = &copy("1.1.0", "1.2.0-rc.1", "x") }),
    );
    try expectEqualStrings(
        "update the game: a player with a newer version (made with zigame 1.2.0 pre-release; this one with 1.1.0) could not join",
        about_mod.hostWords(&buffer, &mine, .{ .about = &copy("1.2.0-rc.1", "", "x") }),
    );
}

test "a version of its own that no other side would believe is left out here too, so both compare the same" {
    // The last one is a version until it is cut where the room ends.
    const cut = "1.0.0-" ++ @as([about_mod.max_text - "1.0.0-.".len]u8, @splat('a')) ++ ".b";
    for ([_][]const u8{ "v2", "2.0 beta", cut }) |version| {
        const said: About = .of(&.{ .name = "Night Race", .version = version });
        try expectEqualStrings("", said.version.get());
    }
}

test "the game's own version tells which copy is older, then the zigame it runs on" {
    const mine = copy("1.1.0", "1.2.0", "x");
    // The game's version decides, whatever the zigame.
    try expect(about_mod.compare(&mine, &copy("1.0.0", "1.3.0", "x")) == .mine_older);
    try expect(about_mod.compare(&mine, &copy("1.2.0", "1.1.9", "x")) == .theirs_older);
    // The same game version on another zigame, and a game without a version.
    try expect(about_mod.compare(&mine, &copy("1.0.0", "1.2.0", "x")) == .theirs_older);
    try expect(about_mod.compare(&mine, &copy("1.2.0", "1.2", "x")) == .mine_older);
    try expect(about_mod.compare(&mine, &copy("1.2.0", "", "x")) == .mine_older);
    try expect(about_mod.compare(&mine, &copy("1.1.0", "1.2.0", "y")) == .same);
    // A release candidate is older than its release.
    try expect(about_mod.compare(&copy("1.1.0-rc.2", "", "x"), &copy("1.1.0", "", "x")) == .mine_older);
}

const Words = struct { mine: About, other: about_mod.Other, joiner: []const u8, host: []const u8 };

test "each side reads which copy is the older one, and the older one reads: update the game" {
    const newer = copy("1.1.0", "1.2.0", "x");
    const older = copy("1.0.0", "1.1.0", "x");
    const older_engine = copy("1.0.0", "1.2.0", "x");
    const cases = [_]Words{
        .{
            .mine = older,
            .other = .{ .about = &newer },
            .joiner = "update the game: the host has a newer version (1.2.0; this is 1.1.0)",
            .host = "update the game: a player with a newer version (1.2.0; this is 1.1.0) could not join",
        },
        .{
            .mine = newer,
            .other = .{ .about = &older },
            .joiner = "the host has an older version of the game (1.1.0; this is 1.2.0): ask them to update it",
            .host = "a player with an older version of the game (1.1.0; this is 1.2.0) could not join: ask them to update it",
        },
        .{
            .mine = older_engine,
            .other = .{ .about = &newer },
            .joiner = "update the game: the host has a newer version (made with zigame 1.1.0; this one with 1.0.0)",
            .host = "update the game: a player with a newer version (made with zigame 1.1.0; this one with 1.0.0) could not join",
        },
        .{
            .mine = newer,
            .other = .{ .about = &newer },
            .joiner = "the host's copy of the game is not the same as this one: update the game on both sides",
            .host = "a player whose copy of the game is not the same as this one could not join: update the game on both sides",
        },
        // A zigame that says nothing of itself is one from before this.
        .{
            .mine = newer,
            .other = .{ .about = null },
            .joiner = "the host has an older version of the game: ask them to update it",
            .host = "a player with an older version of the game could not join: ask them to update it",
        },
        .{
            .mine = newer,
            .other = .{ .about = null, .newer = true },
            .joiner = "update the game: the host has a newer version",
            .host = "update the game: a player with a newer version could not join",
        },
        // Another name is another game, or a copy somebody named differently.
        .{
            .mine = older,
            .other = .{ .about = &newer, .other_game = true },
            .joiner = "the host plays another game, or a newer version of this one (1.2.0; this is 1.1.0)",
            .host = "a player of another game, or of a newer version of this one (1.2.0; this is 1.1.0), could not join",
        },
        .{
            .mine = newer,
            .other = .{ .about = &older, .other_game = true },
            .joiner = "the host plays another game, or an older version of this one (1.1.0; this is 1.2.0)",
            .host = "a player of another game, or of an older version of this one (1.1.0; this is 1.2.0), could not join",
        },
        .{
            .mine = newer,
            .other = .{ .about = &newer, .other_game = true },
            .joiner = "the host plays another game",
            .host = "a player of another game could not join",
        },
    };
    var buffer: [about_mod.max_words]u8 = undefined;
    for (cases) |case| {
        try expectEqualStrings(case.joiner, about_mod.joinerWords(&buffer, &case.mine, case.other));
        try expectEqualStrings(case.host, about_mod.hostWords(&buffer, &case.mine, case.other));
    }
}

test "the longest versions still leave a whole sentence" {
    // Numbers up to the end but for the shortest pre-release.
    const more: [(about_mod.max_text - "1.0-a".len) / 2][2]u8 = @splat(".9".*);
    const older = "1.0" ++ @as([more.len * 2]u8, @bitCast(more)) ++ "-a";
    const newer = "2.0" ++ @as([more.len * 2]u8, @bitCast(more)) ++ "-a";
    try expect(older.len >= about_mod.max_text - 1);
    var buffer: [about_mod.max_words]u8 = undefined;
    const pairs = [_][2]About{
        .{ copy("1.1.0", older, "x"), copy("1.1.0", newer, "y") },
        .{ copy(older, "", "x"), copy(newer, "", "y") },
    };
    for (pairs) |pair| for ([_]bool{ false, true }) |other_game| {
        for ([_][2]*const About{ .{ &pair[0], &pair[1] }, .{ &pair[1], &pair[0] } }, [_][2][]const u8{ .{ older, newer }, .{ newer, older } }) |sides, texts| {
            const other: about_mod.Other = .{ .about = sides[1], .other_game = other_game };
            for ([_]*const fn (*[about_mod.max_words]u8, *const About, about_mod.Other) []const u8{ about_mod.joinerWords, about_mod.hostWords }) |words_of| {
                const words = words_of(&buffer, sides[0], other);
                // This side's own in full, the other's numbers.
                try expect(std.mem.indexOf(u8, words, texts[0]) != null);
                try expect(std.mem.indexOf(u8, words, texts[1][0 .. texts[1].len - "-a".len]) != null);
            }
        }
    };
}

test "two that play together on two zigames are told apart, and the same one is not" {
    const mine = copy("1.1.0", "", "x");
    const versions = about_mod.enginesDiffer(&mine, &copy("1.1.1", "", "x")) orelse return error.SameEngine;
    try std.testing.expectFmt("1.1.1", "{f}", .{versions.theirs});
    try expectEqualStrings("1.1.0", versions.mine);
    try expect(about_mod.enginesDiffer(&mine, &copy("1.1.0", "2.0", "y")) == null);
    try expect(about_mod.enginesDiffer(&mine, null) == null);
    try expect(about_mod.enginesDiffer(&.{}, &mine) == null);
}
