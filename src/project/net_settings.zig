//! **How a game plays over the network** (`project.json` → `net`,
//! docs/PROJECT_FORMAT.md → "Network", docs/NETWORKING.md → "The lockstep
//! tick rate", "Who is told", "Fair hits").
//!
//! ```json
//! "net": { "tick_rate": 30, "relevance": 60, "sight": true, "bytes_per_second": 30000, "fair_hits": true }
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
//! The others are state sync's. What the host tells every client, unless a
//! thing's own `Replicated` says otherwise: how far from a player a thing is
//! told at all, whether only what a player could see is told, and how many
//! bytes a second one client may cost. And how it judges a player's blow:
//! whether everything that moves is met where that player saw it, how long
//! someone is still hit after they went behind cover, and how far back the
//! host looks at most.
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

/// Snapshots a second state sync sends each client.
pub const snapshot_rate: u32 = 30;
/// What one client may cost, bytes a second. A snapshot is one packet, so more
/// than the most would change nothing.
pub const default_bytes_per_second: u32 = 30_000;
pub const min_bytes_per_second: u32 = 3_000;
pub const max_bytes_per_second: u32 = 35_000;
/// The farthest a thing can be asked to be told from, metres.
pub const max_relevance: f32 = 100_000;
/// The longest a host looks back: what one byte of quarter ticks says, about.
pub const max_look_back_ms: f32 = 1_000;
/// How far back it looks at most when the project does not say.
const default_look_back_ms: f32 = 500;
/// …and with fair hits: a player whose ping is 300 ms sees the others 540 ms
/// late, one with 450 ms this much.
const default_fair_look_back_ms: f32 = 700;

pub const Settings = struct {
    /// Lockstep ticks a second.
    tick_rate: u32 = default_tick_rate,
    /// State sync: how far from a client's player a `Replicated` thing is told
    /// at all, metres, when it does not say so itself; 0 is everywhere.
    relevance: f32 = 0,
    /// State sync: a thing is told only to a client whose player could see it.
    sight: bool = false,
    /// State sync: the most one client is sent, what appears and what changed.
    bytes_per_second: u32 = default_bytes_per_second,
    /// State sync: a player's blow (a query `as_seen_by` them, their
    /// `Projectile`, their `Hitbox`) meets all that moves where they saw it.
    fair_hits: bool = false,
    /// With `fair_hits`: a player who has been behind cover this long is not
    /// hit where they were before, milliseconds.
    cover_ms: f32 = 200,
    /// State sync: how far back the host looks for a blow at most,
    /// milliseconds; null is `lookBackMs`'s own.
    rewind_max_ms: ?f32 = null,

    /// How far back the host looks for a blow at most, milliseconds.
    pub fn lookBackMs(self: Settings) f32 {
        return self.rewind_max_ms orelse if (self.fair_hits) default_fair_look_back_ms else default_look_back_ms;
    }

    /// What is wrong with them, in words, or null.
    pub fn problem(self: Settings) ?[]const u8 {
        const rate_ok = for (tick_rates) |rate| {
            if (self.tick_rate == rate) break true;
        } else false;
        if (!rate_ok) return "the lockstep tick rate is 60, 30, 20 or 15";
        if (!(self.relevance >= 0 and self.relevance <= max_relevance)) return "relevance is metres, 0 (everywhere) to 100000";
        if (self.bytes_per_second < min_bytes_per_second or self.bytes_per_second > max_bytes_per_second) return "bytes_per_second is 3000 to 35000 (one packet a snapshot, thirty a second)";
        if (!(self.cover_ms >= 0 and self.cover_ms <= max_look_back_ms)) return "cover_ms is milliseconds, 0 to 1000";
        if (!(self.lookBackMs() >= 0 and self.lookBackMs() <= max_look_back_ms)) return "rewind_max_ms is milliseconds, 0 (never look back) to 1000";
        return null;
    }

    /// Refuse a rate the fixed step cannot be divided into, and a number out of
    /// range.
    pub fn validate(self: Settings) Error!void {
        if (self.problem() != null) return error.InvalidNetSettings;
    }

    /// Bytes one snapshot may carry.
    pub fn snapshotBudget(self: Settings) usize {
        return self.bytes_per_second / snapshot_rate;
    }

    /// `cover_ms` in ticks.
    pub fn coverTicks(self: Settings) u32 {
        return @round(self.cover_ms * @as(f32, step_rate) / 1000);
    }

    /// Fixed steps one lockstep tick lasts (1 at 60 Hz, 2 at 30). Only for
    /// validated settings.
    pub fn stepsPerTick(self: Settings) u32 {
        return step_rate / self.tick_rate;
    }

    /// The settings as the doors print them (`get_net_settings`, `zigame network
    /// <dir> ls`), the default filled in. Caller frees.
    pub fn json(self: Settings, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var full = self;
        full.rewind_max_ms = self.lookBackMs();
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        std.json.Stringify.value(full, .{ .whitespace = .indent_2 }, &writer.writer) catch return error.OutOfMemory;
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
        const field = std.meta.stringToEnum(std.meta.FieldEnum(Settings), entry.key_ptr.*) orelse return error.InvalidNetSettings;
        const fits = switch (entry.value_ptr.*) {
            .null => true,
            .integer => field != .sight and field != .fair_hits,
            .float => field == .relevance or field == .cover_ms or field == .rewind_max_ms,
            .bool => field == .sight or field == .fair_hits,
            else => false,
        };
        if (!fits) return error.InvalidNetSettings;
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
