//! Tests for the event bus: the two queues, the frame boundary, and the caps.
const std = @import("std");
const event_bus = @import("event_bus.zig");

const Bus = event_bus.Bus;
const Event = event_bus.Event;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "an event names itself: the custom name, else its kind" {
    var plain = Event{ .kind = .timer };
    try expectEqualStrings("timer", plain.topic());
    try expectEqualStrings("", plain.name());
    plain.setName("gate:reached");
    try expectEqualStrings("gate:reached", plain.topic());
}

test "a name longer than the buffer is cut, not smeared" {
    var event = Event{};
    var long_name: [64]u8 = @splat('x');
    event.setName(&long_name);
    try expectEqual(event_bus.max_name_len, event.name().len);
    // Between two letters: the trace writes a name that ends with half of one as a list of numbers.
    event.setName("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\u{e9}tape");
    try expectEqualStrings("xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", event.name());
    event.setName("short");
    try expectEqualStrings("short", event.name());
}

test "what is emitted this frame is drained this frame; what a reaction emits waits" {
    var bus = Bus.init(std.testing.allocator);
    defer bus.deinit();

    bus.beginFrame();
    bus.emitAbout(.timer, 1, event_bus.null_entity, 0);
    try expectEqual(@as(usize, 1), bus.events().len);

    // A reaction emitting during the drain lands on the NEXT frame, so a row
    // that emits the event it reacts to costs a frame per hop instead of
    // hanging the tick.
    bus.emitNextFrame(.{ .kind = .custom, .source = 1 });
    try expectEqual(@as(usize, 1), bus.events().len);

    bus.beginFrame();
    try expectEqual(@as(usize, 1), bus.events().len);
    try expectEqual(event_bus.Kind.custom, bus.events()[0].kind);

    bus.beginFrame();
    try expectEqual(@as(usize, 0), bus.events().len);
}

test "a runaway emitter drops events instead of growing without bound" {
    var bus = Bus.init(std.testing.allocator);
    defer bus.deinit();
    bus.beginFrame();
    for (0..event_bus.max_events_per_frame + 50) |_| bus.emitAbout(.timer, 1, event_bus.null_entity, 0);
    try expectEqual(event_bus.max_events_per_frame, bus.events().len);
    try expectEqual(@as(u32, 50), bus.dropped);
    bus.clear();
    try expectEqual(@as(usize, 0), bus.events().len);
    try expectEqual(@as(u32, 0), bus.dropped);
}

test "every kind spells its own name, and parses back" {
    for (std.enums.values(event_bus.Kind)) |kind| {
        try expectEqual(kind, event_bus.Kind.parse(kind.eventName()).?);
    }
    try expect(event_bus.Kind.parse("not_an_event") == null);
}

test "what an action writes is an event of its own, and so is what is written after it was answered" {
    var bus = Bus.init(std.testing.allocator);
    defer bus.deinit();
    bus.noteWritten("score", 4, 1);
    bus.noteWritten("score", 4, 2);
    // An action's handler, which writes it twice.
    bus.action_from = bus.waiting().len;
    bus.noteWritten("score", 4, 5);
    bus.noteWritten("score", 4, 6);
    bus.action_from = 0;
    bus.next.items[1].answered = true;
    bus.noteWritten("score", 4, 7);
    bus.noteWritten("score", 4, 8);
    // A guess and the host's own are two as well.
    bus.predicting = true;
    bus.noteWritten("score", 4, 9);
    var numbers: [4]f64 = undefined;
    try expectEqual(numbers.len, bus.waiting().len);
    for (bus.waiting(), &numbers) |*event, *number| number.* = event.number;
    try expectEqual([4]f64{ 2, 6, 8, 9 }, numbers);
}

test "a variable written after the drain waits for the next frame, once however often it was written, and a copy of what waits can be put back" {
    var bus = Bus.init(std.testing.allocator);
    defer bus.deinit();
    bus.beginFrame();
    // `emit` after the drain is thrown away; this is not.
    for (0..event_bus.max_events_per_frame * 2) |index| bus.noteWritten("score", 4, @floatFromInt(index));
    bus.noteWritten("lives", 4, 3);
    // A reaction row's own change of the same variable is an event of its own.
    var row = Event{ .kind = .variable, .source = 4, .number = 7 };
    row.setName("score");
    bus.emitNextFrame(row);
    try expectEqual(@as(usize, 0), bus.events().len);
    try expectEqual(@as(usize, 3), bus.waiting().len);
    try expectEqual(@as(u32, 0), bus.dropped);

    const saved = try std.testing.allocator.dupe(Event, bus.waiting());
    defer std.testing.allocator.free(saved);
    for (0..2) |_| {
        bus.beginFrame();
        try expectEqual(@as(usize, 3), bus.events().len);
        try expectEqualStrings("score", bus.events()[0].name());
        try expectEqual(@as(f64, event_bus.max_events_per_frame * 2 - 1), bus.events()[0].number);
        try expect(bus.events()[0].written);
        try expectEqualStrings("lives", bus.events()[1].name());
        bus.emitNextFrame(.{ .kind = .timer });
        try bus.restoreWaiting(saved);
        try expectEqual(@as(usize, 0), bus.events().len);
    }
}
