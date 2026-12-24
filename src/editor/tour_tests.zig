//! The tour with no window: its walk, its data, where a bubble goes, and what is
//! remembered. The drawn bubble against the real widgets is
//! `tour_pane_tests.zig`.
const std = @import("std");
const features = @import("../project/features.zig");
const tour = @import("tour.zig");
const tour_place = @import("tour_place.zig");
const tour_steps = @import("tour_steps.zig");
const preview_sheets = @import("preview_sheets.zig");
const publish_sheet = @import("publish_sheet.zig");
const feature_needs = @import("feature_needs.zig");
const settings = @import("settings.zig");

const Tour = tour.Tour;
const Rect = tour.Rect;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

// ─── The walk ───────────────────────────────────────────────────────────────

test "the tour walks the basics in order, and Done finishes it" {
    var walk: Tour = .{};
    try expect(!walk.isOpen());
    walk.start();
    try expectEqual(tour_steps.basics().len, walk.count());
    for (tour_steps.basics(), 1..) |step, position| {
        try expectEqual(position, walk.position());
        try expectEqualStrings(step.title, walk.step().?.title);
        try expectEqual(@as(?tour.End, null), walk.takeEnded());
        walk.next();
    }
    try expect(!walk.isOpen());
    try expectEqual(@as(?tour.End, .finished), walk.takeEnded());
    // Taken once.
    try expectEqual(@as(?tour.End, null), walk.takeEnded());
    // A closed tour ignores everything.
    walk.next();
    walk.back();
    walk.dismiss();
    try expect(!walk.isOpen());
    try expectEqual(@as(?tour.End, null), walk.takeEnded());
}

test "only the first tour goes on to the sheet, from its last step" {
    for (tour_steps.basics(), 1..) |step, position| {
        try expectEqual(position == tour_steps.basics().len, step.onward == .features);
    }
    for (tour_steps.chapters) |chapter| {
        for (chapter.steps) |step| try expect(step.onward == .next);
    }
}

test "Back stops at the first step, and closing ends it from anywhere" {
    var walk: Tour = .{};
    walk.start();
    walk.back();
    try expectEqual(@as(usize, 1), walk.position());
    walk.next();
    walk.next();
    walk.back();
    try expectEqual(@as(usize, 2), walk.position());
    walk.dismiss();
    try expect(!walk.isOpen());
    try expectEqual(@as(?tour.End, .dismissed), walk.takeEnded());
}

test "the keys: Enter and right go on, left goes back, Esc closes, and a closed tour takes none" {
    var walk: Tour = .{};
    // Nothing is taken while the tour is closed: the key belongs to someone else.
    try expect(!walk.press(.escape));
    try expect(!walk.press(.enter));
    walk.start();
    try expect(walk.press(.right));
    try expectEqual(@as(usize, 2), walk.position());
    try expect(walk.press(.enter));
    try expectEqual(@as(usize, 3), walk.position());
    try expect(walk.press(.left));
    try expectEqual(@as(usize, 2), walk.position());
    try expect(walk.press(.escape));
    try expect(!walk.isOpen());
    try expectEqual(@as(?tour.End, .dismissed), walk.takeEnded());

    // Enter on the last step is Done.
    walk.start();
    for (0..walk.count()) |_| try expect(walk.press(.enter));
    try expectEqual(@as(?tour.End, .finished), walk.takeEnded());
}

test "what the words after /tour mean: nothing, a chapter, a feature, or no tour at all" {
    try expect(tour.Request.parse("").? == .basics);
    try expect(tour.Request.parse("  ").? == .basics);
    for (&tour_steps.chapters) |*chapter| try expectEqual(chapter, tour.Request.parse(chapter.key).?.chapter);
    try expectEqualStrings("making", tour.Request.parse(" Making ").?.chapter.key);
    try expectEqualStrings("tripo", tour.Request.parse("tripo").?.feature.key);
    try expectEqual(@as(?tour.Request, null), tour.Request.parse("nothing like this"));
}

test "the caption says which walk it is and how far, and a single step only where it belongs" {
    var buffer: [96]u8 = undefined;
    var walk: Tour = .{};
    walk.start();
    try expectEqualStrings("1 of 6 · Esc to close", walk.caption(&buffer));
    walk.show(tour.Request.parse("making").?);
    walk.next();
    try expectEqualStrings("Making things · 2 of 5", walk.caption(&buffer));
    walk.show(tour.Request.parse("materials").?);
    try expectEqual(@as(usize, 1), walk.count());
    try expectEqualStrings("Look and sound", walk.caption(&buffer));
}

// ─── The data ───────────────────────────────────────────────────────────────

fn wordsIn(text: []const u8) usize {
    var words = std.mem.tokenizeAny(u8, text, " \n");
    var count: usize = 0;
    while (words.next()) |_| count += 1;
    return count;
}

/// Sentences by their full stops, a colon at the end of one that opens a list
/// included.
fn sentencesIn(text: []const u8) usize {
    var count: usize = 0;
    for (text, 0..) |byte, index| {
        const ends = byte == '.' or byte == '?' or byte == '!' or (byte == ':' and index + 1 == text.len);
        if (ends and (index + 1 == text.len or text[index + 1] == ' ')) count += 1;
    }
    return count;
}

/// Everything a step may say, whatever is on the computer: "" for what it has none of.
fn textsOf(step: *const tour_steps.Step) [4][]const u8 {
    return .{ step.text, step.no_agent, step.signed_out, step.stopped };
}

test "every step is about a feature of the list, in a few words and one or two short sentences" {
    var wrong: usize = 0;
    var walk: tour_steps.Walk = .{};
    while (walk.next()) |step| {
        const known = features.find(step.feature) != null;
        for (textsOf(step), 0..) |text, index| {
            if (index > 0 and text.len == 0) continue;
            const short = step.title.len > 0 and step.title.len <= 34 and wordsIn(text) <= 26 and sentencesIn(text) >= 1 and sentencesIn(text) <= 2;
            if (known and short) continue;
            wrong += 1;
            std.debug.print("step \"{s}\" ({s}): {d} characters of title, {d} words, {d} sentences{s}: {s}\n", .{
                step.title, step.feature, step.title.len, wordsIn(text), sentencesIn(text), if (known) "" else ", and no such feature", text,
            });
        }
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "a step says what comes first to somebody without an agent, and its own words to everybody else" {
    const first = &tour_steps.basics()[0];
    try expectEqualStrings(first.text, first.words(.nothing));
    try expect(std.mem.indexOf(u8, first.words(.install), "the card in the chat gets you one") != null);
    try expect(std.mem.indexOf(u8, first.words(.sign_in), "sign in") != null);
    try expect(std.mem.indexOf(u8, first.words(.restart), "Restart agent") != null);
    // Where the card is that does it.
    for ([_][]const u8{ first.no_agent, first.signed_out }) |text| try expect(std.mem.indexOf(u8, text, "the card in the chat") != null);
    // One with nothing of its own to say about it says what it always does.
    const tripo = tour_steps.stepFor(features.find("tripo").?, 0);
    try expectEqualStrings(tripo.text, tripo.words(.install));
}

test "the first tour is read in under a minute" {
    var words: usize = 0;
    for (tour_steps.basics()) |step| {
        words += wordsIn(step.title) + wordsIn(step.text);
        for (step.lines) |line| words += wordsIn(line.text);
    }
    // 200 words a minute is an easy pace for words on a screen.
    if (words > 180) {
        std.debug.print("the basics are {d} words\n", .{words});
        return error.TooLong;
    }
}

test "Show me around on a page of the list shows two or more things of that page, and nothing else" {
    var wrong: usize = 0;
    for (std.enums.values(features.Area)) |area| {
        const request: tour.Request = .{ .area = area };
        const count = request.count();
        // zigame itself: the first tour is its own.
        const enough = if (area == .zigame) count == 0 else count >= 2 and count <= 6;
        if (!enough) {
            wrong += 1;
            std.debug.print("\"{s}\" has {d} steps\n", .{ area.title(), count });
        }
        for (0..count) |index| {
            const step = request.step(index);
            if (step.about().area == area and step.onward == .next) continue;
            wrong += 1;
            std.debug.print("\"{s}\" shows \"{s}\", which is of \"{s}\"\n", .{ area.title(), step.title, step.about().area.title() });
        }
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "Show me shows a feature in the order a person needs it, and never the first tour's goodbye" {
    // Play before slow motion.
    const playing = features.find("play").?;
    try expect(tour_steps.countFor(playing) >= 2);
    try expectEqualStrings("Press Play", tour_steps.stepFor(playing, 0).title);
    for (features.all) |*feature| {
        errdefer std.debug.print("\"{s}\"\n", .{feature.name});
        for (0..tour_steps.countFor(feature)) |index| {
            const step = tour_steps.stepFor(feature, index);
            try expect(step.onward == .next and step.lines.len == 0);
        }
    }
}

test "a chapter is three to five steps, and no two steps are called the same" {
    for (&tour_steps.chapters, 0..) |*chapter, index| {
        try expect(chapter.steps.len >= 3 and chapter.steps.len <= 5);
        try expect(features.find(chapter.key) == null or std.mem.eql(u8, chapter.key, "agent"));
        for (tour_steps.chapters[0..index]) |other| try expect(!std.mem.eql(u8, chapter.key, other.key));
    }
    var walk: tour_steps.Walk = .{};
    while (walk.next()) |step| {
        var others: tour_steps.Walk = .{};
        while (others.next()) |other| {
            if (other != step) try expect(!std.mem.eql(u8, step.title, other.title));
        }
    }
}

test "every feature of the list has something to show, with its own steps where it has them" {
    for (features.all) |*feature| {
        const count = tour_steps.countFor(feature);
        try expect(count >= 1);
        for (0..count) |index| {
            const step = tour_steps.stepFor(feature, index);
            try expectEqualStrings(feature.key, step.feature);
            // A command is never run for a person.
            try expect(step.place() != .command);
            try expect(step.title.len > 0 and step.text.len > 0);
        }
    }
    try expectEqualStrings("Models from your pictures", tour_steps.stepFor(features.find("tripo").?, 0).title);
    // One made from the row alone says how it is done.
    const prefabs = features.find("prefabs").?;
    const made = tour_steps.stepFor(prefabs, 0);
    try expectEqual(1, tour_steps.countFor(prefabs));
    try expectEqualStrings(prefabs.name, made.title);
    try expectEqualStrings(prefabs.how, made.text);
    try expectEqualStrings("prefabs", made.place().sheet);
}

test "a step about itch.io points at its field on the Publish sheet" {
    const step = tour_steps.stepFor(features.find("itch").?, 0);
    try expectEqualStrings("publish", step.place().sheet);
    try expectEqualStrings(publish_sheet.itch_field_tag, step.at.control[0]);
}

test "Show me opens the sheet or the settings page a feature's own words send a person to" {
    var wrong: usize = 0;
    for (features.all) |*feature| {
        if (tour_steps.stepFor(feature, 0).place() != .none) continue;
        var names_place = std.mem.indexOf(u8, feature.how, "Settings →") != null;
        var words = std.mem.tokenizeAny(u8, feature.how, " ,.;:()");
        while (words.next()) |word| {
            if (word[0] == '/' and std.meta.stringToEnum(preview_sheets.Sheet, word[1..]) != null) names_place = true;
        }
        if (!names_place) continue;
        wrong += 1;
        std.debug.print("{s} opens nothing, and says: {s}\n", .{ feature.key, feature.how });
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "the agents a step or a need names work with an account of one's own: Gemini CLI wants a paid key, which the setup page says" {
    var wrong: usize = 0;
    var walk: tour_steps.Walk = .{};
    while (walk.next()) |step| for (textsOf(step)) |text| {
        if (std.mem.indexOf(u8, text, "Gemini") == null) continue;
        wrong += 1;
        std.debug.print("step \"{s}\" says: {s}\n", .{ step.title, text });
    };
    for (std.enums.values(feature_needs.State)) |state| {
        const words = feature_needs.says(.agent, state);
        if (std.mem.indexOf(u8, words, "Gemini") == null) continue;
        wrong += 1;
        std.debug.print("an agent that is {s} says: {s}\n", .{ @tagName(state), words });
    }
    try expectEqual(@as(usize, 0), wrong);
}

test "a paid step of a chapter says whose account it is, and never asks for money" {
    var paid: usize = 0;
    var walk: tour_steps.Walk = .{};
    while (walk.next()) |step| {
        if (step.offer != .connect) continue;
        paid += 1;
        try expect(std.mem.indexOf(u8, step.text, "on your own account") != null);
        try expect(std.mem.indexOf(u8, step.text, "costs credits") != null);
    }
    try expect(paid > 0);
}

test "the agent's step, and the need of an agent, name every CLI that works with an account of one's own" {
    const agent = @import("../agent/agent.zig");
    const step = tour_steps.stepFor(tour_steps.find("agent").?, 0);
    for (agent.api.offered_providers) |provider| {
        if (provider == .gemini) continue; // It wants a paid key.
        const name = if (provider == .codex) "Codex" else agent.capabilitiesOf(provider).display_name;
        for ([_][]const u8{ step.text, feature_needs.says(.agent, .unknown) }) |words| {
            if (std.mem.indexOf(u8, words, name) != null) continue;
            std.debug.print("\"{s}\" does not name {s}\n", .{ words, name });
            return error.NotNamed;
        }
    }
}

// ─── Placement ──────────────────────────────────────────────────────────────

/// The room of a 1400 x 860 editor minus its frame, and a few targets in the
/// places the real ones are: the composer at the bottom of the chat column,
/// the strip near its top, the picture filling the right pane, Play in the
/// tool bar above it.
const room: Rect = .{ .x = 2, .y = 2, .w = 1396, .h = 856 };
const composer: Rect = .{ .x = 14, .y = 770, .w = 390, .h = 74 };
const strip: Rect = .{ .x = 2, .y = 60, .w = 416, .h = 58 };
const picture: Rect = .{ .x = 430, .y = 50, .w = 960, .h = 770 };
const play: Rect = .{ .x = 520, .y = 8, .w = 28, .h = 28 };
const width = tour_place.bubble_width;

fn expectBeside(placed: tour.Placement, target: Rect) !void {
    // Wholly in the room, never over the thing it points at.
    try expect(room.contains(placed.bubble, 0.01));
    try expect(!placed.bubble.overlaps(target));
}

test "above the composer: the arrow's tip is on the composer's top edge" {
    const placed = tour.place(composer, room, width, 150, &.{ .above, .right });
    try expectEqual(tour.Side.above, placed.side);
    try expectBeside(placed, composer);
    try expectEqual(composer.y - tour_place.arrow_size, placed.bubble.bottom());
    try expectEqual(composer.y, placed.tip_y);
    // The tip points at the composer's middle, which is on the bubble's edge.
    try expect(placed.tip_x >= placed.bubble.x and placed.tip_x <= placed.bubble.right());
    try expect(placed.tip_x >= composer.x and placed.tip_x <= composer.right());
}

test "below the strip and below Play; on the picture at its bottom edge" {
    const under_strip = tour.place(strip, room, width, 150, &.{});
    try expectEqual(tour.Side.below, under_strip.side);
    try expectBeside(under_strip, strip);
    try expectEqual(strip.bottom(), under_strip.tip_y);

    const under_play = tour.place(play, room, width, 150, &.{});
    try expectEqual(tour.Side.below, under_play.side);
    try expectBeside(under_play, play);
    try expectEqual(play.bottom() + tour_place.arrow_size, under_play.bubble.y);
    // Play is a 28 px chip: the arrow still lands on it.
    try expect(under_play.tip_x >= play.x and under_play.tip_x <= play.right());

    const on_picture = tour.place(picture, room, width, 150, &.{ .inside, .left });
    try expectEqual(tour.Side.inside, on_picture.side);
    try expect(picture.contains(on_picture.bubble, 0.01));
    try expectEqual(picture.bottom() - tour_place.edge_margin, on_picture.bubble.bottom());
    try expectEqual(picture.centerX(), on_picture.bubble.centerX());
}

test "a bubble slides to stay in the room, and takes the next side when one does not fit" {
    // A composer hard against the room's left edge: the bubble starts at the
    // margin, and the arrow still meets the composer.
    const narrow: Rect = .{ .x = 4, .y = 700, .w = 120, .h = 60 };
    const slid = tour.place(narrow, room, width, 150, &.{.above});
    try expectEqual(tour.Side.above, slid.side);
    try expectEqual(room.x + tour_place.edge_margin, slid.bubble.x);
    try expect(slid.tip_x <= narrow.right());

    // No room above a target at the top: below it is.
    const top: Rect = .{ .x = 600, .y = 10, .w = 100, .h = 30 };
    const flipped = tour.place(top, room, width, 150, &.{ .above, .below });
    try expectEqual(tour.Side.below, flipped.side);
    try expectBeside(flipped, top);

    // A picture too small to hold the bubble is not "inside".
    const small: Rect = .{ .x = 900, .y = 400, .w = 200, .h = 100 };
    const beside = tour.place(small, room, width, 150, &.{ .inside, .left });
    try expectEqual(tour.Side.left, beside.side);
    try expectBeside(beside, small);
}

test "a bubble never covers its control: the sides a step does not name are tried, then a corner" {
    // The smallest window, and controls of every size all over it.
    const small_room: Rect = .{ .x = 1, .y = 37, .w = 640, .h = 322 };
    const sizes = [_][2]f32{ .{ 28, 28 }, .{ 120, 32 }, .{ 280, 60 }, .{ 300, 200 }, .{ 390, 74 } };
    var corners: usize = 0;
    for (sizes) |size| {
        var top: f32 = small_room.y;
        while (top + size[1] <= small_room.bottom()) : (top += 17) {
            var left: f32 = small_room.x;
            while (left + size[0] <= small_room.right()) : (left += 23) {
                const control: Rect = .{ .x = left, .y = top, .w = size[0], .h = size[1] };
                const placed = tour.place(control, small_room, width, 190, &.{.below});
                // Two bubbles side by side do not fit in this window, so a wide
                // control in its middle leaves no room: it is said in the middle.
                if (placed.side == .centred or placed.side == .edge) {
                    try expect(control.w > 32 and control.x - small_room.x < width + 16 and small_room.right() - control.right() < width + 16);
                    continue;
                }
                try expect(!placed.bubble.overlaps(control));
                try expect(small_room.contains(placed.bubble, 0.01));
                if (placed.side == .corner) corners += 1;
            }
        }
    }
    try expect(corners > 0);
}

test "no target on screen, or nowhere it fits: the middle of the room, with no arrow" {
    const lost = tour.place(null, room, width, 150, &.{ .below, .right });
    try expectEqual(tour.Side.centred, lost.side);
    try expect(!lost.side.hasArrow());
    try expect(room.contains(lost.bubble, 0.01));
    try expectEqual(room.centerX(), lost.bubble.centerX());

    const cramped: Rect = .{ .x = 0, .y = 0, .w = 330, .h = 170 };
    const everywhere: Rect = .{ .x = 0, .y = 0, .w = 330, .h = 170 };
    const nowhere = tour.place(everywhere, cramped, 320, 150, &.{ .above, .below, .left, .right, .inside });
    try expectEqual(tour.Side.centred, nowhere.side);
}

test "a bubble whose control was scrolled away stays where it was, and in a window made smaller inside it" {
    const there = tour.place(.{ .x = 400, .y = 300, .w = 120, .h = 28 }, .{ .x = 0, .y = 40, .w = 1280, .h = 640 }, 304, 160, &.{});
    const stays = tour_place.stay(there.bubble, .{ .x = 0, .y = 40, .w = 1280, .h = 640 }, 304, 160);
    try expectEqual(there.bubble, stays.bubble);
    try expect(!stays.side.hasArrow());
    const small: Rect = .{ .x = 0, .y = 40, .w = 500, .h = 300 };
    try expect(small.contains(tour_place.stay(there.bubble, small, 304, 160).bubble, 0));
}

test "a bubble hangs under the title bar's caption and stands over the status strip, both outside the panes' room" {
    // The room starts under the title bar; the caption sits in the bar, at the
    // right.
    const panes: Rect = .{ .x = 2, .y = 38, .w = 1396, .h = 820 };
    const caption: Rect = .{ .x = 1120, .y = 6, .w = 180, .h = 26 };
    const placed = tour.place(caption, panes, width, 150, &.{});
    try expectEqual(tour.Side.below, placed.side);
    try expect(panes.contains(placed.bubble, 0.01));
    try expect(!placed.bubble.overlaps(caption));
    try expectEqual(caption.bottom() + tour_place.arrow_size, placed.bubble.y);
    // The arrow points at the caption, though the bubble is kept in the room.
    try expect(placed.tip_x >= caption.x and placed.tip_x <= caption.right());
}

/// The windows where a card of the chat waits: the panes' room, and the cards'
/// column in it.
const Waiting = struct { panes: Rect, cards: Rect, chat_box: Rect };
const waiting_windows = [_]Waiting{
    // 1280 x 720, the same at 175 %, and the smallest.
    .{ .panes = .{ .x = 2, .y = 38, .w = 1276, .h = 680 }, .cards = .{ .x = 14, .y = 100, .w = 358, .h = 500 }, .chat_box = .{ .x = 22, .y = 620, .w = 342, .h = 60 } },
    .{ .panes = .{ .x = 2, .y = 38, .w = 727, .h = 371 }, .cards = .{ .x = 14, .y = 90, .w = 296, .h = 210 }, .chat_box = .{ .x = 22, .y = 310, .w = 280, .h = 60 } },
    .{ .panes = .{ .x = 2, .y = 38, .w = 638, .h = 320 }, .cards = .{ .x = 14, .y = 90, .w = 294, .h = 160 }, .chat_box = .{ .x = 22, .y = 262, .w = 278, .h = 60 } },
};

test "while a card of the chat waits the bubble is right of it, whatever it is about" {
    for (waiting_windows) |window| {
        const free = tour_place.rightOf(window.cards, window.panes);
        const targets = [_]?Rect{
            null,
            window.chat_box,
            // The paperclip, the strip of steps with the clock, and the agent in
            // the title bar.
            .{ .x = window.chat_box.x + 4, .y = window.chat_box.bottom() - 28, .w = 28, .h = 28 },
            .{ .x = 2, .y = 40, .w = window.cards.right(), .h = 40 },
            .{ .x = window.cards.right() - 28, .y = 46, .w = 28, .h = 28 },
            .{ .x = window.panes.right() - 260, .y = 6, .w = 150, .h = 26 },
            // The picture, Play above it, and a row of a sheet over it.
            .{ .x = window.cards.right() + 14, .y = 84, .w = window.panes.right() - window.cards.right() - 14, .h = window.panes.bottom() - 84 },
            .{ .x = window.cards.right() + 90, .y = 46, .w = 28, .h = 28 },
            .{ .x = window.cards.right() + 40, .y = 150, .w = window.panes.right() - window.cards.right() - 60, .h = 48 },
        };
        for (targets, 0..) |target, index| {
            errdefer std.debug.print("{d} x {d}, target {d}\n", .{ window.panes.w, window.panes.h, index });
            const placed = tour.place(target, free, width, 170, &.{ .above, .right });
            // Within the pixel that the two may share.
            try expect(placed.bubble.x >= window.cards.right() - 1);
            try expect(window.panes.contains(placed.bubble, 0.01));
            // What it points at is what the arrow meets.
            const aim = target orelse continue;
            if (!placed.side.hasArrow()) continue;
            try expect(!placed.bubble.overlaps(aim));
            try expect(aim.contains(.{ .x = placed.tip_x, .y = placed.tip_y }, 0.01));
        }
        // The chat box is pointed at from beside it.
        const beside = tour.place(window.chat_box, free, width, 170, &.{ .right, .above });
        try expectEqual(tour.Side.right, beside.side);
        try expectEqual(window.chat_box.right(), beside.tip_x);
    }
}

test "a side whose arrow would miss its control is no side" {
    // Against the room's left edge: a bubble under it starts at the margin, and the
    // arrow stays off the bubble's round corner, so it would point beside a chip.
    const chip: Rect = .{ .x = 2, .y = 700, .w = 20, .h = 28 };
    const placed = tour.place(chip, room, width, 150, &.{.above});
    try expect(placed.side != .above);
    if (placed.side.hasArrow()) try expect(chip.contains(.{ .x = placed.tip_x, .y = placed.tip_y }, 0.01));
}

test "a control left of the free room has its bubble at its own height, and one that fills the room is covered at the bottom" {
    const free: Rect = .{ .x = 363, .y = 38, .w = 915, .h = 680 };
    const paperclip: Rect = .{ .x = 26, .y = 300, .w = 28, .h = 28 };
    const level = tour.place(paperclip, free, width, 150, &.{.above});
    try expectEqual(tour.Side.corner, level.side);
    try expectEqual(free.x + tour_place.edge_margin, level.bubble.x);
    try expectEqual(paperclip.centerY(), level.bubble.centerY());

    // The picture in the smallest window: its upper part stays in sight.
    const small: Rect = .{ .x = 299, .y = 38, .w = 341, .h = 320 };
    const whole: Rect = .{ .x = 322, .y = 84, .w = 314, .h = 272 };
    const low = tour.place(whole, small, width, 150, &.{ .inside, .left });
    try expectEqual(small.bottom() - tour_place.edge_margin, low.bubble.bottom());
    try expect(!low.side.hasArrow());
    // A row in the middle of a sheet there: at the end of the room that hides less.
    const upper = tour.place(.{ .x = 330, .y = 150, .w = 290, .h = 48 }, small, width, 190, &.{});
    try expectEqual(small.bottom() - tour_place.edge_margin, upper.bubble.bottom());
    const lower = tour.place(.{ .x = 330, .y = 196, .w = 290, .h = 48 }, small, width, 190, &.{});
    try expectEqual(small.y + tour_place.edge_margin, lower.bubble.y);
}

test "a block of settings with nearly room for the bubble beside it has it over its margin, not over its middle" {
    // Turbo mode, while a card of the chat waits.
    const window = waiting_windows[0];
    const free = tour_place.rightOf(window.cards, window.panes);
    const block: Rect = .{ .x = 661, .y = 241, .w = 542, .h = 371 };
    const placed = tour.place(block, free, width, 204, &.{});
    try expectEqual(tour.Side.edge, placed.side);
    try expect(!placed.side.hasArrow());
    try expect(!tour_place.hides(placed.bubble, block));
    try expect(placed.bubble.x >= window.cards.right() - 1);
    // Its words begin 14 px in.
    try expect(placed.bubble.right() <= block.x + 14);
    try expectEqual(block.centerY(), placed.bubble.centerY());
    // One that fills the room has no edge to spare.
    const whole = tour.place(.{ .x = 380, .y = 60, .w = 890, .h = 640 }, free, width, 204, &.{});
    try expectEqual(tour.Side.inside, whole.side);
}

test "a bubble hides a control when what it leaves is no more than a strip of it" {
    const row: Rect = .{ .x = 400, .y = 200, .w = 180, .h = 60 };
    const over: Rect = .{ .x = 300, .y = 100, .w = 304, .h = 130 };
    // Its lower half is in sight, 30 px of it, and then 20.
    try expect(!tour_place.hides(over, row));
    try expect(tour_place.hides(.{ .x = 300, .y = 100, .w = 304, .h = 140 }, row));
    // Beside it: 30 px of its width.
    try expect(!tour_place.hides(.{ .x = 246, .y = 100, .w = 304, .h = 200 }, row));
    try expect(!tour_place.hides(.{ .x = 0, .y = 0, .w = 300, .h = 100 }, row));
    // One that is small itself is seen whole or not.
    const key: Rect = .{ .x = 400, .y = 200, .w = 60, .h = 18 };
    try expect(tour_place.hides(over, key));
    try expect(!tour_place.hides(.{ .x = 300, .y = 218, .w = 304, .h = 130 }, key));
}

// ─── Memory ─────────────────────────────────────────────────────────────────

test "the tour starts for a person who never finished it, unless ZIGAME_TOUR says otherwise" {
    try expect(tour.shouldStart(false, null));
    try expect(!tour.shouldStart(true, null));
    try expect(!tour.shouldStart(false, "0"));
    try expect(tour.shouldStart(true, "1"));
    // Anything else is not an instruction.
    try expect(tour.shouldStart(false, "yes"));
    try expect(!tour.shouldStart(true, ""));
}

test "a first launch's tour waits, and comes at once in the scripted demo and with ZIGAME_TOUR=1" {
    const cases = [_]struct { done: bool, env: ?[]const u8, scripted: bool, opens: bool, waits: bool }{
        .{ .done = false, .env = null, .scripted = false, .opens = false, .waits = true },
        .{ .done = false, .env = null, .scripted = true, .opens = true, .waits = false },
        .{ .done = true, .env = "1", .scripted = false, .opens = true, .waits = false },
        .{ .done = false, .env = "0", .scripted = false, .opens = false, .waits = false },
        .{ .done = true, .env = null, .scripted = false, .opens = false, .waits = false },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        var walk: Tour = .{};
        tour.open(&walk, case.done, case.env, case.scripted);
        try expectEqual(case.opens, walk.isOpen());
        try expectEqual(case.waits, walk.due);
    }
}

test "the first launch's walk is the first tour from its second bubble on, with the caret in the chat box" {
    const first = tour_steps.firstLaunch();
    try expectEqual(tour_steps.basics().len - 1, first.len);
    for (first, tour_steps.basics()[1..]) |step, same| try expectEqualStrings(same.title, step.title);
    try expect(first[0].typing);
}

test "finishing or closing the tour is written to editor.json, and the next launch does not start it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const file = try std.fs.path.join(std.testing.allocator, &.{ buffer[0..length], settings.file_name });
    defer std.testing.allocator.free(file);

    // A file from before the tour existed: no `tour_done` at all.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = settings.file_name, .data = "{\"split_ratio\": 0.4}" });

    for ([_]tour.End{ .dismissed, .finished }) |how| {
        {
            var store = settings.Store.loadPath(std.testing.allocator, file);
            defer store.deinit();
            // First launch: it starts.
            var walk: Tour = .{};
            if (tour.shouldStart(store.current.tour_done, null)) walk.start();
            try expect(walk.isOpen());
            // Nothing is remembered while it is still up.
            try expect(!tour.remember(&walk, &store.current.tour_done));
            switch (how) {
                .dismissed => try expect(walk.press(.escape)),
                .finished => for (0..walk.count()) |_| walk.next(),
            }
            try expect(tour.remember(&walk, &store.current.tour_done));
            try expect(store.current.tour_done);
            // `deinit` saves, as the shell's does.
        }
        {
            var store = settings.Store.loadPath(std.testing.allocator, file);
            defer store.deinit();
            try expect(store.current.tour_done);
            try expect(!tour.shouldStart(store.current.tour_done, null));
            // The split the person dragged survived the write.
            try expectEqual(@as(f32, 0.4), store.current.split_ratio);
            // `/tour` still opens it; ending it again changes nothing on disk.
            var walk: Tour = .{};
            walk.start();
            walk.dismiss();
            try expect(!tour.remember(&walk, &store.current.tour_done));
        }
        // Back to "never seen it" for the second pass.
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = settings.file_name, .data = "{\"split_ratio\": 0.4, \"tour_done\": false}" });
    }
}
