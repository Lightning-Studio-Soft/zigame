//! `play_look`'s answer in words (`play_look_report.zig`): one line a moment and what was
//! asked for under it, the failure first, and short however much a drive holds.
const std = @import("std");
const api = @import("api.zig");
const report = @import("play_look_report.zig");

const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

fn words(buffer: []u8, result: api.PlayLookResult, budget: usize) ![]const u8 {
    var out: std.Io.Writer = .fixed(buffer);
    try report.writeText(&out, &result, budget);
    return out.buffered();
}

const rows = [_]api.PlayLookRow{
    .{
        .name = "take-off",
        .frame = 90,
        .stepped = 90,
        .until = "jumped",
        .until_met = true,
        .events = &.{ .{ .what = "jumped", .count = 1, .frame = 90 }, .{ .what = "score = 3", .count = 3, .frame = 12 } },
        .reads = &.{.{ .what = "Hero.Transform.position", .value = "[1, 2, 3]" }},
        .perf = .{ .ms_per_frame = 0.133, .worst_frame_ms = 1.8, .draw_calls = 6, .triangles = 7274, .entities = 489 },
        .pictures = &.{.{ .camera = "game", .path = "shots/a-1.png" }},
    },
    .{ .name = "", .frame = 115, .stepped = 25, .until = "landed", .until_met = false, .perf = .{ .ms_per_frame = 0.5, .worst_frame_ms = 1.8, .entities = 489 }, .logs = &.{.{ .level = "error", .text = "hero.lua:3: no such clip", .count = 25 }} },
};

test "play_look's report is a line a moment, with what it was asked for under it" {
    var buffer: [2048]u8 = undefined;
    const result = api.PlayLookResult{ .arena = undefined, .rows = &rows, .asked = 2, .play_state = .stopped };
    try expectEqualStrings(
        \\2 of 2 moments, frame 0 to 115; the game is now stopped.
        \\1 take-off: frame 90 (+90), jumped happened; jumped, score = 3 x3
        \\  Hero.Transform.position = [1, 2, 3]
        \\  0.13 ms a frame (worst 1.80), 6 draw calls, 7274 triangles, 489 entities
        \\2: frame 115 (+25), landed did NOT happen
        \\  0.50 ms a frame (worst 1.80), 489 entities
        \\  [error] hero.lua:3: no such clip (x25)
        \\
    , try words(&buffer, result, 0));
}

test "play_look's report says first which moment failed, and why nothing ran" {
    var buffer: [2048]u8 = undefined;
    const half = api.PlayLookResult{ .arena = undefined, .rows = &rows, .asked = 5, .play_state = .paused, .failed = 1, .problem = "no such key" };
    try expect(std.mem.startsWith(u8, try words(&buffer, half, 0), "Moment 2 of 5 FAILED: no such key. The ones after it were not played. 2 of 5 moments"));
    const none = api.PlayLookResult{ .arena = undefined, .asked = 1, .problem = "no camera called \"Tower\"" };
    try expectEqualStrings("Nothing was played: no camera called \"Tower\".\n", try words(&buffer, none, 0));
}

test "play_look's report stays short when every moment holds as much as it can" {
    const long: [600]u8 = @splat('x');
    var events: [30]api.PlayLookEvent = @splat(.{ .what = "trigger_enter Player + Coin", .count = 7, .frame = 3 });
    var reads: [12]api.PlayLookRead = @splat(.{ .what = "Player.Transform", .value = &long });
    var logs: [12]api.PlayLookLog = @splat(.{ .level = "error", .text = &long, .count = 2 });
    var full: [api.max_look_moments]api.PlayLookRow = @splat(.{ .name = "", .frame = 1, .stepped = 1, .events = &events, .reads = &reads, .logs = &logs });
    const buffer = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(buffer);
    const result = api.PlayLookResult{ .arena = undefined, .rows = &full, .asked = full.len, .play_state = .stopped };
    const said = try words(buffer, result, 3000);
    // The first moment is whole however big it is (12 values and 3 lines); the rest are a line.
    const rest = said[std.mem.indexOf(u8, said, "\n2: frame 1").?..];
    try expect(rest.len < 3000);
    // Every moment has its line all the same.
    try expect(std.mem.indexOf(u8, said, "\n24: frame 1 (+1); 30 different events; 12 different warnings and errors (logs)\n") != null);
    try expect(std.mem.indexOf(u8, said, "left out") != null);
}
