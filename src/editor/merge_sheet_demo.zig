//! **The pretend `merge_lane`** behind the lane views' demo source
//! (`lane_views_demo.zig`): the answers the merge sheet is tested, measured and
//! pictured with, shaped as `ops/merge_lane_ops.zig` answers (docs/HISTORY.md
//! → "Merging"). The plan takes three files — a scene with three entities, a
//! script merged line by line, a new picture — and finds up to two conflicts:
//! a field both copies changed, and lines both changed in the script. Parts
//! and choices are honoured as the real merge honours them; a merge with no
//! open conflict commits.
const std = @import("std");
const api = @import("../ops/api.zig");

const Allocator = std.mem.Allocator;

pub const scene_path = "scenes/main.json";
pub const script_path = "scripts/fox.lua";
pub const picture_path = "assets/fox_run.png";
/// What the demo lane's last checkpoint says: the merge commit's subject.
pub const caption = "the fox flees the pack";
pub const commit = "4f2c9ab";

const entities = [_]api.MergeEntity{
    .{ .id = 2, .name = "Fox", .change = "changed" },
    .{ .id = 7, .name = "Den", .change = "added" },
    .{ .id = 9, .name = "Old fence", .change = "removed" },
};

const conflicts = [_]api.MergeConflict{
    .{
        .item = scene_path ++ "#2.Transform.position",
        .path = scene_path,
        .entity = 2,
        .name = "Fox",
        .component = "Transform",
        .field = "position",
        .base = "[0, 0, 0]",
        .lane = "[4, 0, 2.5]",
        .main = "[0, 0, 6]",
        .what = "both changed it",
    },
    .{
        .item = script_path,
        .path = script_path,
        .lane = "its lines in 1 place",
        .main = "its lines in 1 place",
        .base = "there",
        .what = "both changed the same lines; a choice keeps that side's lines there and both sides' changes everywhere else",
    },
};

/// The answer to `request` for lane `name`, with the first `conflict_count`
/// conflicts; `refuse` answers every call with that refusal.
pub fn answer(allocator: Allocator, name: []const u8, request: api.MergeLaneRequest, conflict_count: usize, refuse: ?[]const u8) Allocator.Error!api.MergeLaneAnswer {
    const arena_state = try allocator.create(std.heap.ArenaAllocator);
    arena_state.* = .init(allocator);
    var result: api.MergeLaneAnswer = .{ .arena = arena_state, .lane = name, .planned = request.plan };
    errdefer result.deinit();
    const arena = arena_state.allocator();
    result.lane = try arena.dupe(u8, name);
    if (refuse) |text| {
        result.refused = try arena.dupe(u8, text);
        return result;
    }

    const found = try arena.alloc(api.MergeConflict, @min(conflict_count, conflicts.len));
    var open: usize = 0;
    for (found, conflicts[0..found.len]) |*slot, conflict| {
        slot.* = conflict;
        slot.chosen = chosen(request, conflict.item);
        if (slot.chosen == null and wanted(request, conflict.path)) open += 1;
    }
    result.conflicts = found;

    var changes: std.ArrayList(api.MergeChange) = .empty;
    var left_out: u32 = 0;
    // The scene: whole, or the entities asked for.
    if (!blocked(found, scene_path)) {
        if (wanted(request, scene_path)) {
            try changes.append(arena, sceneChange(&entities));
        } else if (try asked(arena, request, scene_path)) |ids| {
            try changes.append(arena, sceneChange(ids));
        } else left_out += 1;
    }
    if (!blocked(found, script_path)) {
        if (wanted(request, script_path)) try changes.append(arena, .{ .path = script_path, .change = "modified", .how = "text" }) else left_out += 1;
    }
    if (wanted(request, picture_path)) try changes.append(arena, .{ .path = picture_path, .change = "added", .how = "whole" }) else left_out += 1;
    result.changes = changes.items;
    result.left_out = left_out;

    if (!request.plan and open == 0 and changes.items.len > 0) {
        result.commit = commit;
        result.subject = try std.fmt.allocPrint(arena, "merge: {s}: {s}", .{ name, caption });
        result.reloaded = true;
    }
    return result;
}

/// The words a test compares a call by: `plan`, or what it takes and chose.
pub fn describe(buffer: []u8, request: api.MergeLaneRequest) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    describeTo(&writer, request) catch {};
    return writer.buffered();
}

fn describeTo(writer: *std.Io.Writer, request: api.MergeLaneRequest) std.Io.Writer.Error!void {
    if (request.plan) return writer.writeAll("plan");
    try writer.writeAll("merge");
    if (request.files.len > 0) {
        try writer.writeAll(" files=");
        for (request.files, 0..) |path, index| try writer.print("{s}{s}", .{ if (index > 0) "," else "", path });
    }
    if (request.entities.len > 0) {
        try writer.writeAll(" entities=");
        for (request.entities, 0..) |spec, index| try writer.print("{s}{s}", .{ if (index > 0) "," else "", spec });
    }
    if (request.choices.len > 0) {
        try writer.writeAll(" choices=");
        for (request.choices, 0..) |choice, index| try writer.print("{s}{s}:{s}", .{ if (index > 0) "," else "", choice.item, @tagName(choice.take) });
    }
    if (request.take) |side| try writer.print(" take={s}", .{@tagName(side)});
}

fn sceneChange(list: []const api.MergeEntity) api.MergeChange {
    var change: api.MergeChange = .{ .path = scene_path, .change = "modified", .how = "scene", .entities = list };
    for (list) |entity| {
        if (std.mem.eql(u8, entity.change, "added")) change.entities_added += 1;
        if (std.mem.eql(u8, entity.change, "removed")) change.entities_removed += 1;
        if (std.mem.eql(u8, entity.change, "changed")) change.entities_changed += 1;
    }
    return change;
}

/// Whether the request takes `path` whole: no parts at all, or it is in `files`.
fn wanted(request: api.MergeLaneRequest, path: []const u8) bool {
    if (request.files.len == 0 and request.entities.len == 0) return true;
    for (request.files) |file| {
        if (std.mem.eql(u8, file, path)) return true;
    }
    return false;
}

/// The scene's entities `entities` names (`path#id`), or null for none.
fn asked(arena: Allocator, request: api.MergeLaneRequest, path: []const u8) Allocator.Error!?[]const api.MergeEntity {
    var list: std.ArrayList(api.MergeEntity) = .empty;
    for (request.entities) |spec| {
        const hash = std.mem.lastIndexOfScalar(u8, spec, '#') orelse continue;
        if (!std.mem.eql(u8, spec[0..hash], path)) continue;
        const id = std.fmt.parseInt(u32, spec[hash + 1 ..], 10) catch continue;
        for (entities) |entity| {
            if (entity.id == id) try list.append(arena, entity);
        }
    }
    return if (list.items.len == 0) null else list.items;
}

/// A file with an open conflict is not written (and not listed as a change).
fn blocked(found: []const api.MergeConflict, path: []const u8) bool {
    for (found) |conflict| {
        if (conflict.chosen == null and std.mem.eql(u8, conflict.path, path)) return true;
    }
    return false;
}

/// The side the request takes for `item`: its own choice, the nearest
/// enclosing one, then `take`.
fn chosen(request: api.MergeLaneRequest, item: []const u8) ?api.MergeSide {
    var best: ?api.MergeSide = null;
    var best_len: usize = 0;
    for (request.choices) |choice| {
        if (!std.mem.startsWith(u8, item, choice.item)) continue;
        if (item.len != choice.item.len and item[choice.item.len] != '#' and item[choice.item.len] != '.') continue;
        if (choice.item.len >= best_len) {
            best = choice.take;
            best_len = choice.item.len;
        }
    }
    return best orelse request.take;
}

test "the pretend merge: a plan lists three files, a conflict holds its file back, and a choice lets it through" {
    const testing = std.testing;
    var plan = try answer(testing.allocator, "fox-flee", .{ .name = "fox-flee", .plan = true }, 0, null);
    defer plan.deinit();
    try testing.expectEqual(@as(usize, 3), plan.changes.len);
    try testing.expectEqual(@as(usize, 3), plan.changes[0].entities.len);
    try testing.expectEqualStrings("", plan.commit);

    var conflicted = try answer(testing.allocator, "fox-flee", .{ .name = "fox-flee" }, 2, null);
    defer conflicted.deinit();
    try testing.expectEqual(@as(usize, 2), conflicted.open());
    try testing.expectEqual(@as(usize, 1), conflicted.changes.len);
    try testing.expectEqualStrings("", conflicted.commit);

    const choices = [_]api.MergeChoice{ .{ .item = scene_path ++ "#2", .take = .lane }, .{ .item = script_path, .take = .main } };
    const entity_parts = [_][]const u8{scene_path ++ "#7"};
    const file_parts = [_][]const u8{script_path};
    var merged = try answer(testing.allocator, "fox-flee", .{ .name = "fox-flee", .choices = &choices, .entities = &entity_parts, .files = &file_parts }, 2, null);
    defer merged.deinit();
    try testing.expectEqual(@as(usize, 0), merged.open());
    try testing.expectEqual(@as(usize, 2), merged.changes.len);
    try testing.expectEqual(@as(usize, 1), merged.changes[0].entities.len);
    try testing.expectEqual(@as(u32, 1), merged.left_out);
    try testing.expectEqualStrings("merge: fox-flee: the fox flees the pack", merged.subject);

    var buffer: [200]u8 = undefined;
    try testing.expectEqualStrings(
        "merge files=scripts/fox.lua entities=scenes/main.json#7 choices=scenes/main.json#2:lane,scripts/fox.lua:main",
        describe(&buffer, .{ .name = "fox-flee", .choices = &choices, .entities = &entity_parts, .files = &file_parts }),
    );
}
