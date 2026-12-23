//! The edit trail on its own (`edit_trail.zig`): what an entry holds, how
//! repeats fold, what the agent is told and when, the agent's windows, the
//! bound, and the file read back.
const std = @import("std");
const edit_trail = @import("edit_trail.zig");

const EditTrail = edit_trail.EditTrail;
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

fn newTrail() !*EditTrail {
    const trail = try testing.allocator.create(EditTrail);
    trail.* = .{};
    return trail;
}

test "edit trail: a field write and the caption the editor writes for it are one entry, and a slider's repeats fold into it" {
    const trail = try newTrail();
    defer testing.allocator.destroy(trail);
    // A slider dragged over three frames: three writes, three captions.
    trail.recordPerson(1000, .{ .key = 7, .entity = 4, .name = "Coin", .component = "Pickup", .field = "value", .old = "5", .new = "6" });
    trail.recordPerson(1000, .{ .caption = "Set Coin Pickup.value to 6", .key = 7 });
    trail.recordPerson(1016, .{ .key = 7, .entity = 4, .name = "Coin", .component = "Pickup", .field = "value", .old = "6", .new = "8" });
    trail.recordPerson(1016, .{ .caption = "Set Coin Pickup.value to 8", .key = 7 });
    trail.recordPerson(1032, .{ .key = 7, .entity = 4, .name = "Coin", .component = "Pickup", .field = "value", .old = "8", .new = "10" });
    trail.recordPerson(1032, .{ .caption = "Set Coin Pickup.value to 10", .key = 7 });
    try expectEqual(@as(usize, 1), trail.len);
    const entry = trail.ring[0];
    try expectEqualStrings("5", entry.old.get());
    try expectEqualStrings("10", entry.new.get());
    try expectEqualStrings("Set Coin Pickup.value to 10", entry.caption.get());
    try expectEqual(@as(i64, 1032), entry.at_ms);
    try expect(!entry.awaiting_caption);

    // A caption with no key is an edit of its own, every time.
    trail.recordPerson(2000, .{ .caption = "Deleted 2 entities" });
    trail.recordPerson(2001, .{ .caption = "Deleted 2 entities" });
    try expectEqual(@as(usize, 3), trail.len);
    // A gizmo drag: the structured write (key 0) waits for its caption.
    trail.recordPerson(3000, .{ .entity = 2, .name = "Player", .component = "Transform", .field = "position", .old = "(0, 0, 0)", .new = "(3, 0, 1)" });
    trail.recordPerson(3000, .{ .caption = "Moved Player by (3.00, 0.00, 1.00)" });
    try expectEqual(@as(usize, 4), trail.len);
}

test "edit trail: the note says what the person changed since the agent was last told, once, and then only what is new" {
    const trail = try newTrail();
    defer testing.allocator.destroy(trail);
    const allocator = testing.allocator;
    try expect(!trail.hasUntold());
    try expectEqual(@as(?[]u8, null), try trail.takeNote(allocator));

    trail.recordPerson(10, .{ .entity = 2, .name = "Player", .component = "Transform", .field = "position", .old = "(0, 0, 0)", .new = "(3, 0, 1)" });
    trail.recordPerson(10, .{ .caption = "Moved Player by (3.00, 0.00, 1.00)" });
    trail.recordPerson(20, .{ .key = 9, .entity = 4, .name = "Coin", .component = "Pickup", .field = "value", .old = "5", .new = "10" });
    try expect(trail.hasUntold());
    const note = (try trail.takeNote(allocator)).?;
    defer allocator.free(note);
    try expect(std.mem.startsWith(u8, note, EditTrail.marker));
    try expect(contains(note, "moved Player to (3, 0, 1) (was (0, 0, 0))"));
    try expect(contains(note, "changed Coin Pickup.value 5 -> 10"));
    try expect(note.len <= EditTrail.note_max);

    // Told: the next answer carries nothing.
    try expect(!trail.hasUntold());
    try expectEqual(@as(?[]u8, null), try trail.takeNote(allocator));
    // The same slider moved again after the agent was told is a new entry:
    // the agent hears the new value, from the value it was told.
    trail.recordPerson(30, .{ .key = 9, .entity = 4, .name = "Coin", .component = "Pickup", .field = "value", .old = "10", .new = "12" });
    const again = (try trail.takeNote(allocator)).?;
    defer allocator.free(again);
    try expect(contains(again, "changed Coin Pickup.value 10 -> 12"));
    try expect(!contains(again, "Player"));
}

test "edit trail: a long burst makes a note under its budget that names the first few and says how to read the rest" {
    const trail = try newTrail();
    defer testing.allocator.destroy(trail);
    const allocator = testing.allocator;
    for (0..40) |index| {
        var caption: [64]u8 = undefined;
        trail.recordPerson(@intCast(index), .{ .caption = try std.fmt.bufPrint(&caption, "Renamed Crate_{d} to a much longer name than it had", .{index}) });
    }
    const note = (try trail.takeNote(allocator)).?;
    defer allocator.free(note);
    try expect(note.len <= EditTrail.note_max);
    try expect(contains(note, "Renamed Crate_0 "));
    try expect(contains(note, "more (`edit_trail` with since: 0 lists them)"));
}

test "edit trail: a file that changes while the agent acts is the agent's; one saved outside its windows is on the trail" {
    const trail = try newTrail();
    defer testing.allocator.destroy(trail);
    // A zigame call from 1000 to 1200 ms; a CLI tool still running from 5000.
    const call = trail.agentBegin(0, 1000);
    trail.agentEnd(call, 1200);
    _ = trail.agentBegin(77, 5000);

    try expect(!trail.recordFile(1100, "assets/kit/fox.glb", .created));
    try expect(!trail.recordFile(1200 + EditTrail.window_slack_ms, "scripts/fox.lua", .modified));
    try expect(trail.recordFile(3000, "scripts/coin.lua", .modified));
    try expect(!trail.recordFile(6000, "scripts/made_by_bash.lua", .created));
    try expectEqual(@as(usize, 1), trail.len);
    try expectEqual(edit_trail.By.disk, trail.ring[0].by);

    // The tool ended, and so did the turn: a later save is the person's again.
    trail.agentEnd(77, 6500);
    try expect(trail.recordFile(9000, "scripts/coin.lua", .modified));
    try expectEqual(@as(usize, 1), trail.len); // folded: the same file, not told yet
    _ = trail.agentBegin(78, 10_000);
    trail.agentEndAll(10_100);
    try expect(trail.recordFile(20_000, "ui/hud.json", .deleted));

    const allocator = testing.allocator;
    const note = (try trail.takeNote(allocator)).?;
    defer allocator.free(note);
    try expect(contains(note, "edited scripts/coin.lua on disk"));
    try expect(contains(note, "deleted ui/hud.json on disk"));
    try expect(!contains(note, "fox"));
}

test "edit trail: a change waits out the slack, so a tool's window opened a little after its file landed still covers it" {
    const trail = try newTrail();
    defer testing.allocator.destroy(trail);
    const slack = EditTrail.window_slack_ms;
    // The agent's Bash wrote a file at 1000; the editor read its call at 1300.
    trail.noteFile(1000, "scripts/made_by_bash.lua", .created);
    trail.settle(1000 + slack - 1);
    try expectEqual(@as(usize, 1), trail.waitingCount());
    const bash = trail.agentBegin(0, 1300);
    trail.agentEnd(bash, 1400);
    trail.settle(1000 + slack);
    try expectEqual(@as(usize, 0), trail.waitingCount());
    // The person's save well after it is on the trail once its slack passed.
    trail.noteFile(3000, "scripts/coin.lua", .modified);
    trail.settle(3000 + slack);
    try expectEqual(@as(usize, 1), trail.len);
    try expectEqualStrings("scripts/coin.lua", trail.ring[0].path.get());
}

test "edit trail: a Write's window covers its own file only, and takes that file's change seen before its call was read" {
    const trail = try newTrail();
    defer testing.allocator.destroy(trail);
    // The file landed at 1000 and waits; the Write's call is read at 5000,
    // past the slack (a long frame): the waiting change is still its own.
    trail.noteFile(1000, "scripts/agent.lua", .created);
    const write = trail.agentBeginFile(0, 5000, "scripts/agent.lua");
    try expectEqual(@as(usize, 0), trail.waitingCount());
    // While it waits for its answer, the person saves another file.
    trail.noteFile(5200, "scripts/notes.lua", .created);
    trail.settle(6000);
    try expectEqual(@as(usize, 1), trail.len);
    try expectEqualStrings("scripts/notes.lua", trail.ring[0].path.get());
    // Its own file, written again, is its own; inside its slack too.
    try expect(!trail.recordFile(5900, "scripts/./agent.lua", .modified));
    trail.agentEnd(write, 7000);
    try expect(!trail.recordFile(7000 + EditTrail.window_slack_ms, "scripts/agent.lua", .modified));
    try expect(trail.recordFile(7100, "scripts/hud.lua", .created));
    // Asked about any file, the agent was acting.
    try expect(trail.isAgentActing(6000));
}

test "edit trail: a file somebody else wrote since the last checkpoint is theirs, in a host that sees the agent's own tools" {
    const trail = try newTrail();
    defer testing.allocator.destroy(trail);
    trail.noteFile(1000, "assets/mine.png", .created);
    trail.settle(std.math.maxInt(i64));
    // No window is open for the call that asks: the file may be the agent's.
    try expect(!trail.othersWrote(9000, "assets/mine.png"));
    _ = trail.agentBegin(0, 9000);
    try expect(trail.othersWrote(9000, "assets/mine.png"));
    try expect(!trail.othersWrote(9000, "assets/try.png"));
    // Once a checkpoint has it, a later change is the agent's…
    trail.noteCheckpoint();
    try expect(!trail.othersWrote(9000, "assets/mine.png"));
    trail.agentEndAll(9000);
    // …until somebody else writes it again, which folds into the same entry.
    try expect(trail.recordFile(20_000, "assets/mine.png", .modified));
    try expectEqual(@as(usize, 1), trail.len);
    _ = trail.agentBegin(0, 30_000);
    try expect(trail.othersWrote(30_000, "assets/mine.png"));
    trail.agentEndAll(30_000);
    // They deleted it: one that is there again is the agent's.
    try expect(trail.recordFile(40_000, "assets/mine.png", .deleted));
    _ = trail.agentBegin(0, 50_000);
    try expect(!trail.othersWrote(50_000, "assets/mine.png"));
    trail.agentEndAll(50_000);
    // One file kept by itself says nothing of the others.
    for ([_][]const u8{ "assets/mine.png", "assets/more.png" }) |path| try expect(trail.recordFile(60_000, path, .created));
    trail.noteKept("assets/mine.png");
    _ = trail.agentBegin(0, 70_000);
    try expect(!trail.othersWrote(70_000, "assets/mine.png"));
    try expect(trail.othersWrote(70_000, "assets/more.png"));
}

test "edit trail: a window naming a path too long to keep covers every file, and a full queue judges its oldest at once" {
    const trail = try newTrail();
    defer testing.allocator.destroy(trail);
    var long: [220]u8 = @splat('x');
    @memcpy(long[0..7], "assets/");
    _ = trail.agentBeginFile(0, 1000, &long);
    try expect(!trail.recordFile(1100, "scripts/any.lua", .created));
    trail.agentEndAll(1200);
    // 64 changes wait; the 65th judges the oldest now, outside any window.
    for (0..65) |index| {
        var buffer: [32]u8 = undefined;
        trail.noteFile(10_000 + @as(i64, @intCast(index)), try std.fmt.bufPrint(&buffer, "scripts/f{d}.lua", .{index}), .created);
    }
    try expectEqual(@as(usize, 1), trail.len);
    try expectEqualStrings("scripts/f0.lua", trail.ring[0].path.get());
    try expectEqual(@as(usize, 64), trail.waitingCount());
    // Closing judges what still waits.
    trail.settle(std.math.maxInt(i64));
    try expectEqual(@as(usize, 0), trail.waitingCount());
    try expectEqual(@as(usize, 65), trail.len);
}

test "edit trail: it is bounded — the oldest entries are dropped and counted — and the answer pages forward from since" {
    const trail = try newTrail();
    defer testing.allocator.destroy(trail);
    const allocator = testing.allocator;
    for (0..EditTrail.capacity + 10) |index| trail.recordPerson(@intCast(index), .{ .caption = "Hid Cube" });
    try expectEqual(EditTrail.capacity, trail.len);
    try expectEqual(@as(u64, 10), trail.compacted);
    try expectEqual(@as(u64, 11), trail.ring[trail.head].seq);

    const answer = try trail.answerJson(allocator, 0, 3_000);
    defer allocator.free(answer);
    try expect(answer.len < 4_000);
    try expect(contains(answer, "\"compacted\":10"));
    // Oldest first: the first kept entry, then the next page from where it stopped.
    try expect(contains(answer, "\"seq\":11,"));
    try expect(!contains(answer, "\"seq\":210,"));
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, answer, .{});
    defer parsed.deinit();
    const listed = parsed.value.object.get("entries").?.array.items;
    const last: u64 = @intCast(listed[listed.len - 1].object.get("seq").?.integer);
    try expectEqual(@as(i64, @intCast(EditTrail.capacity - listed.len)), parsed.value.object.get("more").?.integer);
    var hint_buffer: [64]u8 = undefined;
    try expect(contains(parsed.value.object.get("hint").?.string, try std.fmt.bufPrint(&hint_buffer, "since: {d}", .{last})));
    const next = try trail.answerJson(allocator, last, 3_000);
    defer allocator.free(next);
    var seq_buffer: [32]u8 = undefined;
    try expect(contains(next, try std.fmt.bufPrint(&seq_buffer, "\"seq\":{d},", .{last + 1})));
}

test "edit trail: the answer lists the entries after `since`, oldest first, with what each one changed" {
    const trail = try newTrail();
    defer testing.allocator.destroy(trail);
    const allocator = testing.allocator;
    trail.recordPerson(1, .{ .caption = "Renamed Crate to Box" });
    trail.recordPerson(2, .{ .key = 3, .entity = 4, .name = "Coin", .component = "Pickup", .field = "value", .old = "5", .new = "10", .playing = true });
    _ = trail.recordFile(3, "scripts/coin.lua", .created);
    const answer = try trail.answerJson(allocator, 1, 3_000);
    defer allocator.free(answer);
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, answer, .{});
    defer parsed.deinit();
    const entries = parsed.value.object.get("entries").?.array.items;
    try expectEqual(@as(usize, 2), entries.len);
    try expectEqualStrings("changed Coin Pickup.value 5 -> 10 (while playing)", entries[0].object.get("what").?.string);
    try expectEqualStrings("10", entries[0].object.get("new").?.string);
    try expectEqual(true, entries[0].object.get("playing").?.bool);
    try expectEqualStrings("disk", entries[1].object.get("by").?.string);
    try expectEqualStrings("created", entries[1].object.get("change").?.string);
    try expectEqual(@as(i64, 3), parsed.value.object.get("latest").?.integer);
}

test "edit trail: the file reads back whole, what was in it counts as told, and numbering goes on" {
    const allocator = testing.allocator;
    const first = try newTrail();
    defer allocator.destroy(first);
    for (0..EditTrail.capacity + 5) |_| first.recordPerson(1, .{ .caption = "Hid Cube" });
    first.recordPerson(5, .{ .key = 3, .entity = 4, .name = "Coin", .component = "Pickup", .field = "value", .old = "5", .new = "10" });
    _ = first.recordFile(6, "scripts/coin.lua", .deleted);
    try expect(first.saveDue(10_000));
    const bytes = try first.serialize(allocator, 10_000);
    defer allocator.free(bytes);
    try expect(!first.saveDue(20_000));

    const second = try newTrail();
    defer allocator.destroy(second);
    second.load(allocator, bytes);
    try expectEqual(first.len, second.len);
    try expectEqual(first.compacted, second.compacted);
    const last = second.at(second.len - 1);
    try expectEqualStrings("scripts/coin.lua", last.path.get());
    try expectEqual(edit_trail.Change.deleted, last.change);
    const coin = second.at(second.len - 2);
    try expectEqualStrings("10", coin.new.get());
    try expectEqual(@as(?u32, 4), coin.entity);
    try expect(!second.hasUntold());
    second.recordPerson(7, .{ .caption = "Renamed Crate to Box" });
    try expectEqual(first.next_seq, second.newest().?.seq);
}

test "edit trail: a stranger's file — bad lines skipped, long strings cut to their fields, nothing past the size read" {
    const allocator = testing.allocator;
    const trail = try newTrail();
    defer allocator.destroy(trail);
    const long_name: [300]u8 = @splat('N');
    const text = "not json\n{\"seq\":\"seven\"}\n{\"seq\":0,\"caption\":\"zero\"}\n" ++
        "{\"seq\":4,\"by\":\"nobody\",\"kind\":\"file\",\"path\":\"" ++ long_name ++ "\",\"change\":\"exploded\"}\n" ++
        "{\"seq\":9,\"caption\":\"Renamed Crate to Box\",\"entity\":-3}\n";
    trail.load(allocator, text);
    try expectEqual(@as(usize, 1), trail.len);
    const entry = trail.ring[0];
    try expectEqual(edit_trail.By.person, entry.by);
    try expectEqual(@as(usize, 160), entry.path.get().len);
    try expectEqual(edit_trail.Change.modified, entry.change);
    try expectEqual(@as(u64, 5), trail.next_seq);
}

test "edit trail: vectors read as (x, y, z) and a one-field update as its value" {
    var buffer: [64]u8 = undefined;
    try expectEqualStrings("(3, 0, 1.5)", edit_trail.formatVec3(&buffer, 3, -0.001, 1.5));
    try expectEqualStrings("(-2.25, 10, 0.1)", edit_trail.formatVec3(&buffer, -2.25, 10, 0.1));
    try expectEqualStrings("10", edit_trail.fieldValue("{\"value\":10}"));
    try expectEqualStrings("[1,2,3]", edit_trail.fieldValue("{\"position\": [1,2,3]}"));
    try expectEqualStrings("\"Box\"", edit_trail.fieldValue("{\"name\":\"Box\"}"));
    try expectEqualStrings("oops", edit_trail.fieldValue("oops"));
    // The drawer's values: three numbers read as a vector, anything else as written.
    try expectEqualStrings("(1, 2, 3.5)", edit_trail.valueText(&buffer, "[1, 2.0, 3.5]"));
    try expectEqualStrings("[0,0,0,1]", edit_trail.valueText(&buffer, "[0,0,0,1]"));
    try expectEqualStrings("[1,\"a\",3]", edit_trail.valueText(&buffer, "[1,\"a\",3]"));
    try expectEqualStrings("true", edit_trail.valueText(&buffer, "true"));
}

test "edit trail: zigame trail's lines number each entry plainly, say so when there is none, and count what was dropped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var bytes: [1024]u8 = undefined;

    var out: std.Io.Writer = .fixed(&bytes);
    try edit_trail.writeText(arena_state.allocator(),
        \\{"latest":3,"told_through":3,"compacted":4,"entries":[{"seq":1,"by":"person","what":"moved Crate to (3, 0.5, 0) (was (1.5, 0.5, 0))"},{"seq":2,"by":"disk","what":"created scripts/notes.lua on disk"}]}
    , &out);
    try expectEqualStrings(
        \\    1  person  moved Crate to (3, 0.5, 0) (was (1.5, 0.5, 0))
        \\    2  disk    created scripts/notes.lua on disk
        \\(4 older entries were dropped: the trail keeps the newest 200.)
        \\
    , out.buffered());

    out = .fixed(&bytes);
    try edit_trail.writeText(arena_state.allocator(), "{\"latest\":0,\"entries\":[]}", &out);
    try expect(std.mem.startsWith(u8, out.buffered(), "Nothing on the edit trail"));
}
