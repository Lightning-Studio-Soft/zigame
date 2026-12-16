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

test {
    _ = @import("engine_update_ops_tests.zig");
}
