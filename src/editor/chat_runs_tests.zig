//! Calls to one tool in a row fold into one card (`chat_runs.zig`): which
//! entries a run holds, what its card says, and that a different tool, or
//! anything else, between two calls starts a new run.
const std = @import("std");
const chat_runs = @import("chat_runs.zig");
const conversation = @import("conversation.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Every call may fold.
const AllFold = struct {
    pub fn folds(_: AllFold, _: usize) bool {
        return true;
    }
};

fn call(raw_name: []const u8, details: []const u8, status: conversation.ToolStatus) conversation.Entry {
    return .{ .tool = .{ .name = raw_name, .raw_name = raw_name, .summary = "Gem", .status = status, .details = details } };
}

test "five hundred calls to one tool in a row are one run, and a different tool between them starts another" {
    var entries: std.ArrayListUnmanaged(conversation.Entry) = .empty;
    defer entries.deinit(allocator);
    var details: [500][64]u8 = undefined;
    for (0..500) |index| {
        // 140 entities, each set about three times or four.
        const text = try std.fmt.bufPrint(&details[index], "{{\n  \"entity\": {d},\n  \"component\": \"Transform\"\n}}", .{index % 140});
        try entries.append(allocator, call("zigame__set_component", text, .ok));
    }
    try entries.append(allocator, call("zigame__get_entity", "{\"entity\": 1}", .ok));
    try entries.append(allocator, call("zigame__set_component", "{\"entity\": 2}", .running));
    try entries.append(allocator, call("zigame__set_component", "{\"entity\": 3}", .running));
    var runs: chat_runs.Runs = .{};
    defer runs.deinit(allocator);
    try runs.sync(allocator, entries.items, AllFold{});

    const first = runs.runAt(0).?;
    try expectEqual(@as(usize, 500), first.count);
    for (1..500) |index| try expect(runs.hidden(index));
    try expect(!runs.hidden(0));
    // The other tool stands alone; the calls after it are a run of their own.
    try expect(runs.runAt(500) == null);
    try expect(!runs.hidden(500));
    try expectEqual(@as(usize, 2), runs.runAt(501).?.count);
    try expect(runs.hidden(502));

    const tally = runs.tally(allocator, entries.items, first);
    try expectEqual(@as(usize, 140), tally.entities);
    try expectEqual(conversation.ToolStatus.ok, tally.status);
    var title_buffer: [64]u8 = undefined;
    var summary_buffer: [64]u8 = undefined;
    try expectEqualStrings("zigame__set_component \u{d7}500", chat_runs.title(entries.items[0].tool.raw_name, first.count, &title_buffer));
    try expectEqualStrings("140 entities", chat_runs.summary(tally, "Gem", &summary_buffer));
    // The newest call still runs: the card works.
    try expectEqual(conversation.ToolStatus.running, runs.tally(allocator, entries.items, runs.runAt(501).?).status);

    // Opened, every call has a row again; closed, they fold back.
    try runs.toggle(allocator, 0);
    try expect(!runs.hidden(250));
    try runs.toggle(allocator, 0);
    try expect(runs.hidden(250));
}

test "a run's dot is its worst call once none runs, and the failures are counted" {
    var entries = [_]conversation.Entry{
        call("Read", "{}", .ok),
        call("Read", "{}", .failed),
        call("Read", "{}", .denied),
        call("Read", "{}", .ok),
    };
    var runs: chat_runs.Runs = .{};
    defer runs.deinit(allocator);
    try runs.sync(allocator, &entries, AllFold{});
    const tally = runs.tally(allocator, &entries, runs.runAt(0).?);
    try expectEqual(conversation.ToolStatus.failed, tally.status);
    try expectEqual(@as(usize, 1), tally.failed);
    try expectEqual(@as(usize, 0), tally.entities);
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("Gem \u{b7} 1 failed", chat_runs.summary(tally, "Gem", &buffer));
}

test "a reply between two calls to one tool keeps them apart, and a single call is no run" {
    var entries = [_]conversation.Entry{
        call("Read", "{}", .ok),
        .{ .system = .{ .text = "a line" } },
        call("Read", "{}", .ok),
    };
    var runs: chat_runs.Runs = .{};
    defer runs.deinit(allocator);
    try runs.sync(allocator, &entries, AllFold{});
    try expect(runs.runAt(0) == null);
    try expect(runs.runAt(2) == null);
    try expect(!runs.hidden(2));
}

test "a run's entities are read once per call as it grows, and a cleared chat starts over" {
    var entries: std.ArrayListUnmanaged(conversation.Entry) = .empty;
    defer entries.deinit(allocator);
    try entries.append(allocator, call("zigame__get_entity", "{\"entity\": \"Fox\"}", .ok));
    try entries.append(allocator, call("zigame__get_entity", "{\"entity\": \"Gem 1\"}", .ok));
    var runs: chat_runs.Runs = .{};
    defer runs.deinit(allocator);
    try runs.sync(allocator, entries.items, AllFold{});
    try expectEqual(@as(usize, 2), runs.tally(allocator, entries.items, runs.runAt(0).?).entities);
    try entries.append(allocator, call("zigame__get_entity", "{\"entity\": \"Fox\"}", .ok));
    try runs.sync(allocator, entries.items, AllFold{});
    try expectEqual(@as(usize, 2), runs.tally(allocator, entries.items, runs.runAt(0).?).entities);
    try runs.toggle(allocator, 0);
    entries.clearRetainingCapacity();
    try runs.sync(allocator, entries.items, AllFold{});
    try expect(!runs.isOpen(0));
}

test "an entity is named by a string or a number, and a call that names none counts nothing" {
    try expect(chat_runs.entityKey("{\"entity\": \"Fox\"}") != null);
    try expectEqual(chat_runs.entityKey("{\"entity\":\"Fox\"}"), chat_runs.entityKey("{\n  \"entity\": \"Fox\",\n  \"x\": 1\n}"));
    try expectEqual(chat_runs.entityKey("{\"entity\": 12}"), chat_runs.entityKey("{\"entity\":12,\"component\":\"Light\"}"));
    try expect(chat_runs.entityKey("{\"entity\": 12}") != chat_runs.entityKey("{\"entity\": 13}"));
    try expect(chat_runs.entityKey("{\"name\": \"Gem\"}") == null);
    try expect(chat_runs.entityKey("{\"entity\": \"unterminated") == null);
}

const shot: conversation.Entry = .{ .screenshot = .{ .caption = "a.png", .image = undefined } };

test "a turn that steps and looks fifteen times is one card and one strip" {
    var entries: std.ArrayListUnmanaged(conversation.Entry) = .empty;
    defer entries.deinit(allocator);
    var runs: chat_runs.Runs = .{};
    defer runs.deinit(allocator);
    var rows_before: usize = 0;
    for (0..15) |turn| {
        for ([_][]const u8{ "step", "screenshot" }) |name| {
            try entries.append(allocator, call(name, "{}", .ok));
            try runs.sync(allocator, entries.items, AllFold{});
        }
        try entries.append(allocator, shot);
        try runs.sync(allocator, entries.items, AllFold{});
        // As it grows: the card, then the strip under it, and no row after that.
        var rows: usize = 0;
        for (0..entries.items.len) |index| rows += @intFromBool(!runs.hidden(index));
        try expectEqual(@as(usize, 2), rows);
        try expect(rows >= rows_before);
        rows_before = rows;
        try expectEqual(@as(usize, turn), runs.changed(2).?);
        try expect(runs.changed(2) == null);
    }
    const card = runs.runAt(0).?;
    try expectEqual(@as(usize, 30), card.count);
    const strip = runs.stripAt(2).?;
    try expectEqual(@as(usize, 15), strip.count);
    try expect(runs.stripAt(0) == null and runs.runAt(2) == null);
    var pictures: usize = 0;
    var member: ?usize = strip.first;
    while (member) |index| : (member = runs.next(strip, index)) {
        try expect(entries.items[index] == .screenshot);
        pictures += 1;
    }
    try expectEqual(@as(usize, 15), pictures);

    const tally = runs.tally(allocator, entries.items, card);
    try expect(tally.mixed);
    try expectEqual(conversation.ToolStatus.ok, tally.status);
    var buffer: [128]u8 = undefined;
    try expectEqualStrings("step \u{d7}15, screenshot \u{d7}15", runs.parts(entries.items, card, &buffer));

    // Opened, every call has its row and its own picture under it.
    try runs.toggle(allocator, 0);
    try runs.sync(allocator, entries.items, AllFold{});
    for (0..entries.items.len) |index| try expect(!runs.hidden(index));
    try expect(runs.stripAt(2) == null);
    try runs.toggle(allocator, 0);
    try runs.sync(allocator, entries.items, AllFold{});
    try expectEqual(@as(usize, 15), runs.stripAt(2).?.count);
}

test "calls sent together and their pictures after them are a card and a strip, and the next reply's go on with both" {
    const entries = [_]conversation.Entry{
        call("play", "{}", .ok),              call("screenshot", "{}", .ok), call("step", "{}", .ok), call("screenshot", "{}", .failed), call("get_perf", "{}", .ok),
        shot,                                 shot,                          call("step", "{}", .ok), call("screenshot", "{}", .ok),     shot,
        // Words of the agent's end both.
        .{ .system = .{ .text = "a line" } }, shot,                          call("step", "{}", .ok), shot,
    };
    var runs: chat_runs.Runs = .{};
    defer runs.deinit(allocator);
    try runs.sync(allocator, &entries, AllFold{});
    try expectEqual(@as(usize, 7), runs.runAt(0).?.count);
    try expectEqual(@as(usize, 1), runs.tally(allocator, &entries, runs.runAt(0).?).failed);
    try expectEqual(@as(usize, 3), runs.stripAt(5).?.count);
    try expect(runs.hidden(9));
    // A picture, a call with a row of its own, a picture: apart.
    try expect(!runs.hidden(11) and !runs.hidden(12) and !runs.hidden(13));
    try expect(runs.stripAt(11) == null);
}

test "pictures from several calls to one other tool are a strip too, and a call that changes the project never joins a playtest" {
    const entries = [_]conversation.Entry{
        call("Read", "{}", .ok), shot,                             call("Read", "{}", .ok), shot,
        call("step", "{}", .ok), call("set_component", "{}", .ok), call("step", "{}", .ok),
    };
    var runs: chat_runs.Runs = .{};
    defer runs.deinit(allocator);
    try runs.sync(allocator, &entries, AllFold{});
    try expectEqual(@as(usize, 2), runs.runAt(0).?.count);
    try expect(!runs.tally(allocator, &entries, runs.runAt(0).?).mixed);
    try expectEqual(@as(usize, 2), runs.stripAt(1).?.count);
    for (4..7) |index| try expect(!runs.hidden(index) and runs.runAt(index) == null);
}
