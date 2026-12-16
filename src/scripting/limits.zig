//! The scripting sandbox's memory cap. Lua allocates every byte it uses through
//! the allocator it was given, so wrapping that allocator is the whole mechanism:
//! past the cap the wrapper returns null, Lua turns that into a normal
//! `not enough memory` error inside the enclosing pcall, and the engine keeps
//! running. Nothing here can panic.
const std = @import("std");
const zlua = @import("zlua");

const Alignment = std.mem.Alignment;

/// **Lua for the two standard functions that loop in C** — where the
/// instruction hook never runs — bounded before they start:
/// `string.rep("", 1 << 62)` passes Lua's own size check (the result is empty)
/// and then loops 2^62 times, and `table.move` walks any range; a
/// `zigame.fields` default of `(""):rep(1e18)` hung the editor at project open.
/// Run once in a new state, before any script (`installBounds`); both keep
/// their answers for every count up to `max_repeats`.
pub const bounded_libraries =
    \\local rep, move, error, tonumber = string.rep, table.move, error, tonumber
    \\local limit = 16777216
    \\string.rep = function(s, n, sep)
    \\  local count = tonumber(n)
    \\  if count and count > limit then error("string.rep: at most " .. limit .. " repeats", 2) end
    \\  return rep(s, n, sep)
    \\end
    \\table.move = function(a1, f, e, t, a2)
    \\  local first, last = tonumber(f), tonumber(e)
    \\  if first and last and last - first >= limit then error("table.move: at most " .. limit .. " elements", 2) end
    \\  return move(a1, f, e, t, a2)
    \\end
;

/// The most repeats `string.rep` and elements `table.move` take.
pub const max_repeats: u32 = 16777216;

/// Replace `string.rep` and `table.move` in `lua`'s own libraries with the
/// bounded ones (`bounded_libraries`). The string metatable's `__index` is the
/// same table, so `("x"):rep(n)` is bounded too. False when the chunk failed.
pub fn installBounds(lua: *zlua.Lua) bool {
    lua.loadBuffer(bounded_libraries, "=limits", .text) catch {
        lua.pop(1);
        return false;
    };
    lua.protectedCall(.{ .args = 0, .results = 0 }) catch {
        lua.pop(1);
        return false;
    };
    return true;
}

/// An allocator that refuses to hand out more than `limit` live bytes.
///
/// The instance must not move once a Lua state has been created from it: the
/// state keeps the `*MemoryLimiter` as its allocator context.
pub const MemoryLimiter = struct {
    child: std.mem.Allocator,
    /// Most live bytes a script may hold at once.
    limit: usize,
    /// Extra bytes allowed while `strict` is false, i.e. while the engine (not
    /// a script) is building Lua values. Those calls run outside a pcall, where
    /// a Lua memory error would abort the process.
    reserve: usize = 1024 * 1024,
    /// True while script code is running: only `limit` bytes are available.
    strict: bool = false,
    /// Live bytes handed out right now.
    used: usize = 0,
    /// The high-water mark (diagnostics; the editor can show it).
    peak: usize = 0,
    /// Allocations refused because of the cap (a non-zero count means a script
    /// hit the limit, even if it recovered).
    refusals: u32 = 0,
    /// Blocks handed out since the start: what scripts and the bindings ask
    /// for, so what the collector has to clean up after them, wherever the
    /// memory came from (docs/TESTING.md → "What is counted, and what is not").
    blocks: u64 = 0,

    /// The `std.mem.Allocator` to hand to `Lua.init`.
    pub fn allocator(self: *MemoryLimiter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn take(self: *MemoryLimiter, bytes: usize) bool {
        const cap = if (self.strict) self.limit else self.limit + self.reserve;
        if (self.used + bytes > cap) {
            self.refusals += 1;
            return false;
        }
        self.used += bytes;
        if (self.used > self.peak) self.peak = self.used;
        return true;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *MemoryLimiter = @ptrCast(@alignCast(ctx));
        if (!self.take(len)) return null;
        const result = self.child.rawAlloc(len, alignment, ret_addr);
        if (result == null) self.used -= len else self.blocks += 1;
        return result;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *MemoryLimiter = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.take(new_len - memory.len)) return false;
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) {
            if (new_len > memory.len) self.used -= new_len - memory.len;
            return false;
        }
        if (new_len < memory.len) self.used -= memory.len - new_len;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *MemoryLimiter = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len and !self.take(new_len - memory.len)) return null;
        const result = self.child.rawRemap(memory, alignment, new_len, ret_addr);
        if (result == null) {
            if (new_len > memory.len) self.used -= new_len - memory.len;
            return null;
        }
        if (new_len < memory.len) self.used -= memory.len - new_len;
        if (result.? != memory.ptr) self.blocks += 1;
        return result;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *MemoryLimiter = @ptrCast(@alignCast(ctx));
        self.used -= memory.len;
        self.child.rawFree(memory, alignment, ret_addr);
    }
};
