//! **How a game plays over the network** (`project.json` → `net`,
//! docs/PROJECT_FORMAT.md → "Network", docs/NETWORKING.md → "The lockstep
//! tick rate").
//!
//! ```json
//! "net": { "tick_rate": 30 }
//! ```
//!
//! `tick_rate` is how many times a second lockstep exchanges input frames and
//! steps the match: 60 (the default) is every fixed step, 30 every second one
//! — half the frames and digests on the wire, the game still stepping at 60 Hz
//! between them on the same frames. It is the GAME's (every peer must
//! agree), so it lives in the game's files, and the game identity a packet
//! carries hashes the manifest, so two peers that disagree never meet. Only
//! the 60 Hz step divided by a whole number is a rate: 60, 30, 20 or 15.
//! Rollback and state sync step and send every 60 Hz frame and do not read it.
//!
//! Pure data and validation, no I/O: browser-clean like the rest of
//! `project/`'s models.
const std = @import("std");

pub const Error = error{InvalidNetSettings};

/// The fixed step every Session ticks at, in Hz.
pub const step_rate: u32 = 60;
/// Every fixed step: what a project without `net` runs.
pub const default_tick_rate: u32 = step_rate;
/// The rates lockstep can run at: the fixed step divided by a whole number,
/// down to 15 Hz (below it a frame's input lags past a person's reaction).
pub const tick_rates = [_]u32{ 60, 30, 20, 15 };

pub const Settings = struct {
    /// Lockstep ticks a second.
    tick_rate: u32 = default_tick_rate,

    /// Refuse a rate the fixed step cannot be divided into.
    pub fn validate(self: Settings) Error!void {
        for (tick_rates) |rate| {
            if (self.tick_rate == rate) return;
        }
        return error.InvalidNetSettings;
    }

    /// Fixed steps one lockstep tick lasts (1 at 60 Hz, 2 at 30). Only for
    /// validated settings.
    pub fn stepsPerTick(self: Settings) u32 {
        return step_rate / self.tick_rate;
    }

    /// The settings as the doors print them (`get_net_settings`, `zigame network
    /// <dir> ls`), the default filled in. Caller frees.
    pub fn json(self: Settings, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        std.json.Stringify.value(self, .{ .whitespace = .indent_2 }, &writer.writer) catch return error.OutOfMemory;
        return writer.toOwnedSlice();
    }
};

/// Check a patch's names and types and wrap it for `project.json`
/// (`{"net": {…}}`); a null value removes the field, so the default comes
/// back. The merged manifest validates the rate. Caller frees.
pub fn manifestPatch(allocator: std.mem.Allocator, patch: []const u8) (Error || error{OutOfMemory})![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), patch, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidNetSettings,
    };
    if (value != .object) return error.InvalidNetSettings;
    var entries = value.object.iterator();
    while (entries.next()) |entry| {
        if (!std.mem.eql(u8, entry.key_ptr.*, "tick_rate")) return error.InvalidNetSettings;
        switch (entry.value_ptr.*) {
            .null, .integer => {},
            else => return error.InvalidNetSettings,
        }
    }
    var object: std.json.ObjectMap = .empty;
    try object.put(arena.allocator(), "net", value);
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    std.json.Stringify.value(std.json.Value{ .object = object }, .{}, &writer.writer) catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}

test {
    _ = @import("net_settings_tests.zig");
}
