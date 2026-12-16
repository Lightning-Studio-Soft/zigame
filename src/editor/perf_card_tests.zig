//! The perf warning card as data: what it says, what Fix it sends, and the
//! feed that keeps one warning to one card.
//! Pure — no dvui, no session.
const std = @import("std");
const harness_cards = @import("harness_cards.zig");
const conversation = @import("conversation.zig");
const perf = @import("../harness/perf.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn slowTower(seq: u64) perf.Warning {
    var warning = perf.Warning{
        .seq = seq,
        .verdict = .{ .system = .scripts, .over = 45, .window = 45, .frame_ms = 20.04, .system_ms = 20.0, .budget_ms = 16.6, .script_entity = 12, .script_ms = 19.9, .frame = 44 },
        .entity = 12,
    };
    warning.setName("Tower");
    warning.setDetail("scripts/slow.lua · 19.9 ms a frame");
    return warning;
}

test "the card says the breach, names the offender and carries a repro prompt" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const warning = slowTower(3);
    const card = try harness_cards.buildPerfWarning(arena_state.allocator(), &warning);
    try expectEqual(@as(u64, 3), card.seq);
    try expectEqualStrings("scripts", card.system);
    try expectEqual(@as(?perf.Entity, 12), card.entity);
    try expectEqualStrings("Tower", card.entity_name);
    try expectEqualStrings("scripts went over the 16.6 ms budget on 45 of the last 45 frames (20.0 ms a frame, scripts 20.0 ms)", card.headline);
    try expectEqualStrings("Tower · scripts/slow.lua · 19.9 ms a frame", card.offender);
    try expectEqual(@as(u64, 44), card.frame);
    try expect(std.mem.startsWith(u8, card.prompt, "The game went over its frame budget:\n```\n"));
    try expect(std.mem.indexOf(u8, card.prompt, "slowest: Tower · scripts/slow.lua · 19.9 ms a frame (entity 12)") != null);
    try expect(std.mem.indexOf(u8, card.prompt, "at frame 44") != null);
    try expect(std.mem.indexOf(u8, card.prompt, "read the script it names") != null);
    try expect(std.mem.indexOf(u8, card.prompt, "get_perf") != null);
}

test "a warning that names no entity still makes a card, with no Select" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var warning = perf.Warning{ .seq = 1, .verdict = .{ .system = .physics, .over = 50, .window = 60, .frame_ms = 25, .system_ms = 22, .budget_ms = 16.6 } };
    warning.setDetail("412 rigid bodies");
    const card = try harness_cards.buildPerfWarning(arena_state.allocator(), &warning);
    try expect(card.entity == null);
    try expectEqualStrings("412 rigid bodies", card.offender);
    try expect(std.mem.indexOf(u8, card.prompt, "(entity") == null);
    try expect(std.mem.indexOf(u8, card.prompt, "read the script") == null);
}

test "one warning is one card, however often the feed is polled" {
    var convo = conversation.Conversation.init(allocator);
    defer convo.deinit();
    var feed = conversation.PerfWarningFeed{};
    const first = [_]perf.Warning{slowTower(1)};
    for (0..5) |_| try feed.poll(&convo, &first);
    try expectEqual(@as(usize, 1), convo.count());
    try expect(convo.perfWarningAt(0) != null);

    // A Stop cleared the session's list; the next play's warning is newer by
    // its number, so it is a second card and never mistaken for the first.
    try feed.poll(&convo, &.{});
    try expectEqual(@as(usize, 1), convo.count());
    const second = [_]perf.Warning{slowTower(2)};
    try feed.poll(&convo, &second);
    try expectEqual(@as(usize, 2), convo.count());
    // …and an older one never comes back.
    try feed.poll(&convo, &first);
    try expectEqual(@as(usize, 2), convo.count());
}
