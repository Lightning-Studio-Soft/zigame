//! The event ring: filtering, wrapping, truncation and the JSONL sink.
const std = @import("std");
const events = @import("events.zig");

const EventLog = events.EventLog;
const Kind = events.Kind;

test "events come back oldest first, filtered by kind, entity and frame" {
    var log = try EventLog.init(std.testing.allocator, 16);
    defer log.deinit(std.testing.allocator);

    log.record(.input, null, "", "{\"action\":\"right\"}");
    log.nextFrame();
    log.record(.spawn, 4, "Coin", "{}");
    log.record(.collision_begin, 4, "Coin", "{\"other\":7}");
    log.nextFrame();
    log.record(.destroy, 4, "Coin", "{}");
    log.record(.spawn, 9, "Enemy", "{}");

    var buffer: [16]events.Record = undefined;
    const all = log.collect(.{}, &buffer);
    try std.testing.expectEqual(@as(usize, 5), all.len);
    try std.testing.expectEqual(Kind.input, all[0].kind);
    try std.testing.expectEqual(Kind.spawn, all[4].kind);
    try std.testing.expectEqual(@as(u64, 0), all[0].frame);
    try std.testing.expectEqual(@as(u64, 2), all[4].frame);

    const spawns = log.collect(.{ .kind = .spawn }, &buffer);
    try std.testing.expectEqual(@as(usize, 2), spawns.len);
    try std.testing.expectEqualStrings("Coin", spawns[0].entityName());
    try std.testing.expectEqualStrings("Enemy", spawns[1].entityName());

    const about_coin = log.collect(.{ .entity = 4 }, &buffer);
    try std.testing.expectEqual(@as(usize, 3), about_coin.len);

    const recent = log.collect(.{ .since_frame = 2 }, &buffer);
    try std.testing.expectEqual(@as(usize, 2), recent.len);
    try std.testing.expectEqual(Kind.destroy, recent[0].kind);
}

test "max keeps the newest events, not the oldest" {
    var log = try EventLog.init(std.testing.allocator, 16);
    defer log.deinit(std.testing.allocator);
    for (0..8) |index| log.recordFmt(.script_event, null, "", "{{\"n\":{d}}}", .{index});

    var buffer: [4]events.Record = undefined;
    const last = log.collect(.{ .max = 4 }, &buffer);
    try std.testing.expectEqual(@as(usize, 4), last.len);
    try std.testing.expectEqualStrings("{\"n\":4}", last[0].detail());
    try std.testing.expectEqualStrings("{\"n\":7}", last[3].detail());
}

test "the ring drops the oldest and seq still counts every event" {
    var log = try EventLog.init(std.testing.allocator, 4);
    defer log.deinit(std.testing.allocator);
    for (0..10) |index| log.recordFmt(.input, null, "", "{{\"n\":{d}}}", .{index});

    var buffer: [8]events.Record = undefined;
    const kept = log.collect(.{}, &buffer);
    try std.testing.expectEqual(@as(usize, 4), kept.len);
    try std.testing.expectEqualStrings("{\"n\":6}", kept[0].detail());
    // The reader can see that six events were lost.
    try std.testing.expectEqual(@as(u64, 6), kept[0].seq);
    try std.testing.expectEqual(@as(u64, 10), log.total);
}

test "a record is found by its number until the ring drops it, before and after a reset" {
    var log = try EventLog.init(std.testing.allocator, 4);
    defer log.deinit(std.testing.allocator);
    try std.testing.expect(log.bySeq(0) == null);
    for ([_][]const u8{ "a", "b", "c", "d", "e", "f" }) |name| log.record(.spawn, 1, name, "{}");
    // Six recorded, the newest four kept.
    try std.testing.expect(log.bySeq(1) == null);
    try std.testing.expectEqualStrings("c", log.bySeq(2).?.entityName());
    try std.testing.expectEqualStrings("f", log.bySeq(5).?.entityName());
    try std.testing.expect(log.bySeq(6) == null);
    // Numbers go on after a reset; the rows from before it are gone.
    log.reset();
    try std.testing.expect(log.bySeq(5) == null);
    log.record(.spawn, 1, "g", "{}");
    try std.testing.expectEqualStrings("g", log.bySeq(6).?.entityName());
    try std.testing.expect(log.bySeq(5) == null);
}

test "an over-long detail becomes an empty object rather than broken JSON" {
    var log = try EventLog.init(std.testing.allocator, 4);
    defer log.deinit(std.testing.allocator);
    const long: [events.max_detail_len + 40]u8 = @splat('x');
    log.record(.script_error, 1, "Player", &long);
    var buffer: [1]events.Record = undefined;
    const kept = log.collect(.{}, &buffer);
    try std.testing.expectEqualStrings("{}", kept[0].detail());
}

test "a long entity name is cut to the record's buffer" {
    var log = try EventLog.init(std.testing.allocator, 4);
    defer log.deinit(std.testing.allocator);
    const long: [80]u8 = @splat('n');
    log.record(.spawn, 3, &long, "{}");
    var buffer: [1]events.Record = undefined;
    const kept = log.collect(.{}, &buffer);
    try std.testing.expectEqual(events.max_name_len, kept[0].entityName().len);
}

test "reset forgets everything and restarts the frame counter" {
    var log = try EventLog.init(std.testing.allocator, 8);
    defer log.deinit(std.testing.allocator);
    log.nextFrame();
    log.nextFrame();
    log.record(.play_state, null, "", "{\"state\":\"playing\"}");
    log.reset();
    try std.testing.expectEqual(@as(u64, 0), log.frame);
    var buffer: [8]events.Record = undefined;
    try std.testing.expectEqual(@as(usize, 0), log.collect(.{}, &buffer).len);
}

const Collector = struct {
    lines: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,

    fn sink(self: *Collector) events.Sink {
        return .{ .ctx = self, .write = write };
    }

    fn write(ctx: *anyopaque, line: []const u8) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        self.lines.appendSlice(self.allocator, line) catch {};
    }
};

test "the trace sink writes one JSON line per event" {
    var collector = Collector{ .allocator = std.testing.allocator };
    defer collector.lines.deinit(std.testing.allocator);
    var log = try EventLog.init(std.testing.allocator, 8);
    defer log.deinit(std.testing.allocator);
    log.sink = collector.sink();

    log.record(.collision_begin, 5, "Ball", "{\"other\":2,\"normal\":[0,1,0]}");
    log.nextFrame();
    log.record(.destroy, 5, "Ball", "{}");

    var lines = std.mem.tokenizeScalar(u8, collector.lines.items, '\n');
    const first = lines.next().?;
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, first, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("collision_begin", parsed.value.object.get("kind").?.string);
    try std.testing.expectEqual(@as(i64, 5), parsed.value.object.get("entity").?.integer);
    try std.testing.expectEqualStrings("Ball", parsed.value.object.get("name").?.string);
    try std.testing.expectEqual(@as(i64, 2), parsed.value.object.get("detail").?.object.get("other").?.integer);

    const second = lines.next().?;
    var parsed_second = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, second, .{});
    defer parsed_second.deinit();
    try std.testing.expectEqual(@as(i64, 1), parsed_second.value.object.get("frame").?.integer);
    try std.testing.expect(lines.next() == null);
}

test "kind names round-trip through the filter spelling" {
    inline for (@typeInfo(Kind).@"enum".field_names) |field_name| {
        const kind = @field(Kind, field_name);
        try std.testing.expectEqual(kind, Kind.parse(kind.name()).?);
    }
    try std.testing.expect(Kind.parse("not_a_kind") == null);
}

test "an event about no entity reports a null id" {
    var log = try EventLog.init(std.testing.allocator, 4);
    defer log.deinit(std.testing.allocator);
    log.record(.scene_load, null, "", "{}");
    var buffer: [1]events.Record = undefined;
    const kept = log.collect(.{}, &buffer);
    try std.testing.expect(kept[0].entityId() == null);
    try std.testing.expectEqualStrings("", kept[0].entityName());
}
