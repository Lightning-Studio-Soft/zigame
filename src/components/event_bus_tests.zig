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
