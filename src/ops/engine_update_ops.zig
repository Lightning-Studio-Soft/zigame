//! **`check_engine_update`**: the agent's door to the editor's version check
//! (`package/engine_release.zig`, docs/EDITOR.md → "A newer zigame").
//!
//! It answers the person's setting and what the last check found. It
//! fetches only what the daily check would: when the person turned it on and
//! a day has passed. It never turns the check on and never asks on its own
//! (a fetch the agent can start is one the person allowed first, docs/PRIVACY.md).
//! The state is the editor's `editor.json` block, handed to the Session by
//! the shell every frame; a host without it (`zigame mcp`) says so.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const update = @import("../package/update.zig");
const engine_release = @import("../package/engine_release.zig");
const version = @import("../version.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;

/// Where the check's state and network come from: the seam a test fills.
pub const Host = struct {
    /// The editor's live `update_check` block (`editor/settings.zig`),
    /// handed over by the shell every frame. Null in a host without the
    /// editor's settings.
    state: ?*engine_release.State = null,
    /// Null is the real network (`update.HttpFetcher`) — and, in a test
    /// build, none at all.
    fetcher: ?update.Fetcher = null,
    /// Unix seconds; null is the wall clock.
    now: ?i64 = null,
    /// A test's installer; null is the editor's (`registered`), if any.
    updater: ?Updater = null,
};

/// The answer of a host that keeps no setting (`zigame mcp`).
pub const unavailable_json = "{\"current\":\"" ++ version.engine ++ "\",\"daily_check\":\"unknown\",\"note\":\"the version check is the editor's setting and this host has none; the person can run `zigame update check`\"}";

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// `check_engine_update` (the vtable entry).
pub fn opCheckEngineUpdate(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const session = from(ctx);
    const host = &session.engine_update_host;
    const state = host.state orelse return allocator.dupe(u8, unavailable_json) catch error.OutOfMemory;
    const now = host.now orelse std.Io.Timestamp.now(session.io, .real).toSeconds();
    if (!engine_release.shouldFetch(state, now, .daily)) {
        return engine_release.reportJson(allocator, state, .{}, version.engine);
    }
    var threaded: ?std.Io.Threaded = null;
    defer if (threaded) |*live| live.deinit();
    var http: update.HttpFetcher = undefined;
    // A test build never reaches the network; nor does a build with no
    // threads to race the request's budget against (the browser's).
    const fetcher: ?update.Fetcher = if (host.fetcher) |given| given else if (comptime builtin.is_test or builtin.single_threaded) null else blk: {
        // A private threaded Io, so the request's time budget can race it.
        threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
        http = .{ .allocator = std.heap.page_allocator, .io = threaded.?.io(), .budget_ms = engine_release.budget_ms, .user_agent = engine_release.user_agent };
        break :blk http.fetcher();
    };
    const done = engine_release.refresh(session.allocator, state, fetcher, now, .daily);
    return engine_release.reportJson(allocator, state, done, version.engine);
}

// ─── zigame updating itself ──────────────────────────────────────────────────

/// **The editor's installer** (`editor/update_notice.zig` → `Installer`):
/// what `apply_engine_update` and `rollback_engine_update` ask. The Session
/// never downloads or swaps anything itself (it is compiled for the browser
/// too); the editor does, off the frame, and restarts.
pub const Updater = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Start **Update and restart**; answers JSON (caller frees).
        apply: *const fn (context: *anyopaque, allocator: Allocator) error{OutOfMemory}![]u8,
        /// Start **Go back**; answers JSON (caller frees).
        rollback: *const fn (context: *anyopaque, allocator: Allocator) error{OutOfMemory}![]u8,
    };
};

/// The editor's installer, registered once by the editor's first frame; null
/// in a host without one (`zigame mcp`, a test editor). A test sets
/// `Host.updater` instead.
pub var registered: ?Updater = null;

/// The answer of a host that cannot update zigame.
pub const no_updater_json = "{\"started\":false,\"note\":\"updating zigame is the editor's: this host has no editor. The person can run `zigame update apply` (or `zigame update rollback`) with no editor open.\"}";

fn updaterOf(session: *Session) ?Updater {
    return session.engine_update_host.updater orelse registered;
}

/// `apply_engine_update` (the vtable entry). The tool asks the person first.
pub fn opApplyEngineUpdate(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const updater = updaterOf(from(ctx)) orelse return allocator.dupe(u8, no_updater_json) catch error.OutOfMemory;
    return updater.vtable.apply(updater.context, allocator) catch error.OutOfMemory;
}

/// `rollback_engine_update` (the vtable entry). The tool asks the person first.
pub fn opRollbackEngineUpdate(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const updater = updaterOf(from(ctx)) orelse return allocator.dupe(u8, no_updater_json) catch error.OutOfMemory;
    return updater.vtable.rollback(updater.context, allocator) catch error.OutOfMemory;
}

// ─── The update channel ──────────────────────────────────────────────────────

/// The answer of a host that keeps no setting (`zigame mcp`).
pub const no_channel_json = "{\"changed\":false,\"note\":\"the update channel is the editor's setting and this host has none; the person can run `zigame update channel stable` or `zigame update channel pre-release`\"}";

/// `set_update_channel` (the vtable entry), after the person's yes on the
/// card: `engine_release.setChannel` on the editor's live block, which the
/// editor saves and its installer follows (a staged pre-release is dropped
/// on `stable`). Nothing is fetched or downloaded here. JSON, caller frees.
pub fn opSetUpdateChannel(ctx: *anyopaque, allocator: Allocator, word: []const u8) api.Error![]u8 {
    const session = from(ctx);
    const state = session.engine_update_host.state orelse return allocator.dupe(u8, no_channel_json) catch error.OutOfMemory;
    const channel = engine_release.Channel.parse(word);
    const changed = if (channel) |chosen| engine_release.setChannel(state, chosen) else false;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    writeChannel(&json, state.channel, changed, channel == null) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

fn writeChannel(json: *std.json.Stringify, channel: engine_release.Channel, changed: bool, unknown: bool) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("channel");
    try json.write(channel.word());
    try json.objectField("changed");
    try json.write(changed);
    try json.objectField("note");
    try json.write(if (unknown)
        "that names no channel: stable (full releases only) or pre-release (betas and release candidates too)"
    else switch (channel) {
        .stable => "full releases only: a newer full release is offered, never an older version, so a release candidate running stays until one is out",
        .pre_release => "betas and release candidates are offered too, from the next check; nothing downloads before Update and restart, or Install updates automatically when the person turned it on",
    });
    try json.endObject();
}

test {
    _ = @import("engine_update_ops_tests.zig");
}
