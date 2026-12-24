//! **Who plays the story files of a project** (docs/STORY.md → "Reading one"): every
//! entity with a `Timeline`, a `Talk` or a list of `Quests`, in every scene and every
//! prefab of the project. The files are read as they are written, so somebody a
//! prefab brings is told once, where they are made.
const std = @import("std");
const json_depth = @import("../util/json_depth.zig");
const prefab = @import("../scene/prefab.zig");
const serialization = @import("../scene/serialization.zig");
const project_mod = @import("project.zig");
const scene_files = @import("scene_files.zig");
const story_files = @import("story_files.zig");
const quest_control = @import("../story/quest_control.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Project = project_mod.Project;

pub const Player = struct {
    /// The story file, from the project's folder.
    file: []const u8,
    /// Who plays it.
    entity: []const u8,
    /// The scene or the prefab they are in.
    place: []const u8,
};

/// Everybody who plays something, scene by scene in the order of their names.
/// Everything lives on `arena`.
pub fn read(arena: Allocator, project: *const Project) error{OutOfMemory}![]const Player {
    var found: std.ArrayList(Player) = .empty;
    // A scene can be far larger than what is kept of it.
    var scratch: std.heap.ArenaAllocator = .init(arena);
    defer scratch.deinit();
    for ([_][]const u8{ "scenes", prefab.folder }) |folder| {
        for (try scene_files.listFiles(arena, project, folder, ".json")) |path| {
            _ = scratch.reset(.retain_capacity);
            const text = project.readFile(scratch.allocator(), path, serialization.max_scene_bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            try readScene(arena, scratch.allocator(), text, path, &found);
        }
    }
    return found.items;
}

/// The players of one scene file. One that does not read has none to tell of:
/// `zigame check` says what is wrong with it.
fn readScene(arena: Allocator, scratch: Allocator, text: []const u8, path: []const u8, found: *std.ArrayList(Player)) error{OutOfMemory}!void {
    const has_any = for ([_][]const u8{ "\"Timeline\"", "\"Talk\"", "\"Quests\"" }) |component| {
        if (std.mem.find(u8, text, component) != null) break true;
    } else false;
    if (!has_any or json_depth.exceeds(text, json_depth.max_depth)) return;
    const scene = std.json.parseFromSliceLeaky(Value, scratch, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    const entities = member(scene, "entities") orelse return;
    if (entities != .array) return;
    for (entities.array.items) |entity| {
        const parts = member(entity, "components") orelse continue;
        const name = textOf(member(entity, "name"));
        inline for (.{ "Timeline", "Talk" }) |component| {
            const file = textOf(member(member(parts, component) orelse .null, "file"));
            if (file.len > 0) try found.append(arena, .{
                .file = try arena.dupe(u8, file),
                .entity = try arena.dupe(u8, name),
                .place = path,
            });
        }
        const quests = member(member(parts, "Quests") orelse .null, "quests") orelse continue;
        if (quests == .array) for (quests.array.items) |row| {
            var buffer: [quest_control.path_capacity]u8 = undefined;
            const file = quest_control.pathOf(&buffer, textOf(member(row, "name"))) orelse continue;
            try found.append(arena, .{ .file = try arena.dupe(u8, file), .entity = try arena.dupe(u8, name), .place = path });
        };
    }
}

fn member(value: Value, name: []const u8) ?Value {
    return if (value == .object) value.object.get(name) else null;
}

fn textOf(value: ?Value) []const u8 {
    const said = value orelse return "";
    return if (said == .string) said.string else "";
}

test {
    _ = @import("story_players_tests.zig");
}
