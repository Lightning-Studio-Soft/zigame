//! "What changed" in words, from hand-built diffs: the phrases, their order,
//! the counts past the limits and the list under them. The real-git half (a
//! `summary_only` compare) is in `history_tests.zig`.
const std = @import("std");
const change_summary = @import("change_summary.zig");
const history = @import("history.zig");
const scene_diff = @import("scene_diff.zig");

const FileDiff = history.FileDiff;
const SceneDiff = scene_diff.SceneDiff;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn file(path: []const u8, change: FileDiff.Change) FileDiff {
    return .{ .path = path, .change = change, .size_a = 0, .size_b = 0 };
}

const Arena = struct {
    state: std.heap.ArenaAllocator = .init(std.testing.allocator),

    fn allocator(self: *Arena) std.mem.Allocator {
        return self.state.allocator();
    }

    fn deinit(self: *Arena) void {
        self.state.deinit();
    }
};

fn expectLine(summary: change_summary.Summary, index: usize, kind: change_summary.Line.Kind, text: []const u8) !void {
    try expect(index < summary.lines.len);
    try expectEqual(kind, summary.lines[index].kind);
    try expectEqualStrings(text, summary.lines[index].text);
}

test "a turn that added a ball, moved the ground and wrote a script reads as three phrases" {
    var arena: Arena = .{};
    defer arena.deinit();
    const scenes = [_]SceneDiff{.{
        .path = "scenes/main.json",
        .added = &.{.{ .id = 3, .name = "Ball" }},
        .removed = &.{},
        .changed = &.{.{ .id = 1, .name = "Ground", .fields = &.{
            .{ .component = "Transform", .field = "position", .old = "[0, 0, 0]", .new = "[0, -1, 0]" },
        } }},
        .note = null,
    }};
    const files = [_]FileDiff{ file("scenes/main.json", .modified), file("scripts/bounce.lua", .added) };
    const summary = try change_summary.build(arena.allocator(), &files, &scenes);

    try expectEqualStrings("Added Ball · changed Ground's Transform · new script bounce.lua", summary.headline);
    // The scene file is told by its entities, so it is not a line of its own.
    try expectEqual(@as(usize, 3), summary.count());
    try expectLine(summary, 0, .added, "+ Ball");
    try expectLine(summary, 1, .changed, "~ Ground · Transform.position: [0, 0, 0] → [0, -1, 0]");
    try expectLine(summary, 2, .added, "+ scripts/bounce.lua");
}

test "removals, an edited script and a deleted asset each get their phrase, in that order" {
    var arena: Arena = .{};
    defer arena.deinit();
    const scenes = [_]SceneDiff{.{
        .path = "scenes/main.json",
        .added = &.{},
        .removed = &.{.{ .id = 2, .name = "Lamp" }},
        .changed = &.{},
        .note = null,
    }};
    const files = [_]FileDiff{ file("assets/crate.png", .removed), file("scenes/main.json", .modified), file("scripts/spin.lua", .modified) };
    const summary = try change_summary.build(arena.allocator(), &files, &scenes);
    try expectEqualStrings("Removed Lamp · edited script spin.lua · deleted asset crate.png", summary.headline);
    try expectLine(summary, 0, .removed, "- Lamp");
    try expectLine(summary, 1, .removed, "- assets/crate.png");
    try expectLine(summary, 2, .changed, "~ scripts/spin.lua");
}

test "a time line, a conversation and a quest are called what they are" {
    var arena: Arena = .{};
    defer arena.deinit();
    const files = [_]FileDiff{ file("quests/harbour.quest.json", .removed), file("talks/guard.talk.json", .modified), file("timelines/gate.timeline.json", .added), file("timelines/ship.timeline.json", .added) };
    const summary = try change_summary.build(arena.allocator(), &files, &.{});
    try expectEqualStrings("2 new time lines · edited conversation guard.talk.json · deleted quest harbour.quest.json", summary.headline);
}

test "past two names a phrase counts the rest, and past four phrases the headline does" {
    var arena: Arena = .{};
    defer arena.deinit();
    const scenes = [_]SceneDiff{.{
        .path = "scenes/main.json",
        .added = &.{ .{ .id = 1, .name = "Coin" }, .{ .id = 2, .name = "Coin_2" }, .{ .id = 3, .name = "Coin_3" }, .{ .id = 4, .name = "" } },
        .removed = &.{.{ .id = 9, .name = "Old" }},
        .changed = &.{
            .{ .id = 5, .name = "Player", .fields = &.{.{ .component = "Transform", .field = "position", .old = "[0, 0, 0]", .new = "[1, 0, 0]" }} },
            .{ .id = 6, .name = "Camera", .fields = &.{.{ .component = "Camera", .field = "fov", .old = "60", .new = "70" }} },
        },
        .note = null,
    }};
    const files = [_]FileDiff{
        file("scenes/main.json", .modified),
        file("scripts/coin.lua", .added),
        file("scripts/player.lua", .added),
        file("project.json", .modified),
    };
    const summary = try change_summary.build(arena.allocator(), &files, &scenes);
    try expectEqualStrings("Added Coin, Coin_2 and 2 more · removed Old · changed Player and Camera · 2 new scripts · +1 more", summary.headline);
    // The unnamed one is still a line, and still somebody.
    try expectLine(summary, 3, .added, "+ an entity");
}

test "one entity's own name, parent and place in the tree read as parts" {
    var arena: Arena = .{};
    defer arena.deinit();
    const two = [_]SceneDiff{.{
        .path = "scenes/main.json",
        .added = &.{},
        .removed = &.{},
        .changed = &.{.{ .id = 4, .name = "Crate", .fields = &.{
            .{ .component = "", .field = "name", .old = "Box", .new = "Crate" },
            .{ .component = "", .field = "order", .old = "3", .new = "1" },
        } }},
        .note = null,
    }};
    const summary = try change_summary.build(arena.allocator(), &.{file("scenes/main.json", .modified)}, &two);
    try expectEqualStrings("Changed Crate's name and place in the tree", summary.headline);
    try expectLine(summary, 0, .changed, "~ Crate · name: Box → Crate");
    try expectLine(summary, 1, .changed, "~ Crate · order: 3 → 1");

    const three = [_]SceneDiff{.{
        .path = "scenes/main.json",
        .added = &.{},
        .removed = &.{},
        .changed = &.{.{ .id = 4, .name = "Crate", .fields = &.{
            .{ .component = "Transform", .field = "position", .old = "[0, 0, 0]", .new = "[0, 1, 0]" },
            .{ .component = "Transform", .field = "scale", .old = "[1, 1, 1]", .new = "[2, 2, 2]" },
            .{ .component = "MeshRenderer", .field = "material", .old = "\"blue\"", .new = "\"red\"" },
            .{ .component = "", .field = "parent", .old = "null", .new = "2" },
        } }},
        .note = null,
    }};
    const counted = try change_summary.build(arena.allocator(), &.{file("scenes/main.json", .modified)}, &three);
    // Two fields of one component are ONE part.
    try expectEqualStrings("Changed Crate (3 parts)", counted.headline);
    try expectEqual(@as(usize, 4), counted.count());
}

test "a whole component added is one line with the component and its value" {
    var arena: Arena = .{};
    defer arena.deinit();
    const scenes = [_]SceneDiff{.{
        .path = "scenes/main.json",
        .added = &.{},
        .removed = &.{},
        .changed = &.{.{ .id = 2, .name = "Enemy", .fields = &.{
            .{ .component = "Script", .field = "", .old = null, .new = "{\"path\":\"scripts/spin.lua\",\"enabled\":true}" },
        } }},
        .note = null,
    }};
    const summary = try change_summary.build(arena.allocator(), &.{file("scenes/main.json", .modified)}, &scenes);
    try expectEqualStrings("Changed Enemy's Script", summary.headline);
    try expectLine(summary, 0, .changed, "~ Enemy · Script: - → {\"path\":\"scripts/spin.lua\",\"enabled\":true}");
}

test "with two scenes in the diff every entity line says which one" {
    var arena: Arena = .{};
    defer arena.deinit();
    const scenes = [_]SceneDiff{
        .{ .path = "scenes/main.json", .added = &.{.{ .id = 1, .name = "Door" }}, .removed = &.{}, .changed = &.{}, .note = null },
        .{ .path = "scenes/level2.json", .added = &.{.{ .id = 1, .name = "Boss" }}, .removed = &.{}, .changed = &.{}, .note = null },
    };
    const files = [_]FileDiff{ file("scenes/level2.json", .added), file("scenes/main.json", .modified) };
    const summary = try change_summary.build(arena.allocator(), &files, &scenes);
    try expectEqualStrings("Added Door and Boss · new scene level2.json", summary.headline);
    try expectLine(summary, 0, .added, "+ Door (main.json)");
    try expectLine(summary, 1, .added, "+ Boss (level2.json)");
    try expectLine(summary, 2, .added, "+ scenes/level2.json");
}

test "a scene that did not parse is named, and the rest of the diff still stands" {
    var arena: Arena = .{};
    defer arena.deinit();
    const scenes = [_]SceneDiff{.{
        .path = "scenes/main.json",
        .added = &.{},
        .removed = &.{},
        .changed = &.{},
        .note = "side b did not parse as a scene (SyntaxError)",
    }};
    const files = [_]FileDiff{ file("scenes/main.json", .modified), file("assets/wall.png", .added) };
    const summary = try change_summary.build(arena.allocator(), &files, &scenes);
    try expectEqualStrings("1 scene not readable · new asset wall.png", summary.headline);
    try expectLine(summary, 0, .changed, "~ scenes/main.json (side b did not parse as a scene (SyntaxError))");
    try expectLine(summary, 1, .added, "+ assets/wall.png");
}

test "a scene file rewritten with no entity change is still a line, and files with no family are named by path" {
    var arena: Arena = .{};
    defer arena.deinit();
    const scenes = [_]SceneDiff{.{ .path = "scenes/main.json", .added = &.{}, .removed = &.{}, .changed = &.{}, .note = null }};
    const files = [_]FileDiff{ file("project.json", .modified), file("scenes/main.json", .modified) };
    const summary = try change_summary.build(arena.allocator(), &files, &scenes);
    try expectEqualStrings("Changed project.json", summary.headline);
    try expectLine(summary, 0, .changed, "~ project.json");
    try expectLine(summary, 1, .changed, "~ scenes/main.json");
}

test "past the line limit the rest are counted, not listed" {
    var arena: Arena = .{};
    defer arena.deinit();
    const count = change_summary.max_lines + 7;
    const files = try arena.allocator().alloc(FileDiff, count);
    for (files, 0..) |*slot, index| {
        slot.* = file(try std.fmt.allocPrint(arena.allocator(), "assets/tile_{d}.png", .{index}), .added);
    }
    const summary = try change_summary.build(arena.allocator(), files, &.{});
    try expectEqual(change_summary.max_lines, summary.lines.len);
    try expectEqual(@as(usize, 7), summary.more);
    try expectEqual(count, summary.count());
    try expectEqualStrings("47 new assets", summary.headline);
}

test "nothing changed is an empty summary" {
    var arena: Arena = .{};
    defer arena.deinit();
    const summary = try change_summary.build(arena.allocator(), &.{}, &.{});
    try expect(summary.isEmpty());
    try expectEqualStrings("", summary.headline);
}

test "a long value is cut, on a character boundary" {
    var arena: Arena = .{};
    defer arena.deinit();
    // (Built in a loop: this Zig master has no `**` array repetition — the
    // tokenizer reads it as two `*`.)
    var built: std.ArrayList(u8) = .empty;
    try built.append(arena.allocator(), '"');
    for (0..40) |_| try built.appendSlice(arena.allocator(), "é");
    try built.append(arena.allocator(), '"');
    const long = built.items;
    const scenes = [_]SceneDiff{.{
        .path = "scenes/main.json",
        .added = &.{},
        .removed = &.{},
        .changed = &.{.{ .id = 1, .name = "Sign", .fields = &.{.{ .component = "Label", .field = "text", .old = "\"\"", .new = long }} }},
        .note = null,
    }};
    const summary = try change_summary.build(arena.allocator(), &.{file("scenes/main.json", .modified)}, &scenes);
    const text = summary.lines[0].text;
    try expect(std.unicode.utf8ValidateSlice(text));
    try expect(text.len < long.len + 40);
}
