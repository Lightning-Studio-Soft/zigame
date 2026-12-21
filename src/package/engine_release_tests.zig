//! `engine_release.zig`: what the editor's version check reads off GitHub,
//! what it keeps, and when it asks. A fake GitHub only; nothing here reaches
//! the network.
const std = @import("std");
const engine_release = @import("engine_release.zig");
const update = @import("update.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// **GitHub as a test sees it**: one answer for `latest_url`, another for the
/// pre-release channel's `pre_release_url` (when given), a refusal for
/// anything else, every URL asked for recorded. Public: the ops and editor
/// tests answer with it too.
pub const FakeGitHub = struct {
    body: []const u8 = "",
    /// The `channel-pre` release's `runtimes.json`; empty is none (a refusal).
    pre_body: []const u8 = "",
    /// Every request fails, the way a machine with no network answers.
    offline: bool = false,
    calls: usize = 0,
    last_url: [256]u8 = undefined,
    last_url_len: usize = 0,

    pub fn fetcher(self: *FakeGitHub) update.Fetcher {
        return .{ .context = self, .vtable = &.{ .fetch = fetchImpl } };
    }

    pub fn lastUrl(self: *const FakeGitHub) []const u8 {
        return self.last_url[0..self.last_url_len];
    }

    fn fetchImpl(context: *anyopaque, url: []const u8, sink: *std.Io.Writer) update.FetchError!void {
        const self: *FakeGitHub = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.last_url_len = @min(url.len, self.last_url.len);
        @memcpy(self.last_url[0..self.last_url_len], url[0..self.last_url_len]);
        if (self.offline) return update.FetchError.FetchFailed;
        const answer = if (std.mem.eql(u8, url, engine_release.latest_url))
            self.body
        else if (self.pre_body.len > 0 and std.mem.eql(u8, url, engine_release.pre_release_url))
            self.pre_body
        else
            return update.FetchError.FetchFailed;
        sink.writeAll(answer) catch return update.FetchError.WriteFailed;
    }
};

/// A release's `runtimes.json` as the workflow writes it, for `version`.
pub fn releaseBody(buffer: []u8, version: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer,
        \\{{"zigame_runtimes":1,"engine":"{s}","release":"https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v{s}","targets":{{}}}}
    , .{ version, version }) catch unreachable;
}

const day = engine_release.interval_seconds;
const start: i64 = 1_800_000_000;

test "a newer release on GitHub is found, kept with its page, and reads as out" {
    var body_buffer: [512]u8 = undefined;
    var github: FakeGitHub = .{ .body = releaseBody(&body_buffer, "1.0.1") };
    var state: engine_release.State = .{ .choice = .on };
    const done = engine_release.refresh(allocator, &state, github.fetcher(), start, .daily);
    try expectEqual(@as(usize, 1), github.calls);
    try expectEqualStrings(engine_release.latest_url, github.lastUrl());
    try expectEqualStrings("1.0.1", state.newest.slice());
    try expectEqualStrings("https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.0.1", state.page.slice());
    try expectEqual(start, state.checked_at);
    try expectEqual(engine_release.Verdict.newer, engine_release.verdict(done.fetched.?, "1.0.0"));
    var words: [64]u8 = undefined;
    try expectEqualStrings("zigame 1.0.1 is out", engine_release.Verdict.newer.sentence(&words, "1.0.0", "1.0.1"));
    try expectEqualStrings("1.0.1", engine_release.bannerVersion(&state, "1.0.0").?);
}

test "the same or an older release reads as the newest, and no line shows" {
    var body_buffer: [512]u8 = undefined;
    for ([_][]const u8{ "1.0.0", "0.9.9", "1.0.0-rc.1" }) |version| {
        var github: FakeGitHub = .{ .body = releaseBody(&body_buffer, version) };
        var state: engine_release.State = .{ .choice = .on };
        const done = engine_release.refresh(allocator, &state, github.fetcher(), start, .daily);
        try expectEqual(engine_release.Verdict.newest, engine_release.verdict(done.fetched.?, "1.0.0"));
        try expect(engine_release.bannerVersion(&state, "1.0.0") == null);
    }
    var words: [64]u8 = undefined;
    try expectEqualStrings("zigame 1.0.0 is the newest", engine_release.Verdict.newest.sentence(&words, "1.0.0", "1.0.0"));
}

test "the pinned runtimes.json reads, and members and targets this zigame does not know are ignored" {
    const pinned = @embedFile("runtimes/1.0.0.json");
    const release = engine_release.parseRelease(allocator, pinned).?;
    try expectEqualStrings("1.0.0", release.version.slice());
    try expectEqualStrings("https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.0.0", release.page.slice());
    const later =
        \\{"zigame_runtimes":2,"engine":"1.2.0","release":"https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.2.0",
        \\ "targets":{"linux-aarch64":{"url":"x","size":1,"sha256":"y"}},"signature":{"nested":[1,2,{"a":null}]}}
    ;
    try expectEqualStrings("1.2.0", engine_release.parseRelease(allocator, later).?.version.slice());
}

test "garbage, a wrong version or a page outside the engine's releases is could-not-tell, and keeps nothing" {
    const bodies = [_][]const u8{
        "",
        "not json",
        "[1,2,3]",
        "{\"engine\":1}",
        "{\"engine\":\"1.0.1\"}",
        "{\"release\":\"https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.0.1\"}",
        "{\"engine\":\"1.0\",\"release\":\"https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.0\"}",
        "{\"engine\":\"1.0.0.1\",\"release\":\"https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1\"}",
        "{\"engine\":\"01.0.0\",\"release\":\"https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1\"}",
        "{\"engine\":\"1.0.1+build\",\"release\":\"https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1\"}",
        "{\"engine\":\"v1.0.1\",\"release\":\"https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1\"}",
        "{\"engine\":\"1.0.1-\",\"release\":\"https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1\"}",
        "{\"engine\":\"1.0.1 \",\"release\":\"https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1\"}",
        // Not https, another repository, a look-alike, a climb out, a query, a script.
        "{\"engine\":\"1.0.1\",\"release\":\"http://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.0.1\"}",
        "{\"engine\":\"1.0.1\",\"release\":\"https://github.com/someone-else/zigame/releases/tag/v1.0.1\"}",
        "{\"engine\":\"1.0.1\",\"release\":\"https://github.com/Lightning-Studio-Soft/zigame-evil/releases/tag/v1.0.1\"}",
        "{\"engine\":\"1.0.1\",\"release\":\"https://github.com/Lightning-Studio-Soft/zigame/releases/../../x\"}",
        "{\"engine\":\"1.0.1\",\"release\":\"https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1?x=1\"}",
        "{\"engine\":\"1.0.1\",\"release\":\"https://github.com/Lightning-Studio-Soft/zigame/releases/\"}",
        "{\"engine\":\"1.0.1\",\"release\":\"javascript:alert(1)\"}",
        "{\"engine\":\"1.0.1\",\"engine\":\"9.9.9\",\"release\":\"https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1\"}",
    };
    for (bodies) |body| {
        var github: FakeGitHub = .{ .body = body };
        var state: engine_release.State = .{ .choice = .on };
        const done = engine_release.refresh(allocator, &state, github.fetcher(), start, .daily);
        expectEqual(engine_release.Fetched.unreadable, done.fetched.?) catch |err| {
            std.debug.print("kept from: {s}\n", .{body});
            return err;
        };
        try expectEqual(@as(u8, 0), state.newest.len);
        try expect(engine_release.bannerVersion(&state, "1.0.0") == null);
    }
    var words: [64]u8 = undefined;
    try expectEqualStrings("Couldn't tell which zigame is the newest", engine_release.Verdict.unreadable.sentence(&words, "1.0.0", ""));
}

test "an answer longer than 16 KiB is could-not-tell, however it ends" {
    var huge: [engine_release.max_bytes + 64]u8 = undefined;
    var body_buffer: [512]u8 = undefined;
    const valid = releaseBody(&body_buffer, "1.0.1");
    @memset(&huge, ' ');
    @memcpy(huge[huge.len - valid.len ..], valid);
    var github: FakeGitHub = .{ .body = &huge };
    var state: engine_release.State = .{ .choice = .on };
    const done = engine_release.refresh(allocator, &state, github.fetcher(), start, .daily);
    try expectEqual(engine_release.Fetched.unreadable, done.fetched.?);
    try expectEqual(@as(u8, 0), state.newest.len);
    try expect(engine_release.parseRelease(allocator, &huge) == null);
}

test "offline is silent: nothing kept, and the next start asks again" {
    var github: FakeGitHub = .{ .offline = true };
    var state: engine_release.State = .{ .choice = .on };
    const done = engine_release.refresh(allocator, &state, github.fetcher(), start, .daily);
    try expectEqual(engine_release.Fetched.offline, done.fetched.?);
    try expectEqual(@as(i64, 0), state.checked_at);
    try expect(engine_release.due(&state, start + 60));
    var words: [64]u8 = undefined;
    try expectEqualStrings("Couldn't reach GitHub", engine_release.Verdict.offline.sentence(&words, "1.0.0", ""));
    // No fetcher at all (a test build that forgot its fake) is the same, with no request.
    const none = engine_release.refresh(allocator, &state, null, start, .now);
    try expectEqual(engine_release.Fetched.offline, none.fetched.?);
}

test "the daily check asks once a day by the clock it is given, and only when it is on" {
    var body_buffer: [512]u8 = undefined;
    var github: FakeGitHub = .{ .body = releaseBody(&body_buffer, "1.0.1") };
    var state: engine_release.State = .{ .choice = .on };
    _ = engine_release.refresh(allocator, &state, github.fetcher(), start, .daily);
    try expectEqual(@as(usize, 1), github.calls);
    // An hour later, and a second short of a day: nothing.
    try expect(engine_release.refresh(allocator, &state, github.fetcher(), start + 3600, .daily).fetched == null);
    try expect(engine_release.refresh(allocator, &state, github.fetcher(), start + day - 1, .daily).fetched == null);
    try expectEqual(@as(usize, 1), github.calls);
    // A day on: once more.
    try expect(engine_release.refresh(allocator, &state, github.fetcher(), start + day, .daily).fetched != null);
    try expectEqual(@as(usize, 2), github.calls);
    // A clock set back past the last answer asks again rather than wait for it.
    try expect(engine_release.refresh(allocator, &state, github.fetcher(), start - 10, .daily).fetched != null);
    try expectEqual(@as(usize, 3), github.calls);

    // Off, or never asked: the daily check never fetches, due or not.
    for ([_]engine_release.Choice{ .off, .not_asked }) |choice| {
        var quiet: engine_release.State = .{ .choice = choice };
        try expect(engine_release.refresh(allocator, &quiet, github.fetcher(), start + 10 * day, .daily).fetched == null);
    }
    try expectEqual(@as(usize, 3), github.calls);
}

test "a person's check now fetches whatever the setting, and keeps what it found" {
    var body_buffer: [512]u8 = undefined;
    var github: FakeGitHub = .{ .body = releaseBody(&body_buffer, "1.0.1") };
    var state: engine_release.State = .{ .choice = .off, .checked_at = start };
    const done = engine_release.refresh(allocator, &state, github.fetcher(), start + 5, .now);
    try expectEqual(@as(usize, 1), github.calls);
    try expectEqual(engine_release.Verdict.newer, engine_release.verdict(done.fetched.?, "1.0.0"));
    try expectEqualStrings("1.0.1", state.newest.slice());
    // Kept, but the line stays off with the daily check.
    try expect(engine_release.bannerVersion(&state, "1.0.0") == null);
    try expectEqual(engine_release.Choice.off, state.choice);
}

test "Dismiss hides that version only; a newer one shows again" {
    var state: engine_release.State = .{ .choice = .on, .newest = .of("1.0.1"), .page = .of("https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.0.1") };
    try expectEqualStrings("1.0.1", engine_release.bannerVersion(&state, "1.0.0").?);
    state.dismissed = state.newest;
    try expect(engine_release.bannerVersion(&state, "1.0.0") == null);
    state.newest = .of("1.0.2");
    try expectEqualStrings("1.0.2", engine_release.bannerVersion(&state, "1.0.0").?);
    // Running that version (or a newer one) ends the line on its own.
    try expect(engine_release.bannerVersion(&state, "1.0.2") == null);
}

test "the state round-trips through JSON, and a hand edit's bad values are cleared" {
    const original: engine_release.State = .{
        .choice = .on,
        .checked_at = start,
        .newest = .of("1.0.1"),
        .page = .of("https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.0.1"),
        .dismissed = .of("1.0.1"),
    };
    const json = try std.json.Stringify.valueAlloc(allocator, original, .{});
    defer allocator.free(json);
    try expect(std.mem.indexOf(u8, json, "\"newest\":\"1.0.1\"") != null);
    try expect(std.mem.indexOf(u8, json, "\"choice\":\"on\"") != null);
    var parsed = try std.json.parseFromSlice(engine_release.State, allocator, json, .{});
    defer parsed.deinit();
    try expect(std.meta.eql(original, parsed.value));

    const edited =
        \\{"choice":"on","newest":"1.0.1; rm -rf /","page":"https://evil.example/zigame","dismissed":"not a version"}
    ;
    var hand = try std.json.parseFromSlice(engine_release.State, allocator, edited, .{});
    defer hand.deinit();
    var state = hand.value;
    state.sanitize();
    try expectEqual(@as(u8, 0), state.newest.len);
    try expectEqual(@as(u8, 0), state.page.len);
    try expectEqual(@as(u8, 0), state.dismissed.len);
    try expectEqualStrings(engine_release.latest_page, state.downloadPage());
    // Longer than a version can be: empty, not a failed file.
    var long = try std.json.parseFromSlice(engine_release.State, allocator, "{\"newest\":\"1.0.0-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}", .{});
    defer long.deinit();
    try expectEqual(@as(u8, 0), long.value.newest.len);
}

test "the agent's answer says the setting and the last result, short, and why it did not fetch" {
    var state: engine_release.State = .{ .choice = .off, .checked_at = start, .newest = .of("1.0.1"), .page = .of("https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.0.1") };
    const json = try engine_release.reportJson(allocator, &state, .{}, "1.0.0");
    defer allocator.free(json);
    try expect(json.len < 600);
    try expect(std.mem.indexOf(u8, json, "\"daily_check\":\"off\"") != null);
    try expect(std.mem.indexOf(u8, json, "\"checked_now\":false") != null);
    try expect(std.mem.indexOf(u8, json, "\"newer\":true") != null);
    try expect(std.mem.indexOf(u8, json, "only the person turns it on") != null);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
    parsed.deinit();
}

test "zigame update check's words: newer with its page, the newest, or GitHub out of reach" {
    var body_buffer: [512]u8 = undefined;
    var github: FakeGitHub = .{ .body = releaseBody(&body_buffer, "1.0.1") };
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var state: engine_release.State = .{};
    // A person typed it: asked now, whatever the setting, which stays unasked.
    var done = engine_release.refresh(allocator, &state, github.fetcher(), start, .now);
    try engine_release.writeWords(&out.writer, &state, done, "1.0.0");
    try expectEqualStrings(
        \\zigame 1.0.1 is out
        \\this zigame: 1.0.0
        \\newest:      1.0.1
        \\release:     https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.0.1
        \\Nothing was installed: download it from the release page.
        \\
    , out.written());
    try expectEqual(engine_release.Choice.not_asked, state.choice);

    out.clearRetainingCapacity();
    done = engine_release.refresh(allocator, &state, github.fetcher(), start, .now);
    try engine_release.writeWords(&out.writer, &state, done, "1.0.1");
    try expect(std.mem.startsWith(u8, out.written(), "zigame 1.0.1 is the newest\n"));
    try expect(std.mem.indexOf(u8, out.written(), "Nothing was installed") == null);

    out.clearRetainingCapacity();
    github.offline = true;
    done = engine_release.refresh(allocator, &state, github.fetcher(), start, .now);
    try engine_release.writeWords(&out.writer, &state, done, "1.0.0");
    try expectEqualStrings("Couldn't reach GitHub\nthis zigame: 1.0.0\n", out.written());
    try expectEqual(@as(usize, 3), github.calls);
}

// ─── The channel ─────────────────────────────────────────────────────────────

test "the stable channel never sees a pre-release: it asks GitHub's latest, never channel-pre" {
    var latest_buffer: [512]u8 = undefined;
    var pre_buffer: [512]u8 = undefined;
    var github: FakeGitHub = .{
        .body = releaseBody(&latest_buffer, "1.0.0"),
        .pre_body = releaseBody(&pre_buffer, "1.1.0-rc.1"),
    };
    var state: engine_release.State = .{ .choice = .on };
    try expectEqual(engine_release.Channel.stable, state.channel);
    for ([_]engine_release.Mode{ .daily, .now }) |mode| {
        state.checked_at = 0;
        const done = engine_release.refresh(allocator, &state, github.fetcher(), start, mode);
        try expectEqualStrings(engine_release.latest_url, github.lastUrl());
        try expectEqualStrings("1.0.0", state.newest.slice());
        try expectEqual(engine_release.Verdict.newest, engine_release.verdict(done.fetched.?, "1.0.0"));
        try expect(engine_release.bannerVersion(&state, "1.0.0") == null);
    }
}

test "the pre-release channel takes rc.2 over rc.1, and 1.1.0 over rc.2" {
    var latest_buffer: [512]u8 = undefined;
    var pre_buffer: [512]u8 = undefined;
    const steps = [_]struct { running: []const u8, newest: []const u8 }{
        .{ .running = "1.0.0", .newest = "1.1.0-rc.1" },
        .{ .running = "1.1.0-rc.1", .newest = "1.1.0-rc.2" },
        .{ .running = "1.1.0-rc.2", .newest = "1.1.0" },
    };
    for (steps) |step| {
        var github: FakeGitHub = .{
            .body = releaseBody(&latest_buffer, "1.0.0"),
            .pre_body = releaseBody(&pre_buffer, step.newest),
        };
        var state: engine_release.State = .{ .choice = .on, .channel = .pre_release };
        const done = engine_release.refresh(allocator, &state, github.fetcher(), start, .daily);
        try expectEqualStrings(engine_release.pre_release_url, github.lastUrl());
        try expectEqualStrings(step.newest, state.newest.slice());
        try expectEqual(engine_release.Verdict.newer, engine_release.verdict(done.fetched.?, step.running));
        try expectEqualStrings(step.newest, engine_release.bannerVersion(&state, step.running).?);
    }
    // The release candidate running is the newest: never offered again.
    var github: FakeGitHub = .{ .pre_body = releaseBody(&pre_buffer, "1.1.0-rc.2") };
    var state: engine_release.State = .{ .choice = .on, .channel = .pre_release };
    const done = engine_release.refresh(allocator, &state, github.fetcher(), start, .now);
    try expectEqual(engine_release.Verdict.newest, engine_release.verdict(done.fetched.?, "1.1.0-rc.2"));
}

test "back to stable on rc.1 offers nothing until 1.1.0, and forgets what channel-pre said" {
    var latest_buffer: [512]u8 = undefined;
    var pre_buffer: [512]u8 = undefined;
    var state: engine_release.State = .{ .choice = .on, .channel = .pre_release };
    var github: FakeGitHub = .{
        .body = releaseBody(&latest_buffer, "1.0.0"),
        .pre_body = releaseBody(&pre_buffer, "1.1.0-rc.2"),
    };
    _ = engine_release.refresh(allocator, &state, github.fetcher(), start, .daily);
    try expectEqualStrings("1.1.0-rc.2", engine_release.bannerVersion(&state, "1.1.0-rc.1").?);
    state.dismissed = .of("1.0.9");

    try expect(engine_release.setChannel(&state, .stable));
    try expectEqual(engine_release.Channel.stable, state.channel);
    // What channel-pre said is not the stable channel's answer: forgotten,
    // and the daily check is due at once on the new channel.
    try expectEqual(@as(u8, 0), state.newest.len);
    try expectEqual(@as(u8, 0), state.page.len);
    try expectEqual(@as(i64, 0), state.checked_at);
    try expect(engine_release.bannerVersion(&state, "1.1.0-rc.1") == null);
    try expect(engine_release.shouldFetch(&state, start + 60, .daily));
    // The person's other answers stay.
    try expectEqual(engine_release.Choice.on, state.choice);
    try expectEqualStrings("1.0.9", state.dismissed.slice());
    // The same channel again changes nothing.
    state.checked_at = start;
    try expect(!engine_release.setChannel(&state, .stable));
    try expectEqual(start, state.checked_at);

    // Stable says 1.0.0: older than the release candidate running, never a downgrade.
    state.checked_at = 0;
    var done = engine_release.refresh(allocator, &state, github.fetcher(), start + 60, .daily);
    try expectEqualStrings(engine_release.latest_url, github.lastUrl());
    try expectEqual(engine_release.Verdict.newest, engine_release.verdict(done.fetched.?, "1.1.0-rc.1"));
    try expect(engine_release.bannerVersion(&state, "1.1.0-rc.1") == null);
    // 1.1.0 is out: that one is offered.
    github.body = releaseBody(&latest_buffer, "1.1.0");
    done = engine_release.refresh(allocator, &state, github.fetcher(), start + 60 + day, .daily);
    try expectEqual(engine_release.Verdict.newer, engine_release.verdict(done.fetched.?, "1.1.0-rc.1"));
    try expectEqualStrings("1.1.0", engine_release.bannerVersion(&state, "1.1.0-rc.1").?);
}

test "the channel's words, its JSON, and a word this zigame does not know reads as stable" {
    try expectEqualStrings("stable", engine_release.Channel.stable.word());
    try expectEqualStrings("pre-release", engine_release.Channel.pre_release.word());
    try expectEqual(engine_release.Channel.pre_release, engine_release.Channel.parse("pre-release").?);
    try expect(engine_release.Channel.parse("beta") == null);
    try expect(engine_release.Channel.parse("pre_release") == null);
    try expectEqualStrings(engine_release.latest_url, engine_release.channelUrl(.stable));
    try expectEqualStrings(engine_release.pre_release_url, engine_release.channelUrl(.pre_release));
    try expectEqualStrings(
        "https://github.com/Lightning-Studio-Soft/zigame/releases/download/channel-pre/runtimes.json",
        engine_release.pre_release_url,
    );

    const original: engine_release.State = .{ .choice = .on, .channel = .pre_release };
    const json = try std.json.Stringify.valueAlloc(allocator, original, .{});
    defer allocator.free(json);
    try expect(std.mem.indexOf(u8, json, "\"channel\":\"pre-release\"") != null);
    var parsed = try std.json.parseFromSlice(engine_release.State, allocator, json, .{});
    defer parsed.deinit();
    try expectEqual(engine_release.Channel.pre_release, parsed.value.channel);
    // A file written before the channel existed is stable.
    var older = try std.json.parseFromSlice(engine_release.State, allocator, "{\"choice\":\"on\"}", .{});
    defer older.deinit();
    try expectEqual(engine_release.Channel.stable, older.value.channel);
    // A word a later zigame may write, or a hand edit, is stable, and the
    // rest of the block still reads.
    var later = try std.json.parseFromSlice(engine_release.State, allocator, "{\"choice\":\"on\",\"channel\":\"nightly\"}", .{});
    defer later.deinit();
    try expectEqual(engine_release.Channel.stable, later.value.channel);
    try expectEqual(engine_release.Choice.on, later.value.choice);
}

test "the agent's answer names the channel, and Release notes on channel-pre opens every release" {
    var state: engine_release.State = .{ .choice = .on, .channel = .pre_release };
    const json = try engine_release.reportJson(allocator, &state, .{}, "1.1.0-rc.1");
    defer allocator.free(json);
    try expect(std.mem.indexOf(u8, json, "\"channel\":\"pre-release\"") != null);
    // Before a check kept a page, the pre-release channel's notes are every
    // release's (GitHub's latest page would be the stable one's).
    try expectEqualStrings(engine_release.releases_page, state.notesPage());
    try expectEqualStrings(engine_release.releases_page, state.downloadPage());
    state.page = .of("https://github.com/Lightning-Studio-Soft/zigame/releases/tag/v1.1.0-rc.2");
    try expectEqualStrings(state.page.slice(), state.notesPage());
    state.channel = .stable;
    state.page = .{};
    try expectEqualStrings(engine_release.latest_page, state.notesPage());
    try expectEqualStrings(engine_release.latest_page, state.downloadPage());
}
