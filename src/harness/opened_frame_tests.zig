//! Tests for `opened_frame.zig`: a frame opened says what it took against the
//! usual, what happened in it, and where its time went.
const std = @import("std");
const report = @import("frame_report.zig");

const testing = std.testing;

fn expectText(expected: []const u8, opened: *const report.Opened) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const found = try report.ofFrame(arena, opened);
    var out: std.Io.Writer.Allocating = .init(arena);
    try report.writeText(&out.writer, &found);
    try testing.expectEqualStrings(expected, out.written());
}

test "an opened frame says what happened in it, and where its time went" {
    try expectText(
        \\Frame 5210, 12 seconds ago, took 84.2 ms on the CPU, where 7.0 is usual.
        \\What happened: scenes/level2.json was loaded and 14 shaders were made.
        \\Next: Open scenes/level2.json behind a fade.
        \\
        \\CPU 84.2 ms
        \\    60.0  render
        \\     4.1  scripts
        \\
        \\GPU not timed
        \\
    , &.{
        .number = 5210,
        .seconds_ago = 12.3,
        .cpu_ms = 84.2,
        .usual_ms = 7,
        .budget_ms = 16.6,
        .systems = &.{ .{ .system = .scripts, .ms = 4.1 }, .{ .system = .render, .ms = 60 } },
        .hitch = .{
            .frame = 5210,
            .ms = 84.2,
            .usual_ms = 7,
            .cause = "scenes/level2.json was loaded and 14 shaders were made",
            .next = "Open scenes/level2.json behind a fade.",
        },
    });
}

test "the first frame of all is held against none, and one beside the slowest says which that is" {
    const start: report.Hitch = .{
        .frame = 11,
        .ms = 130.2,
        .usual_ms = 0,
        .at_start = true,
        .cause = "Play began, and other programs had the processor for 126.4 ms of it",
        .next = "Nothing: the first frame makes what every later one has.",
    };
    try expectText(
        \\Frame 5, 31 seconds ago, took 124.8 ms on the CPU.
        \\It goes with frame 11, which took 130.2 ms: Play began, and other programs had the processor for 126.4 ms of it.
        \\Next: Nothing: the first frame makes what every later one has.
        \\
        \\CPU 124.8 ms
        \\    79.9  scripts
        \\
        \\GPU not timed
        \\
    , &.{
        .number = 5,
        .seconds_ago = 31,
        .cpu_ms = 124.8,
        .usual_ms = 0,
        .budget_ms = 16.6,
        .systems = &.{.{ .system = .scripts, .ms = 79.9 }},
        .hitch = start,
    });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const said = try @import("frame_history_words.zig").hitchWhat(arena_state.allocator(), &start);
    try testing.expectEqualStrings("Frame 11 took 130.2 ms: Play began, and other programs had the processor for 126.4 ms of it.", said);
}

test "an opened frame's system is told with all that ran in its time" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var opened: report.Opened = .{
        .number = 90,
        .cpu_ms = 32,
        .usual_ms = 31,
        .budget_ms = 16.6,
        .systems = &.{.{ .system = .behaviours, .ms = 30 }},
        .parts = .initMany(&.{ .fights, .cloth }),
    };
    const with = try report.ofFrame(arena_state.allocator(), &opened);
    try testing.expectEqualStrings("The most of it went to the built-in behaviours and the fights: 30.0 ms.", with.culprit().?.what);
    opened.parts = .empty;
    const alone = try report.ofFrame(arena_state.allocator(), &opened);
    try testing.expectEqualStrings("The most of it went to the built-in behaviours: 30.0 ms.", alone.culprit().?.what);
}

test "an opened frame like the others says so, and what most of it went to" {
    try expectText(
        \\Frame 90 took 9.0 ms on the GPU, about as long as most.
        \\The most of it went to the scripts: 3.2 ms.
        \\Nothing has to be done.
        \\
        \\CPU 4.0 ms
        \\     3.2  scripts
        \\
        \\GPU 9.0 ms
        \\
    , &.{
        .number = 90,
        .cpu_ms = 4,
        .gpu_ms = 9,
        .usual_ms = 8.5,
        .budget_ms = 16.6,
        .systems = &.{.{ .system = .scripts, .ms = 3.2 }},
    });
}
