//! Fuzz target: the latest release's `runtimes.json` as the editor's version
//! check reads it (`package/engine_release.zig`) — fetched from GitHub and
//! believed only as far as `parseRelease` lets it — and the `update_check`
//! block of `editor.json`, which a person may edit by hand.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const engine_release = @import("../../package/engine_release.zig");
const update = @import("../../package/update.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// The version check's read of `runtimes.json`, and the same bytes as the
/// kept `update_check` block.
pub const target = Target{
    .name = "engine_release",
    .format = .json,
    .run = runEngineRelease,
    .dictionary = &.{ "engine", "release", "zigame_runtimes", "targets", "choice", "checked_at", "newest", "page", "dismissed", "not_asked", "on", "off", engine_release.page_prefix, "1.0.0", "-rc.1" },
};

fn runEngineRelease(allocator: Allocator, input: []const u8) anyerror!void {
    // What GitHub answered: a release is believed only when both parts are
    // the shapes the check accepts, and it is used the way the editor uses it.
    if (engine_release.parseRelease(allocator, input)) |release| {
        if (!engine_release.validVersion(release.version.slice())) return error.AcceptedABadVersion;
        if (!engine_release.validPage(release.page.slice())) return error.AcceptedAForeignPage;
        var state: engine_release.State = .{ .choice = .on };
        engine_release.record(&state, .{ .found = release }, 1);
        if (!std.mem.startsWith(u8, state.downloadPage(), engine_release.page_prefix)) return error.DownloadLeavesTheRepository;
        var buffer: [96]u8 = undefined;
        const said = engine_release.verdict(.{ .found = release }, "1.0.0");
        _ = said.sentence(&buffer, "1.0.0", state.newest.slice());
        _ = engine_release.bannerVersion(&state, "1.0.0");
        _ = update.isNewer(release.version.slice(), "1.0.0");
    }
    // The same bytes as a hand-edited `update_check` block: whatever it
    // holds, sanitized it only names pages under the repository.
    var parsed = std.json.parseFromSlice(engine_release.State, allocator, input, .{ .ignore_unknown_fields = true }) catch return;
    defer parsed.deinit();
    var state = parsed.value;
    state.sanitize();
    if (!std.mem.startsWith(u8, state.downloadPage(), engine_release.page_prefix)) return error.KeptAForeignPage;
    const json = try std.json.Stringify.valueAlloc(allocator, state, .{});
    defer allocator.free(json);
    var again = try std.json.parseFromSlice(engine_release.State, allocator, json, .{});
    defer again.deinit();
    if (!std.mem.eql(u8, again.value.downloadPage(), state.downloadPage())) return error.PageChangedOnARoundTrip;
}
