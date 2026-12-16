//! The JSON shapes the MCP tools, the `zigame://history` resource and `--json`
//! on the CLI all share. Built from hand-made results (no git, no project), so
//! they run in the fast `zig build test`.
const std = @import("std");

const api = @import("api.zig");
const history_json = @import("history_json.zig");

const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Render one writer's output and parse it back. Caller frees nothing: both the
/// text and the parse tree live in `arena`.
fn rendered(arena: std.mem.Allocator, comptime write: anytype, value: anytype) !std.json.Value {
    var document: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &document.writer };
    try write(&json, value);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
    return parsed;
}

test "a checkpoint list carries the row, the counts and the badges" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `Log` owns an arena of its own (that is the model's contract); this one is
    // never freed through `deinit` because the test frees the parent.
    const owned = try arena.create(std.heap.ArenaAllocator);
    owned.* = .init(arena);
    const checkpoints = [_]api.Checkpoint{.{
        .id = "ffa9c728291535c33ac76665a1ef1da7cf659589",
        .kind = .agent_turn,
        .caption = "add an enemy sphere",
        .subject = "agent: add an enemy sphere",
        .timestamp = 1_756_800_000,
        .files = &.{.{ .status = .added, .path = "scripts/spin.lua" }},
        .added = 1,
        .modified = 2,
        .deleted = 0,
        .is_head = true,
        .newer_than_current = false,
        .versions = &.{"before-the-boss"},
        .forks = &.{},
        .rollback_of = null,
        .was_head = null,
    }};
    const log: api.HistoryLog = .{
        .arena = owned,
        .checkpoints = &checkpoints,
        .head = "ffa9c728291535c33ac76665a1ef1da7cf659589",
        .effective_head = "ffa9c728291535c33ac76665a1ef1da7cf659589",
        .branch = "master",
        .main_line = "master",
    };

    const value = try rendered(arena, history_json.writeLog, log);
    try expectEqualStrings("master", value.object.get("branch").?.string);
    const rows = value.object.get("checkpoints").?.array;
    try expect(rows.items.len == 1);
    const row = rows.items[0].object;
    try expectEqualStrings("ffa9c72", row.get("short").?.string);
    try expectEqualStrings("agent_turn", row.get("kind").?.string);
    try expectEqualStrings("add an enemy sphere", row.get("caption").?.string);
    try expect(row.get("is_head").?.bool);
    // A signed timestamp must come out as a plain JSON number.
    try expect(row.get("time").?.integer == 1_756_800_000);
    try expect(row.get("added").?.integer == 1);
    try expectEqualStrings("before-the-boss", row.get("versions").?.array.items[0].string);
    try expect(row.get("rollback_of").? == .null);
    try expectEqualStrings("scripts/spin.lua", row.get("files").?.array.items[0].object.get("path").?.string);
}

test "a plan spells out the two choices the card has to collect" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const owned = try arena.create(std.heap.ArenaAllocator);
    owned.* = .init(arena);
    const plan: api.RollbackPlan = .{
        .arena = owned,
        .target = "aaaaaaaabbbbbbbbccccccccdddddddd00000000",
        .target_caption = "add a script",
        .target_kind = .agent_turn,
        .target_time = 1_756_700_000,
        .current = "1111111122222222333333334444444455555555",
        .current_caption = "nudge the cube",
        .modified = &.{"scenes/main.json"},
        .deleted = &.{"scripts/spin.lua"},
        .restored = &.{},
        .dirty = &.{"scenes/main.json"},
        .untracked = &.{"notes.txt"},
    };

    const value = try rendered(arena, history_json.writePlan, plan);
    try expect(value.object.get("needs_deleted_choice").?.bool);
    try expect(value.object.get("needs_dirty_choice").?.bool);
    try expect(!value.object.get("empty").?.bool);
    try expectEqualStrings("scripts/spin.lua", value.object.get("deleted").?.array.items[0].string);
    try expectEqualStrings("notes.txt", value.object.get("untracked").?.array.items[0].string);
}

test "a scene diff's old and new values stay JSON, not strings of JSON" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fields = [_]api.SceneFieldChange{
        .{ .component = "Transform", .field = "position", .old = "[0,2.6,6.5]", .new = "[0,4,9]" },
        .{ .component = "Script", .field = "", .old = null, .new = "{\"path\":\"scripts/spin.lua\"}" },
    };
    const changed = [_]api.SceneEntityChange{.{ .id = 3, .name = "Camera", .fields = &fields }};
    const diff: api.SceneDiff = .{
        .path = "scenes/main.json",
        .added = &.{.{ .id = 7, .name = "Lamp" }},
        .removed = &.{},
        .changed = &changed,
        .note = null,
    };

    const value = try rendered(arena, history_json.writeSceneDiff, diff);
    try expectEqualStrings("scenes/main.json", value.object.get("path").?.string);
    try expectEqualStrings("Lamp", value.object.get("added").?.array.items[0].object.get("name").?.string);
    const rows = value.object.get("changed").?.array.items[0].object.get("fields").?.array;
    const position = rows.items[0].object;
    // An array, not a string: an agent can read the numbers out of it directly.
    try expect(position.get("old").? == .array);
    try expect(position.get("new").?.array.items.len == 3);
    const script = rows.items[1].object;
    try expect(script.get("old").? == .null);
    try expect(script.get("new").? == .object);
}
