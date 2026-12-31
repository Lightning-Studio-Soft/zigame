//! **What in a project is written the way an older zigame wrote it**
//! (docs/PROJECT_FORMAT.md -> "When a name changes", "Every file's number"): a
//! file whose format changed since, and a component, field, word or setting that
//! goes by another name now, in a scene, in `project.json`, in a script and in
//! what calls zigame (`old_calls.zig`). All of it still works. `zigame check`
//! lists it with its line (`checkProject`), and `zigame upgrade` writes it anew
//! (`upgrade_migrate.zig`), both through `Look.namesIn` and `formats.forward`.
//!
//! A package's files are left alone: they are its author's, and `project.json`
//! pins them by their hash.
const std = @import("std");
const formats = @import("formats.zig");
const old_calls = @import("old_calls.zig");
const old_keys = @import("old_keys.zig");
const manifest_mod = @import("manifest.zig");
const upgrade_files = @import("upgrade_files.zig");
const old_names = @import("../scene/old_names.zig");
const serialization = @import("../scene/serialization.zig");
const components = @import("../components/mod.zig");
const material_file = @import("../assets/material_file.zig");
const states_machine = @import("../animation/states_machine.zig");
const lua_old_names = @import("../scripting/lua_old_names.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Project = @import("project.zig").Project;
const blocking_io = @import("../util/blocking_io.zig");
const folder_walk = @import("../util/folder_walk.zig");

const Allocator = std.mem.Allocator;

/// The largest file looked at.
pub const max_bytes = serialization.max_scene_bytes;

/// Why nobody looked for what changed in a file, for whoever has to do it.
pub const unread = struct {
    const start = "not looked at for old names, and `zigame upgrade` leaves it as it is: ";
    pub const not_lua = start ++ "it can't be read as Lua";
    pub const too_large = start ++ std.fmt.comptimePrint("it is larger than {d} MB", .{max_bytes >> 20});
};

/// Whether there is anything to look for at all. Not today: then a project's
/// files are not even listed.
pub fn any(registry: *const ComponentRegistry) bool {
    return !formats.none() or manifest_mod.oldKeys().len != 0 or lua_old_names.any(registry) or old_calls.any();
}

/// What a project's files are looked through with.
pub const Look = struct {
    registry: *const ComponentRegistry,
    /// What the project's scripts call their own, read once for all of them.
    own: lua_old_names.Own = .{},

    /// For the project at `root`. In `arena`.
    pub fn at(arena: Allocator, root: []const u8, registry: *const ComponentRegistry) error{OutOfMemory}!Look {
        var self: Look = .{ .registry = registry };
        if (!lua_old_names.any(registry)) return self;
        var one_file: std.heap.ArenaAllocator = .init(arena);
        defer one_file.deinit();
        // A package's too: what it hands a script has the methods it gives it.
        for (try paths(arena, root, isLua)) |path| {
            _ = one_file.reset(.retain_capacity);
            switch (try read(one_file.allocator(), root, path)) {
                .bytes => |bytes| try self.own.add(arena, bytes),
                .too_large, .gone => {},
            }
        }
        return self;
    }

    /// Every old name in `bytes`, the file at `path`, in its order. In `arena`.
    /// `error.NotLua` for a script that can't be read (`unread`).
    pub fn namesIn(self: *const Look, arena: Allocator, path: []const u8, bytes: []const u8) error{ OutOfMemory, NotLua }![]const old_names.Found {
        if (isScript(path)) return if (lua_old_names.any(self.registry)) lua_old_names.find(arena, self.registry, &self.own, bytes) else &.{};
        if (isCall(path)) {
            if (!old_calls.any()) return &.{};
            if (old_calls.isRules(path)) return old_calls.inRules(arena, path, bytes);
            return if (old_calls.isScript(path)) old_calls.inScript(arena, bytes) else old_calls.inOthersRules(arena, bytes);
        }
        return switch (whichAt(path) orelse return &.{}) {
            .scene, .snapshot => old_names.find(arena, self.registry, .entities, bytes),
            .material => if (try isMaterial(arena, bytes)) old_names.find(arena, self.registry, .{ .component = &components.material_meta }, bytes) else &.{},
            .machine => old_names.find(arena, self.registry, .{ .component = &states_machine.meta }, bytes),
            .project => old_keys.find(arena, manifest_mod.oldKeys(), bytes),
            else => &.{},
        };
    }
};

fn isLua(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".lua");
}

/// Whether the file at `path` is a script of the project's own.
fn isScript(path: []const u8) bool {
    return isLua(path) and formats.inPackage(path) == null;
}

fn isCall(path: []const u8) bool {
    return (old_calls.isRules(path) or old_calls.isScript(path) or old_calls.isOthersRules(path)) and formats.inPackage(path) == null;
}

/// Whether the file at `path` is one an old name is looked for in.
pub fn looksInto(path: []const u8) bool {
    return isScript(path) or isCall(path) or whichAt(path) != null;
}

/// What the file at `path` is when an older zigame's is written anew, or null
/// for one that is left as it is.
pub fn whichAt(path: []const u8) ?formats.Which {
    if (formats.inPackage(path) != null) return null;
    const which = formats.whichAt(path) orelse return null;
    return if (formats.staysAsWritten(which)) null else which;
}

/// The file at `path` written anew by the steps up to `version` (`formats.forward`).
/// A file whose number no reader takes is left for its reader to refuse.
pub fn forward(arena: Allocator, path: []const u8, bytes: []const u8, version: ?[]const u8, took: *std.ArrayList(*const formats.Step)) error{OutOfMemory}!?[]const u8 {
    const which = whichAt(path) orelse return null;
    if (which == .material and !try isMaterial(arena, bytes)) return null;
    return formats.forward(arena, which, bytes, version, took) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NewerFile, error.NoNumber => null,
    };
}

/// A game may keep JSON of its own under `assets/`: only what reads as a
/// material is one.
fn isMaterial(arena: Allocator, bytes: []const u8) error{OutOfMemory}!bool {
    var diag: material_file.Diag = .{};
    _ = material_file.parse(arena, bytes, &diag) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
    return true;
}

/// Whether an upgrade would write any file of the project at `root` anew.
pub fn anyToWrite(allocator: Allocator, root: []const u8, registry: *const ComponentRegistry) error{OutOfMemory}!bool {
    if (!any(registry)) return false;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var one_file: std.heap.ArenaAllocator = .init(allocator);
    defer one_file.deinit();
    const look: Look = try .at(arena, root, registry);
    for (try paths(arena, root, looksInto)) |path| {
        _ = one_file.reset(.retain_capacity);
        const bytes = switch (try read(one_file.allocator(), root, path)) {
            .bytes => |bytes| bytes,
            .too_large, .gone => continue,
        };
        var took: std.ArrayList(*const formats.Step) = .empty;
        if (try forward(one_file.allocator(), path, bytes, null, &took) != null) return true;
        const found = look.namesIn(one_file.allocator(), path, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotLua => continue,
        };
        for (found) |one| if (one.left.len == 0) return true;
    }
    return false;
}

/// The file at `path` as it is on disk (`Project.readFile` answers a
/// `project.json` of today's).
fn read(arena: Allocator, root: []const u8, path: []const u8) error{OutOfMemory}!union(enum) { bytes: []const u8, too_large, gone } {
    const absolute = try std.fs.path.join(arena, &.{ root, path });
    const io = blocking_io.io();
    const file = std.Io.Dir.cwd().statFile(io, absolute, .{}) catch return .gone;
    if (file.size >= max_bytes) return .too_large;
    return .{ .bytes = std.Io.Dir.cwd().readFileAlloc(io, absolute, arena, .limited(max_bytes)) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => .too_large,
        else => .gone,
    } };
}

/// **What `zigame check` says of it**: a warning for each file in an older
/// format, and one for each old name in a file, at the first line that says it;
/// one the upgrade leaves for somebody to look at is named at every line, and
/// so is a file nobody looked into.
pub fn checkProject(allocator: Allocator, collector: anytype, project: *const Project, registry: *const ComponentRegistry) error{OutOfMemory}!void {
    if (!any(registry)) return;
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var one_file: std.heap.ArenaAllocator = .init(allocator);
    defer one_file.deinit();
    const look: Look = try .at(arena, project.root, registry);
    for (try paths(arena, project.root, looksInto)) |path| {
        _ = one_file.reset(.retain_capacity);
        const scratch = one_file.allocator();
        const bytes = switch (try read(scratch, project.root, path)) {
            .bytes => |bytes| bytes,
            .too_large => {
                try collector.add(.warn, path, null, "{s}", .{unread.too_large});
                continue;
            },
            .gone => continue,
        };
        var took: std.ArrayList(*const formats.Step) = .empty;
        if (try forward(scratch, path, bytes, null, &took) != null) {
            for (took.items) |step| try collector.add(.warn, path, null, "written before zigame {s}: {s}. It is read as it is, and `zigame upgrade` writes it anew", .{ step.since, step.what });
        }
        const found = look.namesIn(scratch, path, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotLua => {
                try collector.add(.warn, path, null, "{s}", .{unread.not_lua});
                continue;
            },
        };
        for (found, 0..) |one, index| {
            const line = std.math.cast(u32, one.line);
            if (one.left.len != 0) {
                try collector.add(.warn, path, line, "{f}. {s}", .{ one.use, one.left });
                continue;
            }
            var more: usize = 0;
            const first = for (found, 0..) |other, position| {
                if (other.left.len != 0 or !other.use.eql(one.use)) continue;
                if (position < index) break false;
                more += @intFromBool(position != index);
            } else true;
            if (!first) continue;
            var again: [48]u8 = undefined;
            try collector.add(.warn, path, line, "{f}{s}. {s}, and `zigame upgrade` writes the new one", .{
                one.use,
                if (more == 0) "" else std.fmt.bufPrint(&again, " (here and {d} more {s})", .{ more, if (more == 1) "time" else "times" }) catch "",
                if (one.said_twice)
                    "A newer name of it is here too, so what this one says is not read"
                else if (one.use.kind == .tool)
                    "A rule under the old name does nothing"
                else
                    "The old name still works",
            });
        }
    }
}

/// The project-relative path of every file under `root` that `wanted` says yes
/// to, sorted.
pub fn paths(arena: Allocator, root: []const u8, comptime wanted: fn (path: []const u8) bool) error{OutOfMemory}![]const []const u8 {
    const io = blocking_io.io();
    var found: std.ArrayList([]const u8) = .empty;
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var walker = try dir.walkSelectively(arena);
    defer folder_walk.end(&walker, io);
    while (walker.next(io) catch null) |entry| {
        const path = try arena.dupe(u8, entry.path);
        if (std.fs.path.sep != '/') std.mem.replaceScalar(u8, path, std.fs.path.sep, '/');
        switch (entry.kind) {
            .directory => if (!upgrade_files.leftOut(path)) walker.enter(io, entry) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory,
            .file => if (wanted(path)) try found.append(arena, path),
            else => {},
        }
    }
    std.mem.sort([]const u8, found.items, {}, struct {
        fn before(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.before);
    return found.items;
}

test {
    _ = @import("old_ways_tests.zig");
    _ = @import("old_calls.zig");
}
