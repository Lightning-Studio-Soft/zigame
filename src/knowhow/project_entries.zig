//! **What the project itself has**, as entries: its scripts, prefabs, screens
//! and scenes by what is in them, its own components and tools. Read anew at
//! each question (`ops/how_to_ops.zig` brings the files), so a script written a
//! minute ago answers.
const std = @import("std");
const entry_mod = @import("entry.zig");

const Allocator = std.mem.Allocator;
const Entry = entry_mod.Entry;
const Value = std.json.Value;

/// The folders read, and what a file there is.
pub const folders = [_]struct { dir: []const u8, extension: []const u8 }{
    .{ .dir = "scripts", .extension = ".lua" },
    .{ .dir = "packages", .extension = ".lua" },
    .{ .dir = "prefabs", .extension = ".json" },
    .{ .dir = "ui", .extension = ".json" },
    .{ .dir = "scenes", .extension = ".json" },
};

/// The most files one question reads, and the largest one.
pub const max_files = 400;
pub const max_bytes = 256 * 1024;

/// The entry of one project file, or null when it holds nothing to say (or is
/// not what its folder promises: a stranger's file only ever fails to parse).
pub fn file(arena: Allocator, path: []const u8, contents: []const u8) error{OutOfMemory}!?Entry {
    if (std.mem.endsWith(u8, path, ".lua")) return try script(arena, path, contents);
    if (!std.mem.endsWith(u8, path, ".json")) return null;
    const value = std.json.parseFromSliceLeaky(Value, arena, contents, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var found: Contents = .{};
    try found.read(arena, value, 0);
    const what: []const u8 = if (std.mem.startsWith(u8, path, "prefabs/")) "prefab" else if (std.mem.startsWith(u8, path, "ui/")) "screen" else "scene";
    var text: std.ArrayList(u8) = .empty;
    try text.print(arena, "{s} of", .{what});
    for (found.names.keys(), 0..) |entity, index| {
        if (index == max_named) {
            try text.print(arena, " and {d} more", .{found.names.count() - index});
            break;
        }
        try text.print(arena, "{s} {s}", .{ if (index == 0) "" else ",", entity });
    }
    if (found.components.count() != 0) try text.appendSlice(arena, "; components");
    for (found.components.keys(), 0..) |component, index| try text.print(arena, "{s} {s}", .{ if (index == 0) "" else ",", component });
    return .{ .kind = .project_file, .names = try names(arena, path), .text = text.items, .path = path };
}

/// Entities an answer names of a scene.
const max_named = 8;

/// The path and the bare file name: `scripts/door.lua`, `door`.
fn names(arena: Allocator, path: []const u8) error{OutOfMemory}![]const []const u8 {
    return arena.dupe([]const u8, &.{ path, std.fs.path.stem(path) });
}

const Contents = struct {
    names: std.StringArrayHashMapUnmanaged(void) = .empty,
    components: std.StringArrayHashMapUnmanaged(void) = .empty,

    fn read(self: *Contents, arena: Allocator, value: Value, depth: usize) error{OutOfMemory}!void {
        if (depth > 32) return;
        switch (value) {
            .array => |array| for (array.items) |item| try self.read(arena, item, depth + 1),
            .object => |object| {
                if (object.get("name")) |name| {
                    if (name == .string and object.contains("components")) try self.names.put(arena, name.string, {});
                }
                if (object.get("components")) |components| {
                    if (components == .object) for (components.object.keys()) |name| try self.components.put(arena, name, {});
                }
                for (object.values()) |inner| try self.read(arena, inner, depth + 1);
            },
            else => {},
        }
    }
};

/// A script: the comment it opens with, its functions, its fields, the events
/// it sends and hears.
fn script(arena: Allocator, path: []const u8, contents: []const u8) error{OutOfMemory}!Entry {
    var head: std.ArrayList(u8) = .empty;
    var functions: std.ArrayList(u8) = .empty;
    var events: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, contents, '\n');
    var opening = true;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (opening) {
            if (std.mem.startsWith(u8, line, "--")) {
                const words = std.mem.trim(u8, line, "- []");
                if (words.len != 0 and head.items.len < 600) try head.print(arena, "{s}{s}", .{ if (head.items.len == 0) "" else " ", words });
                continue;
            }
            if (line.len != 0) opening = false;
        }
        for ([_][]const u8{ "local function ", "function " }) |keyword| {
            if (!std.mem.startsWith(u8, line, keyword)) continue;
            const rest = line[keyword.len..];
            const end = std.mem.indexOfScalar(u8, rest, '(') orelse break;
            if (functions.items.len < 400) try functions.print(arena, "{s}{s}", .{ if (functions.items.len == 0) "" else ", ", rest[0..end] });
            break;
        }
        for ([_][]const u8{ "zigame.emit(\"", "zigame.on(\"" }) |call| {
            const at = std.mem.indexOf(u8, line, call) orelse continue;
            const rest = line[at + call.len ..];
            const end = std.mem.indexOfScalar(u8, rest, '"') orelse continue;
            if (events.items.len < 300) try events.print(arena, "{s}{s} {s}", .{ if (events.items.len == 0) "" else ", ", if (call["zigame.".len] == 'e') "emits" else "hears", rest[0..end] });
        }
    }
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(arena, "script. ");
    if (head.items.len != 0) try text.print(arena, "{s} ", .{head.items});
    if (functions.items.len != 0) try text.print(arena, "Functions: {s}. ", .{functions.items});
    if (events.items.len != 0) try text.print(arena, "Events: {s}.", .{events.items});
    return .{ .kind = .project_file, .names = try names(arena, path), .text = std.mem.trimEnd(u8, text.items, " "), .path = path };
}

test "a project's files answer with what is in them" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const door = (try file(arena, "scripts/door.lua",
        \\-- Opens when the brass key is used.
        \\local function swing(self) end
        \\function on_start(self)
        \\  zigame.on("key_used", function() zigame.emit("door_open") end)
        \\end
    )).?;
    try std.testing.expectEqualStrings("script. Opens when the brass key is used. Functions: swing, on_start. Events: emits door_open, hears key_used.", door.text);
    try std.testing.expectEqualStrings("door", door.names[1]);
    const scene = (try file(arena, "scenes/main.json",
        \\{"entities":[{"name":"Lamp","components":{"Light":{},"Transform":{}}}]}
    )).?;
    try std.testing.expectEqualStrings("scene of Lamp; components Light, Transform", scene.text);
    try std.testing.expectEqual(null, try file(arena, "scenes/broken.json", "{\"entities\":["));
}
