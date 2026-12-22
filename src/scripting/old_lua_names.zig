//! **The names of the script API that were something else before**
//! (docs/PROJECT_FORMAT.md -> "When a name changes"). A row keeps a script that
//! says the old one working: it reads today's, the log says so once with the
//! script's line (`old_lua.zig`), `zigame check` lists every use and `zigame
//! upgrade` rewrites them (`lua_old_names.zig`).
//!
//! A name is written as `src/surface/` writes it, both sides the same way:
//!
//! - `zigame.world.locate` or `zigame.nav`: a function, or a whole table;
//! - `entity:shift`, `handle:stop`: a method;
//! - `script:on_frame`: a function a script defines for the engine to call.
//!
//! A component, a field or a word has its old name beside it in its own
//! descriptor (`ecs/component_meta.zig`), which scripts go through too.
const std = @import("std");
const builtin = @import("builtin");
const old_name = @import("../ecs/old_name.zig");

pub const OldLua = struct { name: []const u8, now: []const u8, since: []const u8 };

/// Every one there is. None today: no release since 1.0.0 renamed any.
pub const names = [_]OldLua{};

/// What a name's row is about, by how it is written.
pub const Kind = enum {
    path,
    entity,
    handle,
    callback,

    /// What such a name starts with.
    pub fn prefix(self: Kind) []const u8 {
        return switch (self) {
            .path => "",
            .entity => "entity:",
            .handle => "handle:",
            .callback => "script:",
        };
    }

    pub fn of(name: []const u8) Kind {
        for ([_]Kind{ .entity, .handle, .callback }) |kind| if (std.mem.startsWith(u8, name, kind.prefix())) return kind;
        return .path;
    }
};

pub fn all() []const OldLua {
    return if (builtin.is_test and pretended.len != 0) pretended else &names;
}

/// The row of the old name `<prefix><name>`.
pub fn find(prefix: []const u8, name: []const u8) ?*const OldLua {
    for (all()) |*row| {
        if (row.name.len == prefix.len + name.len and std.mem.startsWith(u8, row.name, prefix) and std.mem.endsWith(u8, row.name, name)) return row;
    }
    return null;
}

pub fn use(row: *const OldLua) old_name.Use {
    return .{ .kind = .lua, .was = row.name, .now = row.now, .since = row.since };
}

/// The rows a test puts in place of `names`.
var pretended: []const OldLua = &.{};

/// Pretend `list`, until the answer is handed to `pretend` again. A script
/// runtime made meanwhile keeps it. Only a test build looks at it.
pub fn pretend(list: []const OldLua) []const OldLua {
    defer pretended = list;
    return pretended;
}

comptime {
    for (names) |row| {
        old_name.checkSince(row.name, row.since);
        if (Kind.of(row.name) != Kind.of(row.now)) @compileError(row.name ++ " cannot become " ++ row.now ++ ": one is a method and the other is not");
    }
}
