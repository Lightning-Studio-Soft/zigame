//! **What an agent hears of old names** (docs/PROJECT_FORMAT.md -> "When a
//! name changes"): a call that says a tool, an argument, a component, a field
//! or a word the way an older zigame called it is served all the same, and its
//! answer says what it is called now, once for each name.
const std = @import("std");
const old_name = @import("../ecs/old_name.zig");

/// The old names one server has said already. Its calls are served side by
/// side, so it locks.
pub const Told = struct {
    mutex: std.Io.Mutex = .init,
    known: [max]u64 = undefined,
    len: usize = 0,

    /// Past it a name is said at every call, never kept quiet.
    pub const max: usize = 256;

    /// Whether `use` was not said before; from here on it was.
    fn isNew(self: *Told, io: std.Io, use: old_name.Use) bool {
        var hash = std.hash.Wyhash.init(@backingInt(use.kind));
        for ([_][]const u8{ use.owner, use.was }) |part| {
            hash.update(part);
            hash.update("\n");
        }
        const mark = hash.final();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (std.mem.indexOfScalar(u64, self.known[0..self.len], mark) != null) return false;
        if (self.len == max) return true;
        self.known[self.len] = mark;
        self.len += 1;
        return true;
    }
};

/// The words for the names in `heard` that `told` has not said yet (null: that
/// says none of them twice in one answer only), or null when there are none.
pub fn text(arena: std.mem.Allocator, io: std.Io, told: ?*Told, heard: *const old_name.Heard) error{OutOfMemory}!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (heard.uses()) |use| {
        if (told) |list| if (!list.isNew(io, use)) continue;
        try out.print(arena, "{s}{f}", .{ if (out.items.len == 0) "zigame: " else "; ", use });
    }
    if (out.items.len == 0) return null;
    try out.appendSlice(arena, ". The old name still works; use the new one from here on.");
    return out.items;
}

test {
    _ = @import("old_name_note_tests.zig");
}
