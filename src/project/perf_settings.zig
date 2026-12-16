//! **The frame budget a game is held to** (`project.json` → `perf`,
//! docs/PROJECT_FORMAT.md → "Performance budget").
//!
//! ```json
//! "perf": { "budget_ms": 16.6, "memory_budget_mb": 1024 }
//! ```
//!
//! ONE number, the milliseconds a frame may take — the tick plus the render —
//! before the editor's perf overlay draws its budget line red and a sustained
//! breach becomes a chat warning (`harness/perf.zig`). 16.6 ms is a 60 Hz
//! frame; a 30 Hz game says 33.3, a 120 Hz one 8.3. Not a per-system budget:
//! the display sets one number, and which system took it is what the warning
//! answers without anyone having to split it eight ways first.
//!
//! `memory_budget_mb` (Phase 18) is the same idea for memory: the megabytes
//! the game may hold — GPU textures, meshes, the ECS, the Lua heap and decoded
//! audio together — before the overlay's memory line goes red and a sustained
//! breach warns. Absent (the default) holds memory to nothing.
//!
//! Pure data and validation, no I/O and no renderer: browser-clean like the
//! rest of `project/`'s models.
const std = @import("std");

pub const Error = error{InvalidPerfSettings};

/// A 60 Hz frame, and the status strip's perf line's number since it landed.
pub const default_budget_ms: f64 = 16.6;
/// Below a millisecond no frame of anything fits, and above a second it is
/// not a frame rate any more; both are typos.
pub const min_budget_ms: f64 = 1;
pub const max_budget_ms: f64 = 1000;
/// A memory budget below 16 MB is smaller than the engine itself, and one
/// above 256 GB is more than any machine a game runs on: both are typos.
pub const min_memory_budget_mb: f64 = 16;
pub const max_memory_budget_mb: f64 = 262_144;

pub const Settings = struct {
    /// Milliseconds one frame may take.
    budget_ms: f64 = default_budget_ms,
    /// Megabytes the game may hold (`harness/perf.MemoryCategory`, all of
    /// them); null holds memory to nothing.
    memory_budget_mb: ?f64 = null,

    /// Refuse a budget no game could mean.
    pub fn validate(self: Settings) Error!void {
        if (!std.math.isFinite(self.budget_ms) or self.budget_ms < min_budget_ms or self.budget_ms > max_budget_ms) {
            return error.InvalidPerfSettings;
        }
        if (self.memory_budget_mb) |memory| {
            if (!std.math.isFinite(memory) or memory < min_memory_budget_mb or memory > max_memory_budget_mb) {
                return error.InvalidPerfSettings;
            }
        }
    }

    /// The settings as the doors print them (`get_perf_settings`, `zigame perf
    /// <dir> ls`), defaults filled in. Caller frees.
    pub fn json(self: Settings, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        std.json.Stringify.value(self, .{ .whitespace = .indent_2 }, &writer.writer) catch return error.OutOfMemory;
        return writer.toOwnedSlice();
    }
};

/// Check a patch's names and types and wrap it for `project.json`
/// (`{"perf": {…}}`); a null value removes the field, so the default comes
/// back. The merged manifest validates the value's range. Caller frees.
pub fn manifestPatch(allocator: std.mem.Allocator, json: []const u8) (Error || error{OutOfMemory})![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidPerfSettings,
    };
    if (value != .object) return error.InvalidPerfSettings;
    var entries = value.object.iterator();
    while (entries.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!std.mem.eql(u8, key, "budget_ms") and !std.mem.eql(u8, key, "memory_budget_mb")) return error.InvalidPerfSettings;
        switch (entry.value_ptr.*) {
            .null, .integer, .float => {},
            else => return error.InvalidPerfSettings,
        }
    }
    var object: std.json.ObjectMap = .empty;
    try object.put(arena.allocator(), "perf", value);
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    std.json.Stringify.value(std.json.Value{ .object = object }, .{}, &writer.writer) catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}

test {
    _ = @import("perf_settings_tests.zig");
}
