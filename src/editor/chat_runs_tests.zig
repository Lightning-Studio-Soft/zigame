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
