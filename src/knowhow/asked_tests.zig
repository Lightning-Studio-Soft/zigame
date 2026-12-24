//! **What people ask finds its row**: every question of `asked.zig`, asked of
//! `how_to` as an agent asks it, and every miss printed. A miss is a word
//! people use that the row lacks (its `also`), or the search is wrong; the
//! question stays as it is.
const std = @import("std");
const about = @import("about.zig");
const answer = @import("answer.zig");
const answer_budget = @import("../mcp/answer_budget.zig");
const asked = @import("asked.zig");
const features = @import("../project/features.zig");
const knowhow = @import("knowhow.zig");
const knowhow_tests = @import("knowhow_tests.zig");
const search = @import("search.zig");

const testing = std.testing;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    engine: *const knowhow.Engine,

    fn init() !Fixture {
        return .{ .arena = .init(testing.allocator), .engine = try knowhow_tests.sharedEngine() };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
    }

    fn find(self: *Fixture, text: []const u8) !answer.Found {
        const none: search.Index = try .build(self.arena.allocator(), &.{});
        const kept = try self.arena.allocator().create(search.Index);
        kept.* = none;
        return answer.find(self.arena.allocator(), self.engine, kept, text, false);
    }

    fn write(self: *Fixture, here: about.Here, text: []const u8) ![]const u8 {
        return answer.writeHere(self.arena.allocator(), self.engine, &.{}, here, .{ .about = text });
    }
};

/// The key of a row about zigame; empty for a hit of the API.
fn keyOf(entry: *const knowhow.Entry) []const u8 {
    return switch (entry.source) {
        .feature => |feature| feature.key,
        .fact => |fact| fact.key,
        else => "",
    };
}

fn has(hits: []const search.Hit, key: []const u8) bool {
    return for (hits) |hit| {
        if (std.mem.eql(u8, keyOf(hit.entry), key)) break true;
    } else false;
}

test "asked: what people ask of zigame has its row among the first three answers" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    var missed: usize = 0;
    for (asked.all) |question| {
        const found = try fixture.find(question.asks);
        const first = found.hits[0..@min(found.hits.len, 3)];
        const wants_everything = std.mem.eql(u8, question.rows[0], asked.overview);
        const answered = if (wants_everything or found.everything) wants_everything == found.everything else for (question.rows) |row| {
            if (!has(first, row)) break false;
        } else true;
        if (answered) continue;
        missed += 1;
        std.debug.print("\"{s}\" wants", .{question.asks});
        for (question.rows) |row| std.debug.print(" {s}", .{row});
        std.debug.print("; got{s}", .{if (found.everything) " everything" else if (first.len == 0) " nothing" else ""});
        for (first) |hit| std.debug.print(" [{s}]", .{if (keyOf(hit.entry).len != 0) keyOf(hit.entry) else hit.entry.name()});
        std.debug.print("\n", .{});
    }
    if (missed != 0) std.debug.print("{d} of {d} questions miss their row\n", .{ missed, asked.all.len });
    try testing.expectEqual(@as(usize, 0), missed);
}

test "asked: every question stands in the list once" {
    for (asked.all, 0..) |question, index| for (asked.all[0..index]) |before| {
        if (!std.ascii.eqlIgnoreCase(before.asks, question.asks)) continue;
        std.debug.print("\"{s}\" stands there twice\n", .{question.asks});
        return error.AskedTwice;
    };
}

test "asked: a question about building keeps every answer it had, with one row in one line beside them" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    var wrong: usize = 0;
    for (knowhow_tests.mined ++ knowhow_tests.plain) |question| {
        const found = try fixture.find(question.ask);
        // The answer is one of the first three of the API, so one of the first
        // four of all: no more than one row stands before it.
        const answered = for (found.hits[0..@min(found.hits.len, 4)]) |hit| {
            if (knowhow_tests.isHit(hit.entry, question.hits)) break true;
        } else false;
        if (answered) continue;
        wrong += 1;
        std.debug.print("\"{s}\" wants {s}; got", .{ question.ask, question.hits[0] });
        for (found.hits[0..@min(found.hits.len, 4)]) |hit| std.debug.print(" [{s}]", .{hit.entry.name()});
        std.debug.print("\n", .{});
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

test "asked: that something is wrong is no question about everything" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    for ([_][2][]const u8{ .{ "it does not work", "faults" }, .{ "nothing happens", "faults" }, .{ "zigame does not start", "trouble" } }) |pair| {
        errdefer std.debug.print("\"{s}\"\n", .{pair[0]});
        const found = try fixture.find(pair[0]);
        try testing.expect(!found.everything);
        try testing.expectEqual(@as(usize, 2), found.hits.len);
        try testing.expectEqualStrings(pair[1], keyOf(found.hits[0].entry));
    }
    // What zigame does not do ends the answer about everything.
    try testing.expect((try fixture.find("what can it not do")).everything);
}

/// What people ask once there is a newer zigame, or a newer version of a game.
const with_a_new_version = [_][2][]const u8{
    .{ "does my old game still work with the new version", "upgrade" },
    .{ "how do i move my game to the new version", "upgrade" },
    .{ "can i try the new version first without breaking my game", "upgrade" },
    .{ "go back to the old version after upgrading", "upgrade" },
    .{ "will my game look or play different after the update", "behaviour" },
    .{ "do my players saves still work in the new version", "player_saves" },
    .{ "my old recording doesnt play", "replays" },
    .{ "my friend has another version of the game and we cant play together", "online" },
    .{ "it says update the game when i join", "online" },
};

test "asked: the first answer to the plainest questions is the right one" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    var wrong: usize = 0;
    for ([_][2][]const u8{
        .{ "how do I record a trailer", "record" },       .{ "what does zigame cost", "cost" },        .{ "can I sell my game", "sell" },
        .{ "where are the settings", "settings" },        .{ "does it run on a phone", "phones" },     .{ "how do I change the editor's colours", "appearance" },
        .{ "photo to 3d", "tripo" },                      .{ "how do i export my game", "publish" },   .{ "is it free", "cost" },
        .{ "how do i update zigame", "updates" },         .{ "where are my files", "files" },          .{ "vr", "vr" },
        .{ "how do I put a texture on it", "materials" }, .{ "how do i make a game", "describe" },     .{ "do i need to know how to code", "no_code" },
        // Whoever wants models hears of the free way before the one that costs credits.
        .{ "how do I get 3D models", "blender" },         .{ "3d models", "blender" },                 .{ "can it make 3d models", "blender" },
        .{ "how do players save their game", "levels" },  .{ "how do i move things around", "place" }, .{ "whats new", "news" },
        .{ "can i make a 3d game", "dimensions" },        .{ "can i make a 2d game", "two_d" },        .{ "can i make a game like zelda", "describe" },
    } ++ with_a_new_version) |pair| {
        const found = try fixture.find(pair[0]);
        if (found.hits.len != 0 and std.mem.eql(u8, pair[1], keyOf(found.hits[0].entry))) continue;
        wrong += 1;
        std.debug.print("\"{s}\" wants {s} first; got {s}\n", .{ pair[0], pair[1], if (found.hits.len == 0) "nothing" else found.hits[0].entry.name() });
    }
    try testing.expectEqual(@as(usize, 0), wrong);
}

/// A computer with Blender and nothing else.
fn onlyBlender(_: ?*anyopaque, _: std.mem.Allocator, need: features.Need) ?features.Need.Look {
    return switch (need) {
        .agent, .claude_code, .web_space => null,
        .blender => .{ .is_here = true, .which = "4.5" },
        .git, .tripo, .certificate, .itch, .ffmpeg => .{ .is_here = false },
    };
}

fn says(text: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, text, needle) != null) return;
    std.debug.print("\"{s}\" is not in:\n{s}\n", .{ needle, text });
    return error.NotSaid;
}

test "asked: a row says where to click, what it needs and whether that is on this computer" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const models = try fixture.write(.{ .look = onlyBlender }, "how do I get 3D models");
    try says(models, "Where: Settings → Art tools");
    try says(models, "Tripo sets the price. On this computer: no Tripo key yet (Settings → Art tools).");
    try says(models, "Blender, a free program. On this computer: Blender 4.5 is here.");
    try says(models, "to do it: .zigame/recipes/");
    // Whoever reads this has an agent: it is one.
    try testing.expect(std.mem.indexOf(u8, models, "an agent of your own") == null);
    // Undo is git's work, which not every computer has.
    try says(try fixture.write(.{ .look = onlyBlender }, "how do i undo"), "Git, a free program (git-scm.com). On this computer: no git, so no Undo and no history yet.");
    // Where nothing can tell, nothing is claimed.
    const unknown = try fixture.write(.{}, "how do I get 3D models");
    try testing.expect(std.mem.indexOf(u8, unknown, "On this computer") == null);
    // One in a line beside the API's hits says where a person finds it.
    try says(try fixture.write(.{}, "make a door open when the player is near"), "in the editor, Coins, doors, enemies and traps, ready-made: Click an object");
}

test "asked: every answer about zigame is short, and what can it do names every area" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    for (asked.all) |question| {
        const text = try fixture.write(.{ .look = onlyBlender }, question.asks);
        errdefer std.debug.print("\"{s}\" takes {d} characters:\n{s}\n", .{ question.asks, text.len, text });
        try testing.expect(text.len != 0 and text.len <= answer_budget.ceiling);
        try testing.expect(std.unicode.utf8ValidateSlice(text));
    }
    const everything = try fixture.write(.{}, "what can it do");
    for (std.enums.values(features.Area)) |area| try says(everything, area.title());
    try says(everything, "Models from your pictures");
    // Free, and what is not.
    try says(everything, "It is free; the agent that builds is your own (Claude Code, Codex, Gemini CLI or Antigravity CLI), and its maker sets the price.");
    try testing.expect(everything.len < 1_800);
}

test "asked: a question in another language is asked for again in English" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    // "Download": the word is missing, the feature is not.
    try says(try fixture.write(.{}, "herunterladen"), "Ask in other words (in English)");
}

test "asked: a misspelt word is read as the one that was meant, and the answer says so" {
    var fixture: Fixture = try .init();
    defer fixture.deinit();
    const publish = try fixture.write(.{}, "how do i publsih");
    try testing.expect(std.mem.startsWith(u8, publish, "(Read \"publsih\" as \"publish\".)\n"));
    // A little word of the question is read without a word about it.
    try testing.expect(!std.mem.startsWith(u8, try fixture.write(.{}, "hwo do i undo"), "(Read"));
    // What the engine has a word for is no slip.
    try testing.expect(!std.mem.startsWith(u8, try fixture.write(.{}, "render billboards"), "(Read"));
    // Nor is what a row has: people write it without its apostrophe.
    try testing.expect(!std.mem.startsWith(u8, try fixture.write(.{}, "it doesnt work"), "(Read"));
}
