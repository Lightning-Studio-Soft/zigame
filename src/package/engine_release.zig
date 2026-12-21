//! **Is a newer zigame out?** The editor's opt-in version check
//! (docs/PRIVACY.md, docs/EDITOR.md → "A newer zigame").
//!
//! One GET, and only when a person said yes: the first launch asks once on a
//! card in the chat, `/settings` → General → Privacy turns the daily check on
//! or off, and **Check for updates** there (or `zigame update check`) asks now.
//! What is fetched is the `runtimes.json` every release carries,
//! `<release_repository>/releases/latest/download/runtimes.json` (GitHub's
//! "latest" skips pre-releases), or on the pre-release channel (`Channel`) the
//! copy the fixed `channel-pre` release keeps of the newest release's, full or
//! pre-release: its `engine` is the version, its `release`
//! the page. Nothing else is sent: no id, no engine version, a fixed
//! `user-agent`. Nothing installs itself either; a newer version is a line
//! with a Download link that opens the release page.
//!
//! The file comes off the network, so it is a stranger's: at most `max_bytes`
//! are read, only `engine` and `release` are looked at (a newer release may
//! add members and targets this one does not know, which `runtimes.parse`
//! would refuse), and only a plain `MAJOR.MINOR.PATCH[-pre]` and an
//! `https://` page under the engine's own repository are kept. Anything else
//! is "could not tell". Fuzzed (`fuzz/targets/engine_release.zig`).
//!
//! What the editor remembers is `State`, kept in its own per-user
//! `editor.json` (`editor/settings.zig`), never in a project.
const std = @import("std");
const update = @import("update.zig");
const runtimes = @import("runtimes.zig");

const Allocator = std.mem.Allocator;

/// Most bytes of `runtimes.json` read: today's is 1.5 KiB.
pub const max_bytes: usize = 16 * 1024;
/// The daily check waits this long after the last answer from GitHub.
pub const interval_seconds: i64 = 24 * 60 * 60;
/// How long one check may take before it is abandoned.
pub const budget_ms: u32 = 5 * 1000;
/// The request's only `user-agent`: no engine version, no id.
pub const user_agent = "zigame-version-check/1";

/// What is fetched.
pub const latest_url = runtimes.release_repository ++ "/releases/latest/download/" ++ runtimes.release_manifest_name;
/// The newest release's page on GitHub: "Release notes", and where Download
/// goes when no page was kept.
pub const latest_page = runtimes.release_repository ++ "/releases/latest";
/// Every page a release names starts with this.
pub const page_prefix = runtimes.release_repository ++ "/releases/";

/// Longest version kept (`1.10.100-rc.12` is 14).
pub const max_version_bytes = 32;
/// Longest page kept (today's is 64).
pub const max_page_bytes = 160;

/// A short string kept by value, so `Settings` stays plain data that
/// `std.meta.eql` can compare. JSON spells it as a string; a longer string
/// in a hand-edited file reads as empty rather than failing the whole file.
pub fn Text(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = @splat(0),
        len: u8 = 0,

        const Self = @This();
        comptime {
            std.debug.assert(capacity <= std.math.maxInt(u8));
        }

        /// `text`, or empty when it does not fit.
        pub fn of(text: []const u8) Self {
            var self: Self = .{};
            if (text.len > capacity) return self;
            @memcpy(self.bytes[0..text.len], text);
            self.len = @intCast(text.len);
            return self;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..@min(self.len, capacity)];
        }

        pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) !Self {
            const text = try std.json.innerParse([]const u8, allocator, source, options);
            return of(text);
        }

        pub fn jsonParseFromValue(allocator: Allocator, source: std.json.Value, options: std.json.ParseOptions) !Self {
            const text = try std.json.innerParseFromValue([]const u8, allocator, source, options);
            return of(text);
        }

        pub fn jsonStringify(self: Self, stringify: anytype) !void {
            try stringify.write(self.slice());
        }
    };
}

pub const Version = Text(max_version_bytes);
pub const Page = Text(max_page_bytes);

/// The person's answer about the daily check.
pub const Choice = enum {
    /// The first launch has not asked yet: the card will, once.
    not_asked,
    /// Once a day, at an editor start.
    on,
    /// Never on its own (the answer "No thanks", and a card left unanswered).
    off,
};

/// **Which releases are offered** (Settings → General → Privacy, `zigame
/// update channel`): the version check, Update and restart and the automatic
/// download all read the channel's lists. Whatever the channel, only a
/// version newer than the running one is offered, so going back to `stable`
/// from a release candidate offers nothing until a newer full release.
pub const Channel = enum {
    /// Full releases only: GitHub's "latest" (the default).
    stable,
    /// Betas and release candidates too: the fixed `channel-pre` release,
    /// whose files are always the newest release's, full or pre-release.
    pre_release,

    /// The word a person types and the files keep.
    pub fn word(self: Channel) []const u8 {
        return switch (self) {
            .stable => "stable",
            .pre_release => "pre-release",
        };
    }

    /// The channel `text` names, or null.
    pub fn parse(text: []const u8) ?Channel {
        inline for (std.meta.tags(Channel)) |channel| {
            if (std.mem.eql(u8, text, channel.word())) return channel;
        }
        return null;
    }

    /// A word this zigame does not know (a hand edit, a later channel) reads
    /// as `stable`, rather than failing the whole `editor.json`.
    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) !Channel {
        const text = try std.json.innerParse([]const u8, allocator, source, options);
        return parse(text) orelse .stable;
    }

    pub fn jsonParseFromValue(allocator: Allocator, source: std.json.Value, options: std.json.ParseOptions) !Channel {
        const text = try std.json.innerParseFromValue([]const u8, allocator, source, options);
        return parse(text) orelse .stable;
    }

    pub fn jsonStringify(self: Channel, stringify: anytype) !void {
        try stringify.write(self.word());
    }
};

/// The fixed release the pre-release channel reads: its `runtimes.json` and
/// `zigame-update.json` are copies of the newest release's
/// (`tools/release/channel_pre.sh`, docs/PACKAGING.md → "Signing a release's
/// list"). A GitHub pre-release that is never "latest".
pub const pre_release_tag = "channel-pre";
/// What the pre-release channel's check fetches.
pub const pre_release_url = runtimes.release_repository ++ "/releases/download/" ++ pre_release_tag ++ "/" ++ runtimes.release_manifest_name;
/// Every release, pre-releases first: Release notes on the pre-release
/// channel before a check kept a page.
pub const releases_page = runtimes.release_repository ++ "/releases";

/// The `runtimes.json` the check reads on `channel`.
pub fn channelUrl(channel: Channel) []const u8 {
    return switch (channel) {
        .stable => latest_url,
        .pre_release => pre_release_url,
    };
}

/// The page with the newest release of `channel`, before a check kept one.
pub fn channelPage(channel: Channel) []const u8 {
    return switch (channel) {
        .stable => latest_page,
        .pre_release => releases_page,
    };
}

/// A version this module keeps with a `-pre` part: a beta or a release
/// candidate.
pub fn isPreRelease(text: []const u8) bool {
    return validVersion(text) and std.mem.indexOfScalar(u8, text, '-') != null;
}

/// What `editor.json` keeps under `"update_check"`.
pub const State = struct {
    choice: Choice = .not_asked,
    /// Which releases are offered: `stable` unless the person chose betas
    /// and release candidates.
    channel: Channel = .stable,
    /// Unix seconds of the last check GitHub answered (0: never).
    checked_at: i64 = 0,
    /// The newest version that check read ("" when none).
    newest: Version = .{},
    /// Its release page.
    page: Page = .{},
    /// The version whose line the person dismissed: that one stays hidden.
    dismissed: Version = .{},
    /// **Install updates automatically** (Settings → General → Privacy; off
    /// unless the person turns it on): with the daily check on, a newer
    /// version downloads in the background and goes in at the next start
    /// (`package/update_engine.zig`). Off, nothing downloads before the
    /// person's **Update and restart**.
    auto_install: bool = false,

    /// Clear what a hand edit made unusable: a version or page this module
    /// would never have kept.
    pub fn sanitize(self: *State) void {
        if (self.newest.len > 0 and !validVersion(self.newest.slice())) self.newest = .{};
        if (self.dismissed.len > 0 and !validVersion(self.dismissed.slice())) self.dismissed = .{};
        if (self.page.len > 0 and !validPage(self.page.slice())) self.page = .{};
    }

    /// The page Download opens for the newest version: the one kept, else
    /// the channel's newest (`channelPage`).
    pub fn downloadPage(self: *const State) []const u8 {
        const kept = self.page.slice();
        return if (kept.len > 0 and validPage(kept)) kept else channelPage(self.channel);
    }

    /// The page Release notes opens: on `stable` the latest release's, as
    /// always; on `pre_release` the newest kept one's, which may be a
    /// release candidate's, else every release.
    pub fn notesPage(self: *const State) []const u8 {
        return switch (self.channel) {
            .stable => latest_page,
            .pre_release => self.downloadPage(),
        };
    }
};

/// One release, as read.
pub const Release = struct {
    version: Version,
    page: Page,
};

/// What one check got.
pub const Fetched = union(enum) {
    /// A version and its page.
    found: Release,
    /// GitHub answered something that is not a release this can read (too
    /// big, not JSON, a version or page it would not keep).
    unreadable,
    /// No answer: offline, a timeout, a refusal, no such release.
    offline,
};

/// What a check means for the person, against the version running.
pub const Verdict = enum {
    /// A newer version is out.
    newer,
    /// This is the newest (or newer than any release).
    newest,
    unreadable,
    offline,

    /// The words a person reads for it.
    pub fn sentence(self: Verdict, buffer: []u8, current: []const u8, newest: []const u8) []const u8 {
        return switch (self) {
            .newer => std.fmt.bufPrint(buffer, "zigame {s} is out", .{newest}) catch "A newer zigame is out",
            .newest => std.fmt.bufPrint(buffer, "zigame {s} is the newest", .{current}) catch "This zigame is the newest",
            .unreadable => "Couldn't tell which zigame is the newest",
            .offline => "Couldn't reach GitHub",
        };
    }
};

/// `fetched` against `current`.
pub fn verdict(fetched: Fetched, current: []const u8) Verdict {
    return switch (fetched) {
        .found => |release| if (update.isNewer(release.version.slice(), current)) .newer else .newest,
        .unreadable => .unreadable,
        .offline => .offline,
    };
}

/// A plain `MAJOR.MINOR.PATCH`, optionally `-pre` (letters, digits, dots
/// and dashes). No `+build`, no leading zeros, nothing longer than a version.
pub fn validVersion(text: []const u8) bool {
    if (text.len < 5 or text.len > max_version_bytes) return false;
    const dash = std.mem.indexOfScalar(u8, text, '-');
    const core = text[0 .. dash orelse text.len];
    var parts = std.mem.splitScalar(u8, core, '.');
    var count: usize = 0;
    while (parts.next()) |part| {
        count += 1;
        if (part.len == 0 or part.len > 6) return false;
        if (part.len > 1 and part[0] == '0') return false;
        for (part) |char| if (!std.ascii.isDigit(char)) return false;
    }
    if (count != 3) return false;
    if (dash) |at| {
        const pre = text[at + 1 ..];
        if (pre.len == 0) return false;
        for (pre) |char| {
            if (!std.ascii.isAlphanumeric(char) and char != '.' and char != '-') return false;
        }
    }
    return true;
}

/// An `https://` page under the engine's own repository's releases, in
/// characters a URL needs no escaping for, with no `..`.
pub fn validPage(url: []const u8) bool {
    if (url.len > max_page_bytes) return false;
    if (!std.mem.startsWith(u8, url, page_prefix)) return false;
    const rest = url[page_prefix.len..];
    if (rest.len == 0) return false;
    if (std.mem.indexOf(u8, rest, "..") != null or std.mem.indexOf(u8, rest, "//") != null) return false;
    for (rest) |char| {
        const plain = std.ascii.isAlphanumeric(char) or char == '.' or char == '-' or char == '_' or char == '/' or char == '~';
        if (!plain) return false;
    }
    return true;
}

/// Read a release out of `runtimes.json`'s bytes: its `engine` and
/// `release`, both of which must be ones this module keeps; every other
/// member is ignored. Null for anything else.
pub fn parseRelease(allocator: Allocator, bytes: []const u8) ?Release {
    if (bytes.len > max_bytes) return null;
    const Document = struct {
        engine: []const u8 = "",
        release: []const u8 = "",
    };
    var parsed = std.json.parseFromSlice(Document, allocator, bytes, .{
        .ignore_unknown_fields = true,
        .max_value_len = max_bytes,
    }) catch return null;
    defer parsed.deinit();
    const engine = parsed.value.engine;
    const page = parsed.value.release;
    if (!validVersion(engine) or !validPage(page)) return null;
    return .{ .version = .of(engine), .page = .of(page) };
}

/// GET `channel`'s `runtimes.json` (`channelUrl`) through `fetcher` and read
/// it. At most `max_bytes` are taken; a longer answer is `unreadable`.
pub fn fetchChannel(allocator: Allocator, fetcher: update.Fetcher, channel: Channel) Fetched {
    var buffer: [max_bytes]u8 = undefined;
    var sink: std.Io.Writer = .fixed(&buffer);
    fetcher.fetch(channelUrl(channel), &sink) catch |err| return switch (err) {
        // The answer outgrew the buffer: GitHub said something, too much.
        error.WriteFailed => .unreadable,
        else => .offline,
    };
    const release = parseRelease(allocator, sink.buffered()) orelse return .unreadable;
    return .{ .found = release };
}

/// The daily check is due: at least `interval_seconds` since the last
/// answer, or a last answer in the future (a clock set back).
pub fn due(state: *const State, now: i64) bool {
    if (state.checked_at == 0) return true;
    if (now < state.checked_at) return true;
    return now - state.checked_at >= interval_seconds;
}

/// Keep what a check got: the time GitHub answered, and the newest version
/// with its page. No answer changes nothing, so the next start tries again.
pub fn record(state: *State, fetched: Fetched, now: i64) void {
    switch (fetched) {
        .found => |release| {
            state.checked_at = now;
            state.newest = release.version;
            state.page = release.page;
        },
        .unreadable => state.checked_at = now,
        .offline => {},
    }
}

/// The version the editor's line names: the newest kept, when the daily
/// check is on, it is newer than `current`, and the person has not
/// dismissed it. Null otherwise.
pub fn bannerVersion(state: *const State, current: []const u8) ?[]const u8 {
    if (state.choice != .on) return null;
    const newest = state.newest.slice();
    if (newest.len == 0 or !validVersion(newest)) return null;
    if (!update.isNewer(newest, current)) return null;
    if (std.mem.eql(u8, newest, state.dismissed.slice())) return null;
    return newest;
}

/// Who asked for a check.
pub const Mode = enum {
    /// The daily check (the editor at start, the agent's tool): only when the
    /// person turned it on, and only once it is due.
    daily,
    /// A person asked now (**Check for updates**, `zigame update check`):
    /// whatever the setting.
    now,
};

/// What `refresh` did.
pub const Refresh = struct {
    /// Null when nothing was fetched (the check is off, or not due).
    fetched: ?Fetched = null,
};

/// **The one function behind every door that changes the channel** (the
/// Settings row, `zigame update channel`, the agent's `set_update_channel`).
/// What the last check kept is the other channel's answer, so it is
/// forgotten and the daily check is due at once; the person's other answers
/// (the daily check, Install updates automatically, a dismissed version)
/// stay. True when it changed.
pub fn setChannel(state: *State, channel: Channel) bool {
    if (state.channel == channel) return false;
    state.channel = channel;
    state.checked_at = 0;
    state.newest = .{};
    state.page = .{};
    return true;
}

/// Whether `mode` fetches now.
pub fn shouldFetch(state: *const State, now: i64, mode: Mode) bool {
    return switch (mode) {
        .now => true,
        .daily => state.choice == .on and due(state, now),
    };
}

/// **The one function behind every door**: fetch when `mode` says so and
/// keep what came back in `state`. A null `fetcher` is no network (a test
/// build that forgot its fake): `offline`, without a request.
pub fn refresh(allocator: Allocator, state: *State, fetcher: ?update.Fetcher, now: i64, mode: Mode) Refresh {
    if (!shouldFetch(state, now, mode)) return .{};
    const fetched: Fetched = if (fetcher) |live| fetchChannel(allocator, live, state.channel) else .offline;
    record(state, fetched, now);
    return .{ .fetched = fetched };
}

/// What `zigame update check` prints after a check: the verdict in words,
/// this version, and the newest with its page when one was read.
pub fn writeWords(out: *std.Io.Writer, state: *const State, done: Refresh, current: []const u8) std.Io.Writer.Error!void {
    const fetched = done.fetched orelse {
        try out.print("zigame {s}: not checked\n", .{current});
        return;
    };
    const said = verdict(fetched, current);
    var buffer: [96]u8 = undefined;
    try out.print("{s}\n", .{said.sentence(&buffer, current, state.newest.slice())});
    try out.print("this zigame: {s}\n", .{current});
    if (state.channel == .pre_release) try out.writeAll("channel:     pre-release (betas and release candidates)\n");
    switch (fetched) {
        .found => |release| {
            try out.print("newest:      {s}\nrelease:     {s}\n", .{ release.version.slice(), state.downloadPage() });
            if (said == .newer) try out.writeAll("Nothing was installed: download it from the release page.\n");
        },
        .unreadable, .offline => {},
    }
}

/// The answer the agent's `check_engine_update` and `zigame update check
/// --json` give: the setting, what the last check found and whether this
/// call fetched. Short by design. Caller frees.
pub fn reportJson(allocator: Allocator, state: *const State, done: Refresh, current: []const u8) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    writeReport(&json, state, done, current) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeReport(json: *std.json.Stringify, state: *const State, done: Refresh, current: []const u8) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("current");
    try json.write(current);
    try json.objectField("daily_check");
    try json.write(@tagName(state.choice));
    try json.objectField("channel");
    try json.write(state.channel.word());
    try json.objectField("checked_now");
    try json.write(done.fetched != null);
    if (done.fetched) |fetched| {
        try json.objectField("result");
        try json.write(@tagName(verdict(fetched, current)));
    }
    try json.objectField("checked_at");
    try json.write(state.checked_at);
    const newest = state.newest.slice();
    if (newest.len > 0) {
        try json.objectField("newest");
        try json.write(newest);
        try json.objectField("newer");
        try json.write(update.isNewer(newest, current));
        try json.objectField("page");
        try json.write(state.downloadPage());
    }
    if (done.fetched == null and state.choice != .on) {
        try json.objectField("note");
        try json.write("the daily check is off: only the person turns it on (Settings > General > Privacy) or checks now (Check for updates, `zigame update check`)");
    }
    try json.endObject();
}

test {
    _ = @import("engine_release_tests.zig");
}
