//! `project.json` — the project manifest.
//!
//! ```json
//! {
//!   "name": "MyGame",
//!   "engine": "1.0.0",
//!   "default_scene": "scenes/main.json",
//!   "agent": { "allow": ["mcp__zigame__spawn"] }
//! }
//! ```
//!
//! `agent.allow` is optional and read for compatibility only: tool-permission
//! rules Phase 3 meant to seed into the hosted agent's "always allow" list.
//! **Nothing honours it**, and nothing may: a project is something people
//! clone, and what the person always allows lives outside every project, per
//! user (`project/permissions.zig`) — `agent_session_permissions_tests.zig`
//! holds a project that lists a tool here to asking about it. Unknown keys are
//! ignored on read (older engines stay compatible) and reported by `validate`.
const std = @import("std");
const builtin = @import("builtin");
const json_depth = @import("../util/json_depth.zig");
const json_rewrite = @import("../util/json_rewrite.zig");
const formats = @import("formats.zig");
const old_keys = @import("old_keys.zig");
pub const physics_settings = @import("physics_settings.zig");
pub const audio_settings = @import("audio_settings.zig");
pub const rendering_settings = @import("rendering_settings.zig");
pub const metadata_settings = @import("metadata_settings.zig");
pub const editor_settings = @import("editor_settings.zig");
pub const perf_settings = @import("perf_settings.zig");
/// How the game plays over the network: the lockstep tick rate.
pub const net_settings = @import("net_settings.zig");
/// Where a publish goes: targets, the itch.io page, the update URL.
pub const publish_settings = @import("publish_settings.zig");

/// The engine version written into new manifests — `version.zig`'s, the one
/// place it is written.
pub const engine_version = @import("../version.zig").engine;

/// File name inside the project root.
pub const file_name = "project.json";

/// Largest manifest `parse` accepts.
pub const max_bytes: usize = 1024 * 1024;

/// Shared by project settings, the standalone host and packaging. An empty
/// caption uses the project's name. Size is in SDL window coordinates; the
/// framebuffer can be larger on displays with a higher pixel density.
pub const Window = struct {
    pub const max_title_bytes: usize = 255;
    pub const max_dimension: u32 = 65535;
    title: []const u8 = "",
    width: u32 = 1280,
    height: u32 = 720,
    fullscreen: bool = false,
    vsync: bool = true,

    pub fn validate(self: Window) error{InvalidWindowSettings}!void {
        if (self.width == 0 or self.width > max_dimension or self.height == 0 or self.height > max_dimension)
            return error.InvalidWindowSettings;
        if (self.title.len > max_title_bytes or std.mem.indexOfScalar(u8, self.title, 0) != null or !std.unicode.utf8ValidateSlice(self.title))
            return error.InvalidWindowSettings;
    }

    /// Check a partial settings edit. Strings borrow the supplied JSON; callers
    /// persist or copy the result before releasing that document.
    pub fn overlay(self: Window, patch: std.json.Value) error{InvalidWindowSettings}!Window {
        if (patch != .object) return error.InvalidWindowSettings;
        var next = self;
        var fields = patch.object.iterator();
        while (fields.next()) |field| {
            const name = field.key_ptr.*;
            const value = field.value_ptr.*;
            if (std.mem.eql(u8, name, "title")) {
                next.title = switch (value) {
                    .null => "",
                    .string => |text| text,
                    else => return error.InvalidWindowSettings,
                };
            } else if (std.mem.eql(u8, name, "width")) {
                next.width = try dimension(value, 1280);
            } else if (std.mem.eql(u8, name, "height")) {
                next.height = try dimension(value, 720);
            } else if (std.mem.eql(u8, name, "fullscreen")) {
                next.fullscreen = switch (value) {
                    .null => false,
                    .bool => |flag| flag,
                    else => return error.InvalidWindowSettings,
                };
            } else if (std.mem.eql(u8, name, "vsync")) {
                next.vsync = switch (value) {
                    .null => true,
                    .bool => |flag| flag,
                    else => return error.InvalidWindowSettings,
                };
            } else return error.InvalidWindowSettings;
        }
        try next.validate();
        return next;
    }

    fn dimension(value: std.json.Value, fallback: u32) error{InvalidWindowSettings}!u32 {
        if (value == .null) return fallback;
        if (value != .integer or value.integer < 1 or value.integer > max_dimension) return error.InvalidWindowSettings;
        return @intCast(value.integer);
    }
};

pub const Manifest = struct {
    /// Display name of the project.
    name: []const u8,
    /// Game identity, distinct from the engine version. Missing/empty values
    /// retain the established packaging defaults.
    version: ?[]const u8 = null,
    author: ?[]const u8 = null,
    icon: ?[]const u8 = null,
    /// Engine version the project was written for.
    engine: []const u8 = engine_version,
    /// Project-relative scene the editor opens first.
    default_scene: []const u8 = "scenes/main.json",
    /// Game window defaults. Hosts may override these for a single run.
    window: ?Window = null,
    /// Agent settings, when present.
    agent: ?Agent = null,
    /// Which physics engine simulates the scenes: "3d" (Jolt, the default) or
    /// "2d" (Box2D; the z axis is carried through untouched). docs/PHYSICS.md.
    physics: ?[]const u8 = null,
    gravity: ?[3]f32 = null,
    collision: ?physics_settings.Collision = null,
    /// Mix buses and the linear gain each starts at.
    audio: ?audio_settings.Settings = null,
    /// Project fallback when a camera has no PostProcess component.
    rendering: ?rendering_settings.Settings = null,
    /// The frame budget the perf overlay and its warning hold the game to
    /// (docs/PROJECT_FORMAT.md → "Performance budget").
    perf: ?perf_settings.Settings = null,
    /// How the game plays over the network — the lockstep tick rate
    /// (docs/PROJECT_FORMAT.md → "Network"); absent is 60 Hz.
    net: ?net_settings.Settings = null,
    /// What `/publish` builds and where it goes (docs/PROJECT_FORMAT.md →
    /// "Publish"); absent publishes this machine's platform.
    publish: ?publish_settings.Settings = null,
    /// The project's editor preferences (`editor.snap`), kept as raw JSON so
    /// a hand-edited block the engine cannot use never stops the project
    /// opening: `editor_settings.snapOf` reads it leniently, field by field,
    /// and every write is checked strictly by `editor_settings.snapPatch`.
    editor: ?std.json.Value = null,
    /// The packages the project uses — `[{"name","url","rev","hash"}]`
    /// (docs/PROJECT_FORMAT.md → "Packages"). Raw JSON for the same
    /// reason as `editor`: `packages/entries.zig` reads it leniently (an entry
    /// it cannot use is `check`'s to name, never a project that will not open)
    /// and the package ops write it strictly.
    packages: ?std.json.Value = null,
    /// The art style the whole game is drawn in — `{"style": "toon"}`
    /// (docs/RENDERING.md → "Art styles"). Raw JSON for the
    /// same reason as `editor`: `art_styles.fromManifestValue` reads it
    /// leniently (a style a newer engine drew is `check`'s warning, never a
    /// project that will not open) and `set_art_style` writes it.
    art_style: ?std.json.Value = null,
    /// Whose behaviour the project has, where zigame does something else now
    /// than an older one did: `{"as": "1.0.0", "strict_save_keys": true}`
    /// (docs/PROJECT_FORMAT.md → "Behaviour"); absent is `engine`'s. Raw JSON
    /// for the same reason as `editor`: `behaviour.zig` reads it leniently, and
    /// `set_behaviour` and an upgrade write it.
    behaviour: ?std.json.Value = null,
    /// The random seed every run starts from: Lua's `math.random`, particles
    /// and anything else that draws randomness (docs/TESTING.md ->
    /// "Determinism"). Fixed by default so two runs of the same replay produce
    /// the same numbers; set it to a different value to shuffle a playtest, and
    /// remember that changing it changes every state digest.
    seed: ?u64 = null,
    /// Fonts this project brought in: a name a `Label.font` can use, mapped to
    /// the project-relative TTF/OTF under `assets/fonts/`. `sans` and `mono`
    /// are always available (the design system's own faces) and may not be
    /// redefined here. docs/ASSETS.md → "Fonts".
    fonts: ?std.json.ArrayHashMap([]const u8) = null,

    /// The file behind a font name, or null when the project has no such font.
    pub fn fontPath(self: *const Manifest, name: []const u8) ?[]const u8 {
        const table = self.fonts orelse return null;
        return table.map.get(name);
    }

    /// How many project fonts there are.
    pub fn fontCount(self: *const Manifest) usize {
        const table = self.fonts orelse return 0;
        return table.map.count();
    }

    pub const Agent = struct {
        /// Read for compatibility and never honoured: a project cannot
        /// pre-approve a tool (the file comment).
        allow: []const []const u8 = &.{},
    };

    pub fn physicsSettings(self: *const Manifest) physics_settings.Error!physics_settings.Settings {
        const value: physics_settings.Settings = .{
            .mode = try physics_settings.Mode.parse(self.physics orelse "3d"),
            .gravity = self.gravity orelse physics_settings.default_gravity,
            .collision = self.collision orelse .{},
        };
        try value.validate();
        return value;
    }

    /// The `net` block, defaults filled in (a parsed manifest's is valid).
    pub fn netSettings(self: *const Manifest) net_settings.Settings {
        return self.net orelse .{};
    }

    pub fn metadataSettings(self: *const Manifest) metadata_settings.Error!metadata_settings.Settings {
        const version = self.version orelse "";
        const value: metadata_settings.Settings = .{
            .version = if (version.len == 0) metadata_settings.default_version else version,
            .author = self.author orelse "",
            .icon = self.icon orelse "",
        };
        try value.validate();
        return value;
    }
};

/// The keys above that have another name now, each said beside the new one
/// (`old_keys.zig`).
pub const renamed = old_keys.of(Manifest);

/// A test's own (`old_keys.zig`): until it is set back.
pub var pretend_renamed: []const old_keys.OldKey = &.{};

/// Every old key this zigame reads.
pub fn oldKeys() []const old_keys.OldKey {
    return if (builtin.is_test and pretend_renamed.len != 0) pretend_renamed else renamed;
}

/// **`json` as this zigame would have written it**, in `arena` or `json`
/// itself: an older file brought forward (`formats.zig`), an old key by the
/// name it has now. What is no JSON is answered as it is. Whoever parses the
/// file asks this first; `Project.readFile` does it for its callers. It says its
/// number, which stays in the file when a caller writes it back.
pub fn today(arena: std.mem.Allocator, json: []const u8) formats.Error![]const u8 {
    var now = try formats.text(arena, .project, json);
    if (now.ptr != json.ptr) now = try formats.stamp(arena, .project, try arena.dupe(u8, now));
    return old_keys.rewrite(arena, oldKeys(), now);
}

/// `today` for a text that is the caller's: takes `json`, and the answer is the
/// caller's to free. A newer zigame's file is answered as it is: `parse`
/// refuses it.
pub fn ownedToday(allocator: std.mem.Allocator, json: []u8) error{OutOfMemory}![]u8 {
    errdefer allocator.free(json);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const now = today(arena.allocator(), json) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else json;
    if (now.ptr == json.ptr) return json;
    const owned = try allocator.dupe(u8, now);
    allocator.free(json);
    return owned;
}

/// Parse a manifest; the returned `Parsed` owns every string (nothing aliases
/// `json`, which may be freed right after), `deinit` frees them.
pub fn parse(allocator: std.mem.Allocator, json: []const u8) !std.json.Parsed(Manifest) {
    // An unknown key is ignored here, but every settings edit re-encodes the
    // whole document, and std.json.Stringify panics past depth 256:
    // a file nested past `json_depth.max_depth` is refused.
    if (json_depth.exceeds(json, json_depth.max_depth)) return error.NestedTooDeep;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSlice(Manifest, allocator, try today(arena.allocator(), json), .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    errdefer parsed.deinit();
    if (parsed.value.window) |window| try window.validate();
    _ = try parsed.value.physicsSettings();
    if (parsed.value.audio) |value| try value.validate();
    if (parsed.value.rendering) |value| try value.validate();
    if (parsed.value.perf) |value| try value.validate();
    if (parsed.value.net) |value| try value.validate();
    if (parsed.value.publish) |value| try value.validate();
    _ = try parsed.value.metadataSettings();
    return parsed;
}

/// Encode a manifest as indented JSON with a trailing newline. Caller frees.
pub fn encode(allocator: std.mem.Allocator, manifest: Manifest) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    std.json.Stringify.value(manifest, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return formats.stamp(allocator, .project, try out.toOwnedSlice());
}

/// **Why a `project.json` is refused, and where**: the 1-based line and column
/// in the file, and what is wrong in the file's own words (the line itself is
/// quoted), so `zigame check` and every command that cannot open a project say
/// which hand edit to fix. `message` is owned by the allocator given to
/// `diagnose`.
pub const Problem = struct {
    line: u64,
    column: u64,
    message: []u8,
};

/// The first reason `parse` would refuse `json`, or null when it accepts it.
/// A JSON syntax or type error is placed by the scanner at the token it
/// stopped on; a value that parses but a settings model refuses is placed on
/// the line of its top-level key.
pub fn diagnose(allocator: std.mem.Allocator, written: []const u8) error{OutOfMemory}!?Problem {
    if (json_depth.exceeds(written, json_depth.max_depth)) {
        return .{ .line = 1, .column = 1, .message = try std.fmt.allocPrint(allocator, "project.json nests arrays and objects deeper than {d} levels; nothing the engine writes comes near that", .{json_depth.max_depth}) };
    }
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const json = today(arena.allocator(), written) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NewerFile, error.NoNumber => return try newerProblem(allocator, arena.allocator(), written),
    };
    var diagnostics: std.json.Diagnostics = .{};
    var scanner = std.json.Scanner.initCompleteInput(allocator, json);
    defer scanner.deinit();
    scanner.enableDiagnostics(&diagnostics);
    const parsed = std.json.parseFromTokenSource(Manifest, allocator, &scanner, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const line = @max(diagnostics.getLine(), 1);
            return .{
                .line = line,
                .column = @max(diagnostics.getColumn(), 1),
                .message = try std.fmt.allocPrint(allocator, "{s}: `{s}` ({s})", .{ describeJsonError(err), lineText(json, line), @errorName(err) }),
            };
        },
    };
    defer parsed.deinit();
    const value = parsed.value;
    if (value.window) |window| window.validate() catch |err| return try keyProblem(allocator, json, "window", "the window's size or settings are out of range", err);
    _ = physics_settings.Mode.parse(value.physics orelse "3d") catch |err| return try keyProblem(allocator, json, "physics", "\"physics\" is \"3d\" or \"2d\"", err);
    _ = value.physicsSettings() catch |err| {
        const key = if (value.gravity != null) "gravity" else "collision";
        return try keyProblem(allocator, json, key, "the physics settings are out of range", err);
    };
    if (value.audio) |audio| audio.validate() catch |err| return try keyProblem(allocator, json, "audio", "the audio buses are not valid", err);
    if (value.rendering) |rendering| rendering.validate() catch |err| return try keyProblem(allocator, json, "rendering", "the rendering settings are out of range", err);
    if (value.perf) |perf| perf.validate() catch |err| return try keyProblem(allocator, json, "perf", perf_settings.limits_text, err);
    if (value.net) |net| net.validate() catch |err| return try keyProblem(allocator, json, "net", net.problem() orelse "a network setting is not valid", err);
    if (value.publish) |publish| publish.validate() catch |err| return try keyProblem(allocator, json, "publish", "the publish settings are not valid (targets, an itch.io user/game page, channels, an https:// update URL, include with paths in the project, with /)", err);
    _ = value.metadataSettings() catch |err| {
        const key = if (value.icon != null) "icon" else if (value.version != null) "version" else "author";
        return try keyProblem(allocator, json, key, "the project details are not valid", err);
    };
    return null;
}

/// A project whose number this zigame does not read, on that number's line.
fn newerProblem(allocator: std.mem.Allocator, arena: std.mem.Allocator, json: []const u8) error{OutOfMemory}!Problem {
    const place = keyPlace(json, formats.formatOf(.project).member);
    return .{ .line = place.line, .column = place.column, .message = try allocator.dupe(u8, try formats.whyNot(arena, .project, json) orelse "it is not JSON") };
}

/// The first key some object of `json` has twice, in words and with both
/// lines, owned: `"//" twice, on lines 2 and 3`. Null for none. Zigame reads
/// such a file, as it leaves out the keys it does not know; whoever writes it
/// anew could keep one of the two.
pub fn repeatedKey(allocator: std.mem.Allocator, json: []const u8) error{OutOfMemory}!?[]u8 {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const file = try json_rewrite.read(arena.allocator(), json) orelse return null;
    const first, const second = try repeatedIn(arena.allocator(), &file) orelse return null;
    return try std.fmt.allocPrint(allocator, "\"{s}\" twice, on lines {d} and {d}", .{
        first.key,
        1 + std.mem.countScalar(u8, json[0..first.start], '\n'),
        1 + std.mem.countScalar(u8, json[0..second.start], '\n'),
    });
}

/// As deep as `json_rewrite.read` goes.
fn repeatedIn(arena: std.mem.Allocator, node: *const json_rewrite.Node) error{OutOfMemory}!?struct { json_rewrite.Member, json_rewrite.Member } {
    switch (node.what) {
        .object => |members| {
            var seen: std.StringHashMapUnmanaged(json_rewrite.Member) = .empty;
            for (members) |*member| {
                const entry = try seen.getOrPut(arena, member.key);
                if (entry.found_existing) return .{ entry.value_ptr.*, member.* };
                entry.value_ptr.* = member.*;
                if (try repeatedIn(arena, &member.node)) |two| return two;
            }
        },
        .array => |items| for (items) |*item| if (try repeatedIn(arena, item)) |two| return two,
        else => {},
    }
    return null;
}

/// A refused value, placed on its top-level key's line (the first line that
/// names the key; line 1 when the key cannot be found).
fn keyProblem(allocator: std.mem.Allocator, json: []const u8, key: []const u8, what: []const u8, err: anyerror) error{OutOfMemory}!Problem {
    const place = keyPlace(json, key);
    return .{
        .line = place.line,
        .column = place.column,
        .message = try std.fmt.allocPrint(allocator, "{s}: {s}: `{s}` ({s})", .{ key, what, lineText(json, place.line), @errorName(err) }),
    };
}

/// Where a top-level `key` is written in `json`: the 1-based line and column
/// of the first `"key"` in the file, or 1:1 when it is not there. How a value
/// a reader refuses is placed for a person to find (`diagnose`, and hot
/// reload's one log line, `ops/hot_reload_ops.zig`).
pub fn keyPlace(json: []const u8, key: []const u8) struct { line: u64, column: u64 } {
    var quoted_buffer: [64]u8 = undefined;
    const quoted = std.fmt.bufPrint(&quoted_buffer, "\"{s}\"", .{key}) catch key;
    var line: u64 = 1;
    var column: u64 = 1;
    if (std.mem.indexOf(u8, json, quoted)) |offset| {
        for (json[0..offset]) |byte| {
            if (byte == '\n') {
                line += 1;
                column = 1;
            } else column += 1;
        }
    }
    return .{ .line = line, .column = column };
}

/// Line `line` (1-based) of `json`, trimmed; "" past the end.
fn lineText(json: []const u8, line: u64) []const u8 {
    var lines = std.mem.splitScalar(u8, json, '\n');
    var number: u64 = 1;
    while (lines.next()) |text| : (number += 1) {
        if (number == line) return std.mem.trim(u8, text, " \t\r");
    }
    return "";
}

/// A JSON parse error in the words of the person who wrote the file.
fn describeJsonError(err: anyerror) []const u8 {
    return switch (err) {
        error.UnexpectedToken => "a value is not the kind its key takes (a number, a string, a list or an object)",
        error.SyntaxError => "this is not valid JSON",
        error.UnexpectedEndOfInput => "the file ends before its JSON does",
        error.DuplicateField => "a key appears twice",
        error.MissingField => "a required key is missing",
        error.InvalidNumber, error.Overflow, error.InvalidCharacter => "a number this key cannot hold",
        error.LengthMismatch => "a list has the wrong number of entries",
        error.InvalidEnumTag => "a value is not one of the names this key accepts",
        else => "this is not a valid manifest",
    };
}

test {
    _ = @import("manifest_tests.zig");
    _ = old_keys;
    _ = net_settings;
}
