//! **A name that changed keeps working** (docs/PROJECT_FORMAT.md -> "When a
//! name changes"): what a component, a field, a word, a tool, an argument, a
//! command, a flag or a Lua function was called before, declared in one line
//! beside what it is called now.
//!
//! ```zig
//! .{ .name = "reach", .was = &.{.{ .name = "range", .since = "1.2.0" }}, … }
//! ```
//!
//! Every reader takes both names and every writer writes the new one. Whoever
//! made the call hears about it: the lookup that went through an old name tells
//! the `Heard` its thread listens with, and the door (a tool's answer, a
//! command's stderr, a script's log, `zigame check`) says it once. A lookup
//! that finds the new name never comes here, so nothing pays for old ones.
//!
//! Pure: no allocation, no I/O. The strings are the tables' own.
const std = @import("std");

/// What a thing was called before.
pub const OldName = struct {
    name: []const u8,
    /// The release that renamed it (`"1.2.0"`): `zigame upgrade` past it
    /// writes the new name in a project from before it.
    since: []const u8,
};

/// A word an enum field took before, declared in the enum itself:
///
/// ```zig
/// pub const Shape = enum(u8) {
///     box,
///     ball,
///     pub const was = [_]OldWord{.{ .word = "cube", .now = "box", .since = "1.2.0" }};
/// };
/// ```
pub const OldWord = struct {
    word: []const u8,
    now: []const u8,
    since: []const u8,
};

/// What was renamed.
pub const Kind = enum { component, field, word, tool, argument, command, flag, lua, setting };

/// One use of an old name: what was said, and what it is called now.
pub const Use = struct {
    kind: Kind,
    /// What it is a part of: a field's component, a word's `Component.field`,
    /// an argument's tool, a flag's command. "" when it stands alone.
    owner: []const u8 = "",
    was: []const u8,
    now: []const u8,
    since: []const u8,

    /// The sentence every door says: `Grip.range is called Grip.reach since
    /// zigame 1.2.0`.
    pub fn format(self: Use, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.kind) {
            .component => try writer.print("the component {s} is called {s}", .{ self.was, self.now }),
            .field => try writer.print("{s}.{s} is called {s}.{s}", .{ self.owner, self.was, self.owner, self.now }),
            .word => try writer.print("{s}'s word \"{s}\" is \"{s}\"", .{ self.owner, self.was, self.now }),
            .tool => try writer.print("the tool {s} is called {s}", .{ self.was, self.now }),
            .argument => try writer.print("{s}'s argument \"{s}\" is called \"{s}\"", .{ self.owner, self.was, self.now }),
            .command => try writer.print("`zigame {s}` is `zigame {s}`", .{ self.was, self.now }),
            .flag => try writer.print("{s} is called {s}", .{ self.was, self.now }),
            .lua => try writer.print("{s} is called {s}", .{ self.was, self.now }),
            .setting => {
                const dot: []const u8 = if (self.owner.len == 0) "" else ".";
                try writer.print("project.json's \"{s}{s}{s}\" is called \"{s}{s}{s}\"", .{ self.owner, dot, self.was, self.owner, dot, self.now });
            },
        }
        try writer.print(" since zigame {s}", .{self.since});
    }

    pub fn eql(self: Use, other: Use) bool {
        return self.kind == other.kind and std.mem.eql(u8, self.owner, other.owner) and std.mem.eql(u8, self.was, other.was);
    }
};

/// The old names one call went through, each once, for its door to say.
pub const Heard = struct {
    list: [max]Use = undefined,
    len: usize = 0,

    /// More than one call uses; past it the rest go unsaid until these are fixed.
    pub const max: usize = 16;

    pub fn uses(self: *const Heard) []const Use {
        return self.list[0..self.len];
    }

    /// Keep `use` unless it is here already. True when it is new.
    pub fn add(self: *Heard, use: Use) bool {
        for (self.uses()) |known| if (known.eql(use)) return false;
        if (self.len == max) return false;
        self.list[self.len] = use;
        self.len += 1;
        return true;
    }
};

threadlocal var listener: ?*Heard = null;

/// Hear this thread's old names in `to` from here on; the answer is who heard
/// them before, to put back:
///
/// ```zig
/// var heard: old_name.Heard = .{};
/// const before = old_name.listen(&heard);
/// defer _ = old_name.listen(before);
/// ```
pub fn listen(to: ?*Heard) ?*Heard {
    const before = listener;
    listener = to;
    return before;
}

/// Who hears this thread's old names, for a call that runs on another one
/// (`ops/mailbox.zig` hands it over with the request).
pub fn listening() ?*Heard {
    return listener;
}

/// A lookup went through an old name.
pub fn tell(use: Use) void {
    if (listener) |heard| _ = heard.add(use);
}

/// The one of `olds` spelled `name`.
pub fn find(olds: []const OldName, name: []const u8) ?OldName {
    for (olds) |old| if (std.mem.eql(u8, old.name, name)) return old;
    return null;
}

/// **Whether the old name `key` says nothing here**, because what it is called
/// `now` is said too, or a newer one of its old names (`olds`, the newest
/// first). `said` is what holds the names, with a `contains`. Where they stand
/// is no part of it: a script's table has no order.
///
/// Whoever reads a component asks this of each name in it, a scene's load and
/// a script's `set` too: what never had another name costs one branch.
pub inline fn isSaidAnew(said: anytype, key: []const u8, now: []const u8, olds: []const OldName) bool {
    return olds.len != 0 and isSaidByNewer(said, key, now, olds);
}

fn isSaidByNewer(said: anytype, key: []const u8, now: []const u8, olds: []const OldName) bool {
    if (std.mem.eql(u8, key, now)) return false;
    if (said.contains(now)) return true;
    for (olds) |old| {
        if (std.mem.eql(u8, old.name, key)) return false;
        if (said.contains(old.name)) return true;
    }
    return false;
}

/// `checkSince` for the old names of one thing, which are declared the newest
/// first (`isSaidAnew`).
pub fn checkList(comptime where: []const u8, comptime olds: []const OldName) void {
    for (olds, 0..) |old, index| {
        checkSince(where ++ "." ++ old.name, old.since);
        if (index > 0) checkNewestFirst(where, olds[index - 1].since, old.since);
    }
}

/// A compile error when `next` is a later release than `since`, which stands
/// before it.
pub fn checkNewestFirst(comptime where: []const u8, comptime since: []const u8, comptime next: []const u8) void {
    const first = std.SemanticVersion.parse(since) catch unreachable;
    const second = std.SemanticVersion.parse(next) catch unreachable;
    if (second.order(first) == .gt) @compileError(where ++ ": the old name of " ++ next ++ " goes before the one of " ++ since ++ ", the newest first");
}

/// A table row that could not work is a compile error: an old name that is
/// still somebody's name, a word renamed to one that is not there, a release
/// that is not one.
pub fn checkSince(comptime where: []const u8, comptime since: []const u8) void {
    const version = std.SemanticVersion.parse(since) catch
        @compileError(where ++ ": \"" ++ since ++ "\" is not a release (\"1.2.0\")");
    if (version.pre != null or version.build != null) @compileError(where ++ ": name the release, not a pre-release");
}

test {
    _ = @import("old_name_tests.zig");
}
