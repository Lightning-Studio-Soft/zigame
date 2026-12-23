//! **A key of `project.json` that has another name now** (docs/PROJECT_FORMAT.md
//! -> "When a name changes"). It is said beside the new one, in the struct that
//! holds it:
//!
//!     pub const Window = struct {
//!         full_screen: bool = false,
//!         pub const was = [_]old_keys.Was{.{ .key = "fullscreen", .now = "full_screen", .since = "1.2.0" }};
//!     };
//!
//! `of(Manifest)` gathers them with where each is. The file is read as if it
//! said the new name (`manifest.today`), `zigame check` names the line, and
//! `zigame upgrade` rewrites it: only the name's own bytes. Where a file says
//! a newer name of a key too, the older one says nothing and is taken out.
const std = @import("std");
const old_name = @import("../ecs/old_name.zig");
const old_names = @import("../scene/old_names.zig");
const json_rewrite = @import("../util/json_rewrite.zig");

const Allocator = std.mem.Allocator;
/// The names an object says, and of each whether it is there more than once.
const Names = std.StringHashMapUnmanaged(bool);

/// One old name of a struct's key. Of two of one key the newer stands first.
pub const Was = struct {
    key: []const u8,
    now: []const u8,
    /// The version that renamed it.
    since: []const u8,
};

/// An old name and where it stands: `window.fullscreen`, `input.actions[].keys`
/// for a key of each entry of a list.
pub const OldKey = struct {
    path: []const u8,
    now: []const u8,
    since: []const u8,

    /// The key itself.
    fn name(self: *const OldKey) []const u8 {
        return self.path[self.parent().len..];
    }

    /// What stands before it, the dot included: "" for a key of the file.
    fn parent(self: *const OldKey) []const u8 {
        return self.path[0..if (std.mem.lastIndexOfScalar(u8, self.path, '.')) |dot| dot + 1 else 0];
    }
};

/// Every old key declared in `T` and in what it holds.
pub fn of(comptime T: type) []const OldKey {
    comptime {
        @setEvalBranchQuota(100_000);
        var found: []const OldKey = &.{};
        gather(T, "", &found, 0);
        return found;
    }
}

fn gather(comptime T: type, comptime path: []const u8, comptime found: *[]const OldKey, comptime depth: usize) void {
    if (depth == 8) return;
    switch (@typeInfo(T)) {
        .optional => |optional| gather(optional.child, path, found, depth),
        .pointer => |pointer| if (pointer.size == .slice and pointer.child != u8) gather(pointer.child, path ++ "[]", found, depth + 1),
        .@"struct" => |info| {
            // A type that reads its own JSON keeps its keys to itself.
            if (@hasDecl(T, "jsonParse")) return;
            const before = if (path.len == 0) "" else path ++ ".";
            if (@hasDecl(T, "was")) for (T.was, 0..) |was, index| {
                for (T.was[0..index]) |newer| if (std.mem.eql(u8, newer.now, was.now)) old_name.checkNewestFirst("project.json " ++ was.now, newer.since, was.since);
                for (info.field_names) |name| {
                    if (std.mem.eql(u8, name, was.key)) @compileError("project.json: \"" ++ before ++ was.key ++ "\" is still a key, so it is no old name");
                }
                if (!@hasField(T, was.now)) @compileError("project.json: \"" ++ before ++ was.key ++ "\" is renamed to \"" ++ was.now ++ "\", which is no key");
                old_name.checkSince("project.json " ++ was.key, was.since);
                found.* = found.* ++ &[_]OldKey{.{ .path = before ++ was.key, .now = was.now, .since = was.since }};
            };
            for (info.field_names, info.field_types) |name, Field| gather(Field, before ++ name, found, depth + 1);
        },
        else => {},
    }
}

/// Every old key `json` says, in its order. In `arena`.
pub fn find(arena: Allocator, keys: []const OldKey, json: []const u8) error{OutOfMemory}![]const old_names.Found {
    if (keys.len == 0) return &.{};
    const root = (try json_rewrite.read(arena, json)) orelse return &.{};
    var walk: Walk = .{ .arena = arena, .keys = keys, .json = json };
    try walk.node(&root, "");
    var line: usize = 1;
    var counted: usize = 0;
    for (walk.found.items) |*found| {
        line += std.mem.count(u8, json[counted..found.start], "\n");
        counted = found.start;
        found.line = line;
    }
    return walk.found.items;
}

const Walk = struct {
    arena: Allocator,
    keys: []const OldKey,
    json: []const u8,
    found: std.ArrayList(old_names.Found) = .empty,

    fn node(self: *Walk, at: *const json_rewrite.Node, path: []const u8) error{OutOfMemory}!void {
        switch (at.what) {
            .array => |items| {
                const inside = try std.fmt.allocPrint(self.arena, "{s}[]", .{path});
                for (items) |*item| try self.node(item, inside);
            },
            .object => |members| try self.object(members, path),
            else => {},
        }
    }

    fn object(self: *Walk, members: []const json_rewrite.Member, path: []const u8) error{OutOfMemory}!void {
        const before = if (path.len == 0) "" else try std.fmt.allocPrint(self.arena, "{s}.", .{path});
        const olds = try self.arena.alloc(?*const OldKey, members.len);
        var names: Names = .empty;
        for (members) |member| {
            const name = try names.getOrPut(self.arena, member.key);
            name.value_ptr.* = name.found_existing;
        }
        // A file says a key twice and is still read only where nobody knows the
        // key (`manifest.repeatedKey`): two notes to oneself. It stays, and the
        // others get their names.
        for (members, olds) |member, *old| old.* = if (names.get(member.key).?) null else self.oldKey(before, member.key);
        const gone = try self.arena.alloc(bool, members.len);
        var last_kept: usize = 0;
        for (olds, gone, 0..) |old, *is_gone, index| {
            is_gone.* = if (old) |key| self.isSaidAnew(&names, key) else false;
            if (!is_gone.*) last_kept = index;
        }
        for (members, olds, gone, 0..) |*member, old, is_gone, index| {
            const key = old orelse {
                try self.below(member, before, member.key);
                continue;
            };
            try self.found.append(self.arena, .{
                .use = .{ .kind = .setting, .owner = path, .was = member.key, .now = key.now, .since = key.since },
                .line = 0,
                // One that goes takes a comma with it: up to the next member, or
                // from the end of the one before when nothing is kept after it.
                .start = if (!is_gone or index < last_kept) member.start else members[index - 1].node.end,
                .end = if (!is_gone) member.key_end else if (index < last_kept) members[index + 1].start else member.node.end,
                .with = if (is_gone) "" else try std.fmt.allocPrint(self.arena, "{f}", .{std.json.fmt(key.now, .{})}),
                .said_twice = is_gone,
            });
            // What a renamed key holds may have old names of its own.
            if (!is_gone) try self.below(member, before, key.now);
        }
    }

    /// Look into what the key `name` of the object at `before` holds. A name with
    /// a dot or a bracket in it is no key of a struct, whatever its path looks like.
    fn below(self: *Walk, member: *const json_rewrite.Member, before: []const u8, name: []const u8) error{OutOfMemory}!void {
        switch (member.node.what) {
            .object, .array => if (std.mem.indexOfAny(u8, name, ".[") == null) {
                try self.node(&member.node, try std.mem.concat(self.arena, u8, &.{ before, name }));
            },
            else => {},
        }
    }

    /// The old key `name` of the object at `before`.
    fn oldKey(self: *const Walk, before: []const u8, name: []const u8) ?*const OldKey {
        for (self.keys) |*key| {
            if (std.mem.eql(u8, key.name(), name) and std.mem.eql(u8, key.parent(), before)) return key;
        }
        return null;
    }

    /// `old_name.isSaidAnew` of `old`, which is among `names`. An old name that
    /// is there twice says nothing here either.
    fn isSaidAnew(self: *const Walk, names: *const Names, old: *const OldKey) bool {
        if (names.contains(old.now)) return true;
        for (self.keys) |*key| {
            if (key == old) return false;
            const twice = names.get(key.name()) orelse continue;
            if (!twice and std.mem.eql(u8, key.now, old.now) and std.mem.eql(u8, key.parent(), old.parent())) return true;
        }
        unreachable;
    }
};

/// `json` in the keys' new names: itself when it says no old one.
pub fn rewrite(arena: Allocator, keys: []const OldKey, json: []const u8) error{OutOfMemory}![]const u8 {
    return old_names.rewrite(arena, json, try find(arena, keys, json));
}

test {
    _ = @import("old_keys_tests.zig");
}
