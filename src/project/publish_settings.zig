//! **Where a game is published to** (`project.json` → `publish`,
//! docs/PROJECT_FORMAT.md → "Publish").
//!
//! ```json
//! "publish": {
//!   "targets": ["windows", "installer"],
//!   "itch": "someone/my-game",
//!   "channels": { "installer": "windows-setup" },
//!   "update_url": "https://example.com/my-game"
//! }
//! ```
//!
//! * `targets` — what one publish builds: `windows` (the single-file `.exe`),
//!   `installer` (the Inno Setup script beside it), `linux` (the `.tar.gz`),
//!   `macos` (the `.app`) and `web` (the browser build zipped for itch.io's
//!   HTML5 player). Absent means **this machine's own platform**, so a
//!   project nobody configured still publishes something that runs where it
//!   was made.
//! * `itch` — the itch.io page, `user/game`. Empty uploads nowhere; the
//!   upload itself is always the person's, never the agent's.
//! * `channels` — the itch.io channel a target is pushed to. A target with
//!   none uses its default (`windows`, `windows-installer`, `linux`, `mac`,
//!   `html5`), which is what itch.io reads a platform from.
//! * `update_url` — where the signed `latest.json` will be served from
//!   (`https://` only). Empty ships no updater: the game never touches the
//!   network (docs/PACKAGING.md → "Updates").
//! * `keep_debug_symbols` — ship the launcher with its debug information.
//!   Absent or false, every build removes it (`package/strip.zig`): a Linux
//!   game is about 140 MB smaller and a crash still names its functions,
//!   without files and lines (docs/PACKAGING.md → "Debug information").
//! * `include` — files and folders a build takes along although it leaves what is
//!   called so behind (docs/PACKAGING.md → "What is copied, and what is not").
//!
//! No machine path lives here — not butler's, not a certificate's. The
//! project is shared and committed; where the tools are on THIS machine is
//! PATH, `ZIGAME_BUTLER` and the per-user tools folder Connect itch.io
//! installs butler into (`package/publish_butler.zig`).
//!
//! Pure data and validation, no I/O.
const std = @import("std");
const builtin = @import("builtin");
const asset_path = @import("../assets/asset_path.zig");

pub const Error = error{InvalidPublishSettings};

/// One thing a publish can build.
pub const Target = enum {
    /// The game as ONE Windows executable (`--single-file`): what a tester
    /// downloads and double-clicks, and what the updater replaces.
    windows,
    /// The Inno Setup 6 script beside the Windows build (`inno.zig`).
    installer,
    /// The Linux `.tar.gz` (`linux.zig`) with its AppImage recipe.
    linux,
    /// The macOS `.app` (`mac_app.zig`) with its `.dmg` script.
    macos,
    /// The browser build (`package/web.zig`): the page, the web game module
    /// and `game.tar`, zipped with `index.html` at the root for itch.io's HTML5
    /// player. Built from the web module, not from a launcher.
    web,

    /// The name `project.json`, the CLI and the tools spell it with.
    pub fn text(self: Target) []const u8 {
        return @tagName(self);
    }

    pub fn parse(name: []const u8) ?Target {
        return std.meta.stringToEnum(Target, name);
    }

    /// The itch.io channel a target is pushed to unless `channels` says
    /// otherwise. itch.io tags a channel's platform from words in its name.
    pub fn defaultChannel(self: Target) []const u8 {
        return switch (self) {
            .windows => "windows",
            .installer => "windows-installer",
            .linux => "linux",
            .macos => "mac",
            .web => "html5",
        };
    }

    /// What the `/publish` sheet calls it.
    pub fn label(self: Target) []const u8 {
        return switch (self) {
            .windows => "Windows",
            .installer => "Installer",
            .linux => "Linux",
            .macos => "macOS",
            .web => "Web",
        };
    }

    /// The operating system whose launcher the target ships (the web module is
    /// a `wasm32-wasi` program).
    pub fn os(self: Target) std.Target.Os.Tag {
        return switch (self) {
            .windows, .installer => .windows,
            .linux => .linux,
            .macos => .macos,
            .web => .wasi,
        };
    }
};

/// Every target, in the order the sheet and the report list them.
pub const all_targets = std.enums.values(Target);
pub const max_targets = all_targets.len;

/// This machine's own target, or null on a platform no target ships for.
pub fn hostTarget() ?Target {
    return switch (builtin.os.tag) {
        .windows => .windows,
        .linux => .linux,
        .macos => .macos,
        else => null,
    };
}

/// Longest itch.io page (`user/game`).
pub const max_itch_bytes = 128;
/// Longest channel name.
pub const max_channel_bytes = 64;
/// Longest update base URL.
pub const max_url_bytes = 512;
/// Longest path of `include`.
pub const max_include_bytes = 1024;

pub const Settings = struct {
    /// What a publish builds; null means this machine's own platform.
    targets: ?[]const Target = null,
    /// The itch.io page, `user/game`; empty uploads nowhere.
    itch: []const u8 = "",
    /// The itch.io channel per target name; a missing one is the default.
    channels: ?std.json.ArrayHashMap([]const u8) = null,
    /// Base URL the signed `latest.json` is served from; empty ships no
    /// updater.
    update_url: []const u8 = "",
    /// Ship the launcher's debug information; false (the default) strips it
    /// from every build (`package/strip.zig`).
    keep_debug_symbols: bool = false,
    /// Files and folders a build takes along although it leaves what is called
    /// so behind, project-relative with `/` (`carried_files.Rule`).
    include: []const []const u8 = &.{},

    /// Refuse what no publish could mean.
    pub fn validate(self: Settings) Error!void {
        if (self.targets) |list| {
            if (list.len > max_targets) return error.InvalidPublishSettings;
            for (list, 0..) |target, index| {
                for (list[0..index]) |earlier| {
                    if (earlier == target) return error.InvalidPublishSettings;
                }
            }
        }
        if (!validItchPage(self.itch)) return error.InvalidPublishSettings;
        if (self.channels) |table| {
            var entries = table.map.iterator();
            while (entries.next()) |entry| {
                if (Target.parse(entry.key_ptr.*) == null) return error.InvalidPublishSettings;
                if (!validChannel(entry.value_ptr.*)) return error.InvalidPublishSettings;
            }
        }
        if (!validUpdateUrl(self.update_url)) return error.InvalidPublishSettings;
        for (self.include) |path| if (!validInclude(path)) return error.InvalidPublishSettings;
    }

    /// The targets a publish builds: the saved list, or this machine's own.
    /// Borrowed from `self` or `buffer`.
    pub fn targetList(self: *const Settings, buffer: *[max_targets]Target) []const Target {
        if (self.targets) |list| return list;
        const host = hostTarget() orelse return buffer[0..0];
        buffer[0] = host;
        return buffer[0..1];
    }

    /// Whether `target` is one a publish builds.
    pub fn builds(self: *const Settings, target: Target) bool {
        var buffer: [max_targets]Target = undefined;
        for (self.targetList(&buffer)) |listed| {
            if (listed == target) return true;
        }
        return false;
    }

    /// The itch.io channel `target` is pushed to.
    pub fn channel(self: *const Settings, target: Target) []const u8 {
        if (self.channels) |table| {
            if (table.map.get(target.text())) |named| return named;
        }
        return target.defaultChannel();
    }

    /// The settings as the doors print them (`get_publish_settings`,
    /// `zigame publish <dir> ls`), defaults filled in: the resolved target
    /// list and a channel for every target. Caller frees.
    pub fn json(self: *const Settings, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        defer writer.deinit();
        self.writeJson(&writer.writer) catch return error.OutOfMemory;
        return writer.toOwnedSlice();
    }

    fn writeJson(self: *const Settings, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var out: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2 } };
        try out.beginObject();
        try out.objectField("targets");
        try out.beginArray();
        var buffer: [max_targets]Target = undefined;
        for (self.targetList(&buffer)) |target| try out.write(target.text());
        try out.endArray();
        try out.objectField("itch");
        try out.write(self.itch);
        try out.objectField("channels");
        try out.beginObject();
        for (all_targets) |target| {
            try out.objectField(target.text());
            try out.write(self.channel(target));
        }
        try out.endObject();
        try out.objectField("update_url");
        try out.write(self.update_url);
        try out.objectField("keep_debug_symbols");
        try out.write(self.keep_debug_symbols);
        try out.objectField("include");
        try out.write(self.include);
        try out.endObject();
    }
};

/// `user/game`: two itch.io slugs (letters, digits, `-` and `_`) and one
/// slash; empty is "no page".
pub fn validItchPage(text: []const u8) bool {
    if (text.len == 0) return true;
    if (text.len > max_itch_bytes) return false;
    const slash = std.mem.indexOfScalar(u8, text, '/') orelse return false;
    return validSlug(text[0..slash]) and validSlug(text[slash + 1 ..]);
}

fn validSlug(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

/// An itch.io channel: letters, digits, `-`, `_` and `.`, non-empty.
pub fn validChannel(text: []const u8) bool {
    if (text.len == 0 or text.len > max_channel_bytes) return false;
    for (text) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return false;
    }
    return true;
}

/// `https://` and a host, no whitespace or control bytes; empty is "no
/// updater". The same rule `update.isSecureUrl` holds a manifest to.
pub fn validUpdateUrl(text: []const u8) bool {
    if (text.len == 0) return true;
    if (text.len > max_url_bytes) return false;
    const scheme = "https://";
    if (!std.ascii.startsWithIgnoreCase(text, scheme) or text.len == scheme.len) return false;
    for (text) |byte| {
        if (byte <= ' ' or byte == 127) return false;
    }
    return true;
}

/// A path in the project: relative, with `/`, and no way out of it.
fn validInclude(path: []const u8) bool {
    if (path.len == 0 or path.len > max_include_bytes or asset_path.escapesProject(path)) return false;
    for (path) |byte| if (byte < ' ' or byte == 127 or byte == '\\') return false;
    return true;
}

/// Check a patch's names and types and wrap it for `project.json`
/// (`{"publish": {…}}`). Objects merge (so one channel can be set alone),
/// arrays replace, and a null removes a field so its default comes back. The
/// merged manifest validates the values. Caller frees.
pub fn manifestPatch(allocator: std.mem.Allocator, json_text: []const u8) (Error || error{OutOfMemory})![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), json_text, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidPublishSettings,
    };
    if (value != .object) return error.InvalidPublishSettings;
    var entries = value.object.iterator();
    while (entries.next()) |entry| {
        const name = entry.key_ptr.*;
        const field = entry.value_ptr.*;
        if (std.mem.eql(u8, name, "targets")) {
            switch (field) {
                .null => {},
                .array => |list| for (list.items) |item| {
                    if (item != .string or Target.parse(item.string) == null) return error.InvalidPublishSettings;
                },
                else => return error.InvalidPublishSettings,
            }
        } else if (std.mem.eql(u8, name, "include")) {
            switch (field) {
                .null => {},
                .array => |list| for (list.items) |item| if (item != .string) return error.InvalidPublishSettings,
                else => return error.InvalidPublishSettings,
            }
        } else if (std.mem.eql(u8, name, "itch") or std.mem.eql(u8, name, "update_url")) {
            if (field != .null and field != .string) return error.InvalidPublishSettings;
        } else if (std.mem.eql(u8, name, "keep_debug_symbols")) {
            if (field != .null and field != .bool) return error.InvalidPublishSettings;
        } else if (std.mem.eql(u8, name, "channels")) {
            switch (field) {
                .null => {},
                .object => |table| {
                    var channels = table.iterator();
                    while (channels.next()) |channel_entry| {
                        if (Target.parse(channel_entry.key_ptr.*) == null) return error.InvalidPublishSettings;
                        switch (channel_entry.value_ptr.*) {
                            .null, .string => {},
                            else => return error.InvalidPublishSettings,
                        }
                    }
                },
                else => return error.InvalidPublishSettings,
            }
        } else return error.InvalidPublishSettings;
    }
    var object: std.json.ObjectMap = .empty;
    try object.put(arena.allocator(), "publish", value);
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    std.json.Stringify.value(std.json.Value{ .object = object }, .{}, &writer.writer) catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}

test {
    _ = @import("publish_settings_tests.zig");
}
