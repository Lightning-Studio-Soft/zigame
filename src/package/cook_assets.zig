//! **What a packaged game would otherwise make on the player's machine**
//! (docs/ASSETS.md → "Compressed textures", docs/PACKAGING.md): each model's
//! detail levels and each material picture's blocks, under the copied game's
//! own `.zigame/cooked/`, where its first load finds them.
//!
//! - It is read from the project, whose own `.zigame/cooked/` already has most
//!   of it from being played, and gains the rest: the next build is quick.
//! - A picture is made for what the project's files say it is: the maps a
//!   scene, prefab, material or script names by field (`texture_cook.roleOf`),
//!   and the pictures inside models. One a script puts together from parts is
//!   not found, and the game draws it as it is.
//! - The picture itself stays: a graphics card without these blocks draws it.
const std = @import("std");
const builtin = @import("builtin");
const asset_path = @import("../assets/asset_path.zig");
const import_settings = @import("../assets/import_settings.zig");
const cooked = @import("../assets/cooked.zig");
const cooker = @import("../assets/cooker.zig");
const decode = @import("../assets/decode.zig");
const picture = @import("../image/picture.zig");
const texture_cook = @import("../assets/texture_cook.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// Whether a build does it unless told otherwise.
pub const by_default = cooker.worthwhile;

pub const Report = struct {
    files: usize = 0,
    bytes: u64 = 0,
};

/// One model (`role` null), or one picture worn as `role`.
const Item = struct { role: ?texture_cook.Role, key: []const u8 };

/// Make what the game copied to `game_root` needs of the project at
/// `project_root` (both absolute), and say what that added.
pub fn cookInto(allocator: Allocator, io: std.Io, project_root: []const u8, game_root: []const u8) !Report {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const items = try itemsIn(arena, io, game_root);

    const carry = try std.mem.concat(arena, u8, &.{ game_root, std.fs.path.sep_str });
    var work = Work{ .io = io, .items = items, .project_root = project_root, .carry = carry };
    if (comptime builtin.single_threaded) {
        work.run();
    } else {
        const threads = @min(items.len, std.Thread.getCpuCount() catch 1, 16);
        const group = try arena.alloc(std.Thread, threads -| 1);
        var started: usize = 0;
        for (group) |*thread| {
            thread.* = std.Thread.spawn(.{}, Work.run, .{&work}) catch break;
            started += 1;
        }
        work.run();
        for (group[0..started]) |thread| thread.join();
    }

    var report = Report{};
    const folder = try std.fs.path.join(arena, &.{ game_root, cooked.folder });
    var dir = Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return report;
    defer dir.close(io);
    var files = dir.iterate();
    while (try files.next(io)) |entry| {
        report.files += 1;
        report.bytes += (try dir.statFile(io, entry.name, .{})).size;
    }
    return report;
}

const Work = struct {
    io: std.Io,
    items: []const Item,
    project_root: []const u8,
    carry: []const u8,
    next: std.atomic.Value(usize) = .init(0),

    fn run(self: *Work) void {
        const allocator = std.heap.page_allocator;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        while (true) {
            const index = self.next.fetchAdd(1, .monotonic);
            if (index >= self.items.len) return;
            self.make(arena.allocator(), self.items[index]) catch {};
            _ = arena.reset(.retain_capacity);
        }
    }

    fn make(self: *Work, allocator: Allocator, item: Item) !void {
        const source = decode.Source{
            .io = self.io,
            .allocator = allocator,
            .prepare = .{ .levels = item.role == null, .textures = .cook },
            .carry = self.carry,
        };
        const absolute = try std.fs.path.join(allocator, &.{ self.project_root, item.key });
        const settings = settings: {
            const sidecar = try std.mem.concat(allocator, u8, &.{ absolute, import_settings.suffix });
            break :settings decode.readSettings(source, sidecar, item.key);
        };
        if (item.role) |role| {
            _ = decode.decodeMap(source, item.key, absolute, settings, role);
        } else {
            _ = decode.decodeModel(source, item.key, absolute, settings);
        }
    }
};

/// Every model of the game at `root`, and every picture a map field names.
fn itemsIn(arena: Allocator, io: std.Io, root: []const u8) ![]const Item {
    var items: std.ArrayList(Item) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var dir = try Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const key = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, key, '\\', '/');
        if (asset_path.kindOf(key) == .gltf) {
            try items.append(arena, .{ .role = null, .key = key });
            continue;
        }
        const extension = std.fs.path.extension(key);
        if (!std.ascii.eqlIgnoreCase(extension, ".json") and !std.ascii.eqlIgnoreCase(extension, ".lua")) continue;
        const text = dir.readFileAlloc(io, entry.path, arena, .limited(64 << 20)) catch continue;
        var maps = MapNames{ .text = text };
        while (maps.next()) |found| {
            if (!picture.isPicturePath(found.key)) continue;
            const name = try std.fmt.allocPrint(arena, "{t} {s}", .{ found.role.?, found.key });
            if ((try seen.getOrPut(arena, name)).found_existing) continue;
            dir.access(io, found.key, .{}) catch continue;
            try items.append(arena, found);
        }
    }
    return items.items;
}

/// The maps a text names: `"normal_texture": "a.png"` in JSON,
/// `normal_texture = "a.png"` in Lua. Neither is parsed; what is no picture's
/// path is dropped by the caller.
pub const MapNames = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(self: *MapNames) ?Item {
        while (std.mem.indexOfAnyPos(u8, self.text, self.at, "=:")) |sign| {
            self.at = sign + 1;
            const before = std.mem.trimEnd(u8, self.text[0..sign], " \t\r\n\"']");
            var start = before.len;
            while (start > 0 and (std.ascii.isAlphanumeric(before[start - 1]) or before[start - 1] == '_')) start -= 1;
            const role = texture_cook.roleOf(before[start..]) orelse continue;
            const after = std.mem.trimStart(u8, self.text[sign + 1 ..], " \t\r\n");
            if (after.len == 0 or (after[0] != '"' and after[0] != '\'')) continue;
            const end = std.mem.indexOfScalarPos(u8, after, 1, after[0]) orelse return null;
            return .{ .role = role, .key = after[1..end] };
        }
        return null;
    }
};
