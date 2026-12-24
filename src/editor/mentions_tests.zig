const std = @import("std");
const mentions = @import("mentions.zig");
const slash_commands = @import("slash_commands.zig");
const ops_api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = ops_api.Entity;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

// ─── detectTrigger ──────────────────────────────────────────────────────────

test "detectTrigger finds a mention anywhere but a command only at the start" {
    const mention = mentions.detectTrigger("look at @Cu").?;
    try expectEqual(mentions.TriggerKind.mention, mention.kind);
    try expectEqualStrings("Cu", mention.query);
    try expectEqual(@as(usize, 8), mention.start);

    // A bare "@" is still a trigger, with an empty query (matches everything).
    const bare = mentions.detectTrigger("@").?;
    try expectEqual(mentions.TriggerKind.mention, bare.kind);
    try expectEqualStrings("", bare.query);

    // "/" only triggers the command popup when it is the very first word.
    const command = mentions.detectTrigger("/pl").?;
    try expectEqual(mentions.TriggerKind.command, command.kind);
    try expectEqualStrings("pl", command.query);

    try expect(mentions.detectTrigger("look at /path") == null);
    try expect(mentions.detectTrigger("hello") == null);
    try expect(mentions.detectTrigger("") == null);
    // Finished typing the word (trailing space): no trigger until another "@"/"/".
    try expect(mentions.detectTrigger("@Cube ") == null);
}

// ─── mentionCandidates (pure, no Session) ───────────────────────────────────

test "mentionCandidates marks a shared name ambiguous and includes the specials" {
    const entities = [_]ops_api.EntitySummary{
        .{ .id = 3, .name = "Cube", .components = &.{} },
        .{ .id = 7, .name = "Cube", .components = &.{} },
        .{ .id = 2, .name = "Ball", .components = &.{} },
    };
    const duplicate = try mentions.duplicateNames(std.testing.allocator, &entities);
    defer std.testing.allocator.free(duplicate);
    try expectEqual(@as(usize, 3), duplicate.len);
    try expect(duplicate[0] and duplicate[1] and !duplicate[2]);
    var out: [mentions.max_candidates]mentions.Candidate = undefined;

    const cube_count = mentions.mentionCandidates(&entities, duplicate, "Cu", &out);
    try expectEqual(@as(usize, 2), cube_count);
    for (out[0..cube_count]) |candidate| {
        try expectEqual(mentions.CandidateKind.entity, candidate.kind);
        try expectEqualStrings("Cube", candidate.name);
        try expect(candidate.ambiguous);
    }
    try expect(out[0].entity.? != out[1].entity.?);

    const ball_count = mentions.mentionCandidates(&entities, duplicate, "ba", &out);
    try expectEqual(@as(usize, 1), ball_count);
    try expect(!out[0].ambiguous);
    try expectEqual(@as(Entity, 2), out[0].entity.?);

    // Empty query: the three specials, then every entity, capped at out.len.
    var small: [4]mentions.Candidate = undefined;
    const all_count = mentions.mentionCandidates(&entities, duplicate, "", &small);
    try expectEqual(@as(usize, 4), all_count);
    try expectEqual(mentions.CandidateKind.scene, small[0].kind);
    try expectEqual(mentions.CandidateKind.screenshot, small[1].kind);
    try expectEqual(mentions.CandidateKind.errors, small[2].kind);
    try expectEqual(mentions.CandidateKind.entity, small[3].kind);
}

test "candidateInsertText disambiguates only when ambiguous" {
    var buffer: [32]u8 = undefined;
    const plain: mentions.Candidate = .{ .kind = .entity, .name = "Ball", .entity = 2, .ambiguous = false };
    try expectEqualStrings("Ball", mentions.candidateInsertText(plain, &buffer));
    const ambiguous: mentions.Candidate = .{ .kind = .entity, .name = "Cube", .entity = 7, .ambiguous = true };
    try expectEqualStrings("Cube#7", mentions.candidateInsertText(ambiguous, &buffer));
    const special: mentions.Candidate = .{ .kind = .scene, .name = "scene" };
    try expectEqualStrings("scene", mentions.candidateInsertText(special, &buffer));
}

// ─── commands ───────────────────────────────────────────────────────────────

test "commandCandidates filters by prefix" {
    var out: [mentions.max_candidates]mentions.Candidate = undefined;
    const count = mentions.commandCandidates("p", &out);
    // The built-ins first — play, pause, prefabs, publish — then the ops doors
    // that start with p (`/play_sound`, `/plan_rollback`, …), up to the cap.
    try expectEqual(mentions.max_candidates, count);
    try expectEqualStrings("play", out[0].name);
    try expectEqualStrings("pause", out[1].name);
    try expectEqualStrings("prefabs", out[2].name);
    try expectEqualStrings("publish", out[3].name);
    for (out[4..count]) |candidate| try expect(candidate.help.len > 0);
    try expect(mentions.commandMatchCount("p") > count);
    try std.testing.expect(mentions.parseCommand("/prefabs").? == .prefabs);
    try std.testing.expect(mentions.parseCommand("/publish").? == .publish);

    try expectEqual(@as(usize, 0), mentions.commandCandidates("zzz", &out));
}

test "a name that IS the query ranks first, ahead of a longer one it prefixes" {
    // `/screens` typed in full highlighted `/screenshot` (listed first in the
    // table), and Enter replaced what was typed (live drive, 2026-09-24).
    var out: [mentions.max_candidates]mentions.Candidate = undefined;
    const screens = mentions.commandCandidates("screens", &out);
    try expectEqual(@as(usize, 2), screens);
    try expectEqualStrings("screens", out[0].name);
    try expectEqualStrings("screenshot", out[1].name);
    try expect(mentions.queryIsExact("screens", out[0]));
    // Case does not decide it, and a partial word keeps the table's order.
    try expectEqualStrings("screens", out[0..mentions.commandCandidates("SCREENS", &out)][0].name);
    // `scr` also finds the `/screen_layout` and `/screen_check` ops doors, after the built-ins.
    try expectEqual(@as(usize, 4), mentions.commandCandidates("scr", &out));
    try expectEqualStrings("screenshot", out[0].name);
    try expectEqualStrings("screen_layout", out[2].name);

    // The same rule for `@`: the entity called exactly `Crate` above the one
    // whose name only starts with it, whatever their ids.
    const entities = [_]ops_api.EntitySummary{
        .{ .id = 2, .name = "Crate_big", .components = &.{} },
        .{ .id = 9, .name = "Crate", .components = &.{} },
    };
    const crates = mentions.mentionCandidates(&entities, &.{}, "crate", &out);
    try expectEqual(@as(usize, 2), crates);
    try expectEqualStrings("Crate", out[0].name);
    try expectEqualStrings("Crate_big", out[1].name);
    // A special spelled in full is its own exact match (`@screenshot`, not the
    // entity that merely starts with it).
    const shot_entities = [_]ops_api.EntitySummary{.{ .id = 4, .name = "screenshot_rig", .components = &.{} }};
    try expectEqual(@as(usize, 2), mentions.mentionCandidates(&shot_entities, &.{}, "screenshot", &out));
    try expectEqual(mentions.CandidateKind.screenshot, out[0].kind);
}

test "parseCommand reads step, new and unknown commands" {
    try expect(mentions.parseCommand("hello") == null);
    try expect(mentions.parseCommand("") == null);

    try expectEqual(mentions.ParsedCommand{ .step = 30 }, mentions.parseCommand("/step 30").?);
    try expectEqual(mentions.ParsedCommand{ .step = 1 }, mentions.parseCommand("/step").?);
    // A non-numeric argument still defaults to one frame rather than failing.
    try expectEqual(mentions.ParsedCommand{ .step = 1 }, mentions.parseCommand("/step soon").?);

    try expectEqual(mentions.ParsedCommand.play, mentions.parseCommand("/play").?);
    try expectEqualStrings("", mentions.parseCommand("/help").?.help);
    try expectEqualStrings("photo to 3d", mentions.parseCommand("/help  photo to 3d ").?.help);
    try expectEqual(mentions.ParsedCommand.clear, mentions.parseCommand("/clear").?);

    const new_command = mentions.parseCommand("/new My Entity").?;
    try expectEqualStrings("My Entity", new_command.new);

    const unknown = mentions.parseCommand("/xyz").?;
    try expectEqualStrings("xyz", unknown.unknown);
}

test "parseCommand reads the harness commands and their optional argument" {
    // `/test` with no filter runs the whole suite; with one it is passed
    // straight through to `run_tests`.
    try expectEqualStrings("", mentions.parseCommand("/test").?.run_tests);
    try expectEqualStrings("coin", mentions.parseCommand("/test coin").?.run_tests);
    // A multi-word filter keeps its spaces (case names have them).
    try expectEqualStrings("reaches the flag", mentions.parseCommand("/test reaches the flag").?.run_tests);

    try expectEqualStrings("", mentions.parseCommand("/events").?.events);
    try expectEqualStrings("collision_begin", mentions.parseCommand("/events collision_begin").?.events);

    // Both are offered by the popup, so typing `/te` finds the test command —
    // first, the built-in before the `/test_signing` ops door.
    var out: [mentions.max_candidates]mentions.Candidate = undefined;
    try expectEqual(@as(usize, 2), mentions.commandCandidates("te", &out));
    try expectEqualStrings("test", out[0].name);
    try expectEqualStrings("test_signing", out[1].name);
    // `ev` is the built-in `/events`, then the `/eval` ops door.
    try expectEqual(@as(usize, 2), mentions.commandCandidates("ev", &out));
    try expectEqualStrings("events", out[0].name);
    try expectEqualStrings("eval", out[1].name);
}

// ─── nextMentionToken ───────────────────────────────────────────────────────

test "nextMentionToken scans whitespace-delimited tokens and skips mid-word @" {
    const text = "hi @Cube and @Ball#3 too, mail me at user@host.example";
    const first = mentions.nextMentionToken(text, 0).?;
    try expectEqualStrings("@Cube", first.raw);
    try expectEqualStrings("Cube", first.name);
    try expect(first.id == null);

    const second = mentions.nextMentionToken(text, first.end).?;
    try expectEqualStrings("@Ball#3", second.raw);
    try expectEqualStrings("Ball", second.name);
    try expectEqual(@as(Entity, 3), second.id.?);

    // "user@host..." has no word-boundary "@", so no third token turns up.
    try expect(mentions.nextMentionToken(text, second.end) == null);

    try expect(mentions.nextMentionToken("@", 0) == null);
    try expect(mentions.nextMentionToken("", 0) == null);
}

// ─── resolveMentions (needs a live Session/World) ───────────────────────────

/// A minimal project opened as a Session, mirroring `ops_tests.zig`'s own
/// fixture (kept local: each test file is self-sufficient in this codebase).
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        const allocator = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(std.testing.io, &buf);
        const root = try std.fs.path.join(allocator, &.{ buf[0..len], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }
};

test "resolveMentions resolves entities, #id disambiguation, @scene, @errors and skips unknowns" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const allocator = std.testing.allocator;

    const cube_a = try fixture.session.ops().spawn(.{ .name = "Cube" });
    const cube_b = try fixture.session.ops().spawn(.{ .name = "Cube" });
    const ball = try fixture.session.ops().spawn(.{ .name = "Ball" });

    const message = try std.fmt.allocPrint(allocator, "look at @Cube#{d} and @Ball and @scene and @errors and @nope", .{cube_b});
    defer allocator.free(message);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const count = try mentions.resolveMentions(allocator, fixture.session, message, &out.writer);
    const text = out.written();

    // 4 sections: the disambiguated Cube, Ball, scene, errors. "@nope" resolves
    // to nothing and is silently skipped, not an error and not a section.
    try expectEqual(@as(usize, 4), count);

    var cube_b_header_buffer: [32]u8 = undefined;
    const cube_b_header = try std.fmt.bufPrint(&cube_b_header_buffer, "Cube ({d}):", .{cube_b});
    try expect(std.mem.indexOf(u8, text, cube_b_header) != null);
    var cube_a_header_buffer: [32]u8 = undefined;
    const cube_a_header = try std.fmt.bufPrint(&cube_a_header_buffer, "Cube ({d}):", .{cube_a});
    try expect(std.mem.indexOf(u8, text, cube_a_header) == null); // only the #id one resolved

    var ball_header_buffer: [32]u8 = undefined;
    const ball_header = try std.fmt.bufPrint(&ball_header_buffer, "Ball ({d}):", .{ball});
    try expect(std.mem.indexOf(u8, text, ball_header) != null);

    try expect(std.mem.indexOf(u8, text, "scene:\n") != null);
    try expect(std.mem.indexOf(u8, text, "script errors: none\n") != null);
    try expect(std.mem.indexOf(u8, text, "nope") == null);
}

test "resolveMentions dedupes the same target and picks the first match for an ambiguous plain name" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const allocator = std.testing.allocator;

    const cube_a = try fixture.session.ops().spawn(.{ .name = "Cube" });
    _ = try fixture.session.ops().spawn(.{ .name = "Cube" });

    // Mentioned three times (twice with the same #id, once by plain name):
    // still one section, and the plain mention resolves to the FIRST "Cube"
    // (creation/id order), i.e. cube_a.
    var message_buffer: [64]u8 = undefined;
    const message = try std.fmt.bufPrint(&message_buffer, "@Cube#{d} again @Cube#{d} and @Cube", .{ cube_a, cube_a });

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const count = try mentions.resolveMentions(allocator, fixture.session, message, &out.writer);
    try expectEqual(@as(usize, 1), count);

    var header_buffer: [32]u8 = undefined;
    const header = try std.fmt.bufPrint(&header_buffer, "Cube ({d}):", .{cube_a});
    try expect(std.mem.indexOf(u8, out.written(), header) != null);
}

test "resolveMentions caps at max_mentions distinct targets and notes it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const allocator = std.testing.allocator;

    var message: std.Io.Writer.Allocating = .init(allocator);
    defer message.deinit();
    const extra = mentions.max_mentions + 2;
    var index: usize = 0;
    while (index < extra) : (index += 1) {
        var name_buffer: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "E{d}", .{index});
        _ = try fixture.session.ops().spawn(.{ .name = name });
        try message.writer.print("@{s} ", .{name});
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const count = try mentions.resolveMentions(allocator, fixture.session, message.written(), &out.writer);
    try expectEqual(mentions.max_mentions, count);
    var cap_buffer: [64]u8 = undefined;
    const cap_note = try std.fmt.bufPrint(&cap_buffer, "over the {d}-mention cap", .{mentions.max_mentions});
    try expect(std.mem.indexOf(u8, out.written(), cap_note) != null);
}

test "resolveMentions drops a single section that alone exceeds the byte cap" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const allocator = std.testing.allocator;

    // Enough entities that the @scene summary alone is over max_context_bytes
    // (each line is ~60 bytes with a 50-byte name; 300 lines is safely over
    // the 16 KB cap).
    const long_name = "XXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXXX"; // 50 chars
    var index: usize = 0;
    while (index < 300) : (index += 1) {
        _ = try fixture.session.ops().spawn(.{ .name = long_name });
    }

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const count = try mentions.resolveMentions(allocator, fixture.session, "@scene", &out.writer);
    try expectEqual(@as(usize, 0), count);
    var cap_buffer: [64]u8 = undefined;
    const cap_note = try std.fmt.bufPrint(&cap_buffer, "over the {d} KB cap", .{mentions.max_context_bytes / 1024});
    try expect(std.mem.indexOf(u8, out.written(), cap_note) != null);
}

test "resolveMentions reports a screenshot request gracefully without a renderer" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const allocator = std.testing.allocator;

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const count = try mentions.resolveMentions(allocator, fixture.session, "@screenshot", &out.writer);
    // The Fixture Session has no renderer attached: the section still gets
    // written (screenshot ops.Error -> NotSupported is not fatal to the turn).
    try expectEqual(@as(usize, 1), count);
    try expect(std.mem.indexOf(u8, out.written(), "screenshot") != null);
}

test "duplicateNames is one pass and scales past a nested scan" {
    // The old ambiguity test was a nested loop inside `mentionCandidates`, run
    // for every entity that matched, on every frame the popup was open. This is
    // the same answer computed once, in one pass: 4000 entities here take a
    // fraction of a second, where the nested version was 16 million comparisons
    // PER KEYSTROKE.
    const allocator = std.testing.allocator;
    const count = 4000;
    const entities = try allocator.alloc(ops_api.EntitySummary, count);
    defer allocator.free(entities);
    var names = try allocator.alloc([16]u8, count);
    defer allocator.free(names);
    for (entities, 0..) |*entity, index| {
        // Every name is unique except the last two, which collide.
        const shown = if (index == count - 1) count - 2 else index;
        const text = try std.fmt.bufPrint(&names[index], "E{d}", .{shown});
        entity.* = .{ .id = @intCast(index), .name = text, .components = &.{} };
    }

    const duplicate = try mentions.duplicateNames(allocator, entities);
    defer allocator.free(duplicate);
    var flagged: usize = 0;
    for (duplicate) |shared| {
        if (shared) flagged += 1;
    }
    try expectEqual(@as(usize, 2), flagged);
    try expect(duplicate[count - 2] and duplicate[count - 1]);
    try expect(!duplicate[0]);

    var out: [mentions.max_candidates]mentions.Candidate = undefined;
    const written = mentions.mentionCandidates(entities, duplicate, "E1", &out);
    try expectEqual(@as(usize, mentions.max_candidates), written);
    for (out[0..written]) |candidate| try expectEqual(mentions.CandidateKind.entity, candidate.kind);
}

test "Enter on a command that is already typed runs it, rather than completing it" {
    // `/test` took TWO Enters in the gate run: the first "picked" the only
    // candidate, which changed the text by exactly one trailing space, and the
    // second sent it.
    var out: [mentions.max_candidates]mentions.Candidate = undefined;
    const count = mentions.commandCandidates("test", &out);
    try std.testing.expect(count >= 1);
    try std.testing.expect(mentions.queryIsExact("test", out[0]));

    // Half-typed is not exact: Enter there still completes.
    _ = mentions.commandCandidates("tes", &out);
    try std.testing.expect(!mentions.queryIsExact("tes", out[0]));

    // Case does not matter; an empty query never counts as exact (the popup
    // has just opened on a bare `/`).
    _ = mentions.commandCandidates("TEST", &out);
    try std.testing.expect(mentions.queryIsExact("TEST", out[0]));
    try std.testing.expect(!mentions.queryIsExact("", out[0]));

    // An entity mention behaves the same way, `#id` included.
    const ambiguous: mentions.Candidate = .{ .kind = .entity, .name = "Cube", .entity = 7, .ambiguous = true };
    try std.testing.expect(mentions.queryIsExact("Cube#7", ambiguous));
    try std.testing.expect(!mentions.queryIsExact("Cube", ambiguous));
}

test "a popup that cannot show every match says how many it is hiding" {
    // A bare `/` matches every command and the popup fits eight. It drew those
    // eight and nothing else, so `/undo`, `/clear`, `/new` and `/help` were, as
    // far as a reader could tell, not in the product (gate run 2026-09-04).
    var out: [mentions.max_candidates]mentions.Candidate = undefined;
    const shown = mentions.commandCandidates("", &out);
    const total = mentions.commandMatchCount("");
    try expectEqual(mentions.max_candidates, shown);
    // Every built-in and every ops door; `/theme` and `/style` are both,
    // and each counts once.
    try expectEqual(mentions.commands.len + slash_commands.commands.len - 2, total);
    try expect(total > shown);
    try expectEqual(total - shown, mentions.hiddenMatches(total, shown));
    // The footer is a ROW: a `FloatingWidget` is given its height and clips
    // whatever does not fit, so the row that says "there is more" is exactly
    // the one that would go missing if it were not counted.
    try expectEqual(shown + 1, mentions.popupRows(shown, total));

    // A query that fits shows no footer at all — an honest list needs no note.
    const narrow = mentions.commandCandidates("sc", &out);
    const narrow_total = mentions.commandMatchCount("sc");
    try expectEqual(narrow, narrow_total);
    try expectEqual(@as(usize, 0), mentions.hiddenMatches(narrow_total, narrow));
    try expectEqual(narrow, mentions.popupRows(narrow, narrow_total));

    // The same rule for `@` mentions: three specials plus every entity.
    const entities = [_]ops_api.EntitySummary{
        .{ .id = 1, .name = "Crate", .components = &.{} },
        .{ .id = 2, .name = "Crate_2", .components = &.{} },
        .{ .id = 3, .name = "Crate_3", .components = &.{} },
        .{ .id = 4, .name = "Crate_4", .components = &.{} },
        .{ .id = 5, .name = "Crate_5", .components = &.{} },
        .{ .id = 6, .name = "Crate_6", .components = &.{} },
        .{ .id = 7, .name = "Crate_7", .components = &.{} },
        .{ .id = 8, .name = "Crate_8", .components = &.{} },
        .{ .id = 9, .name = "Crate_9", .components = &.{} },
    };
    const duplicate: [entities.len]bool = @splat(false);
    const mention_shown = mentions.mentionCandidates(&entities, &duplicate, "Crate", &out);
    const mention_total = mentions.mentionMatchCount(&entities, "Crate");
    try expectEqual(mentions.max_candidates, mention_shown);
    try expectEqual(entities.len, mention_total);
    try expectEqual(@as(usize, 1), mentions.hiddenMatches(mention_total, mention_shown));
}

test "/ui-dump is a command, completes from its prefix and parses" {
    var out: [8]mentions.Candidate = undefined;
    const count = mentions.commandCandidates("ui-", &out);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqualStrings("ui-dump", out[0].name);
    try std.testing.expectEqual(mentions.ParsedCommand.ui_dump, mentions.parseCommand("/ui-dump").?);
}

test "a command typed in full is the first candidate even when a longer one shares its prefix" {
    // `/screens` then Enter opened `/screenshot`'s completion: `screenshot` is
    // declared first, so it was the selected row, `queryIsExact` asked about
    // THAT row and said no, and Enter completed the wrong command (live drive
    // of Phase 11, 2026-09-24). The exact match leads; the rest keep their
    // order.
    var out: [mentions.max_candidates]mentions.Candidate = undefined;
    const count = mentions.commandCandidates("screens", &out);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualStrings("screens", out[0].name);
    try std.testing.expect(mentions.queryIsExact("screens", out[0]));
    try std.testing.expectEqualStrings("screenshot", out[1].name);
    // Half-typed keeps the declared order.
    _ = mentions.commandCandidates("scree", &out);
    try std.testing.expectEqualStrings("screenshot", out[0].name);
    try std.testing.expectEqualStrings("screens", out[1].name);

    // The same rule for an `@` mention: an entity called exactly what was
    // typed leads the entities that only start with it.
    const entities = [_]ops_api.EntitySummary{
        .{ .id = 1, .name = "Player2", .components = &.{} },
        .{ .id = 2, .name = "Player", .components = &.{} },
    };
    const found = mentions.mentionCandidates(&entities, &.{}, "player", &out);
    try std.testing.expectEqual(@as(usize, 2), found);
    try std.testing.expectEqualStrings("Player", out[0].name);
    try std.testing.expect(mentions.queryIsExact("player", out[0]));
}
