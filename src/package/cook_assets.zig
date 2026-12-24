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
const folder_walk = @import("../util/folder_walk.zig");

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
    var dir = try Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var list = List{ .arena = arena, .io = io, .dir = dir };
    // Normal maps of materials without heights, for `worn`: what a parent wears
    // is on every mesh under it, whose materials may be in another file, and
    // dirt lies in the hollows of the heights those maps add up to.
    var bare: std.ArrayList([]const u8) = .empty;
    var worn = false;
    var walker = try dir.walk(arena);
    defer folder_walk.end(&walker, io);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        const key = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, key, '\\', '/');
        if (asset_path.kindOf(key) == .gltf) {
            try list.items.append(arena, .{ .role = null, .key = key });
            continue;
        }
        const extension = std.fs.path.extension(key);
        if (!std.ascii.eqlIgnoreCase(extension, ".json") and !std.ascii.eqlIgnoreCase(extension, ".lua")) continue;
        const text = dir.readFileAlloc(io, entry.path, arena, .limited(64 << 20)) catch continue;
        worn = worn or namesField(text, "SurfaceWear");
        var maps = MapNames{ .text = text };
        while (maps.next()) |found| {
            if (!picture.isPicturePath(found.key)) continue;
            if (found.role == .single and maps.isRoughness(found.key)) continue;
            try list.add(found.role.?, found.key);
            if (found.role != .normal or maps.hasHeights()) continue;
            if (maps.makesHeights()) try list.add(.relief, found.key) else try bare.append(arena, found.key);
        }
    }
    if (worn) for (bare.items) |key| try list.add(.relief, key);
    return list.items.items;
}

/// What there is to make, each once.
const List = struct {
    arena: Allocator,
    io: std.Io,
    dir: Dir,
    items: std.ArrayList(Item) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,

    /// The picture at `key` as `role`, if it is there and not in the list yet.
    fn add(self: *List, role: texture_cook.Role, key: []const u8) !void {
        const name = try std.fmt.allocPrint(self.arena, "{t} {s}", .{ role, key });
        if ((try self.seen.getOrPut(self.arena, name)).found_existing) return;
        self.dir.access(self.io, key, .{}) catch return;
        try self.items.append(self.arena, .{ .role = role, .key = key });
    }
};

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
            while (start > 0 and isWord(before[start - 1])) start -= 1;
            const role = texture_cook.roleOf(before[start..]) orelse continue;
            const after = std.mem.trimStart(u8, self.text[sign + 1 ..], " \t\r\n");
            if (after.len == 0 or (after[0] != '"' and after[0] != '\'')) continue;
            const end = std.mem.indexOfScalarPos(u8, after, 1, after[0]) orelse return null;
            return .{ .role = role, .key = after[1..end] };
        }
        return null;
    }

    /// Whether the object the last name stands in names `key` as its
    /// metallic-roughness picture too, whose red is the occlusion then.
    pub fn isRoughness(self: *const MapNames, key: []const u8) bool {
        var names = MapNames{ .text = self.object() };
        while (names.next()) |other| if (other.role == .numbers and std.mem.eql(u8, other.key, key)) return true;
        return false;
    }

    /// Whether the object the last name stands in asks for depth and names no
    /// heights: those are made of its normal map then.
    pub fn makesHeights(self: *const MapNames) bool {
        return namesField(self.object(), "depth") and !self.hasHeights();
    }

    fn hasHeights(self: *const MapNames) bool {
        return namesField(self.object(), "height_texture");
    }

    /// The text of the object the last name stands in.
    fn object(self: *const MapNames) []const u8 {
        const start = std.mem.lastIndexOfScalar(u8, self.text[0..self.at], '{') orelse 0;
        const end = std.mem.indexOfScalarPos(u8, self.text, self.at, '}') orelse self.text.len;
        return self.text[start..end];
    }
};

/// Whether `text` holds `field` as a whole word.
fn namesField(text: []const u8, field: []const u8) bool {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, field)) |start| {
        at = start + field.len;
        if ((start == 0 or !isWord(text[start - 1])) and (at == text.len or !isWord(text[at]))) return true;
    }
    return false;
}

fn isWord(letter: u8) bool {
    return std.ascii.isAlphanumeric(letter) or letter == '_';
}
