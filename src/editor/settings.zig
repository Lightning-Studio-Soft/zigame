//! Editor settings persisted as a small JSON file in the user's app-data directory.
//!
//! The directory comes from `SDL_GetPrefPath("zigame", "zigame")`, which resolves
//! (and creates) the per-user, per-application data folder on every platform:
//! `%APPDATA%\zigame\zigame\` on Windows, `~/.local/share/zigame/zigame/` on Linux,
//! `~/Library/Application Support/zigame/zigame/` on macOS. The file itself goes
//! through `std.Io` (a single-threaded instance; these are two synchronous calls).
//! A missing or unreadable file means defaults; a corrupt file is logged and
//! replaced on the next save.
const std = @import("std");
const sdl3 = @import("sdl3");
const appearance = @import("appearance.zig");
const engine_release = @import("../package/engine_release.zig");
const tips = @import("tips.zig");

/// Blocking file access; nothing here needs the async machinery.
var threaded_io: std.Io.Threaded = .init_single_threaded;

/// Largest settings file we will read.
const max_file_bytes = 64 * 1024;

const log = @import("../util/log.zig").scoped(.settings);

/// File name inside the pref path.
pub const file_name = "editor.json";

/// The persisted values. Add fields with defaults; unknown fields in old files are ignored.
pub const Settings = struct {
    /// Chat | preview split: fraction of the width given to the chat pane.
    split_ratio: f32 = 0.38,
    /// **Turn the frosted blur off.** Every glass surface then draws the design
    /// system's near-opaque fallback: same tint, same hairline, same top-edge
    /// highlight, no blurred copy of what is behind it. The accessibility
    /// opt-out (macOS calls it "Reduce transparency"), and the cheap arm on a
    /// machine whose GPU would rather not re-capture a viewport.
    /// `theme_dvui.applyPreference` is what reads it; `ZIGAME_GLASS=0`/`1` in
    /// the environment wins over it, which is how a measuring run pins an arm.
    reduced_transparency: bool = false,
    /// **Still every animation** (Settings → Appearance): a sheet,
    /// a menu, a page or a notice shows its last state on the frame it is
    /// asked for (docs/EDITOR.md → "Motion"). `appearance.apply` hands it to
    /// the design system between frames, where dvui's own widgets read it too.
    reduced_motion: bool = false,
    /// **The inspect drawer's width**, in logical pixels, as a person dragged
    /// its edge; null follows the picture (`inspect_drawer.widthFor`, which
    /// also clamps whatever is here to the window it is drawn in).
    drawer_width: ?f32 = null,
    // The debug-draw layers are the PROJECT's since 2026-10-10
    // (`project/debug_draw_file.zig`): one set per person, put into every
    // project the editor opened, drew a live drive's leftover lines over
    // every screenshot of a fresh one. An old file's `debug_draw` key is
    // skipped (`parse` ignores unknown fields).
    /// **The first-launch tour has been finished or closed** (`tour.zig`).
    /// Per user, not per project: it
    /// greets a person once. A file written before the tour existed has no
    /// such key, which is exactly "never seen it". `/tour` and the F1 sheet
    /// start it again whatever this says.
    tour_done: bool = false,
    /// **The interface size**, per cent, on top of the display's own scale:
    /// 80 to 200, 100 by default. dvui's
    /// `Window.content_scale`, applied between frames by `appearance.apply`;
    /// `parse` clamps whatever a hand-edited file says into range.
    ui_scale_percent: u16 = appearance.default_ui_scale_percent,
    /// **The editor's palette**: `standard`, or `high_contrast` — every text and
    /// focus-ring pairing at WCAG AA, and no translucency
    /// (`theme_dvui.high_contrast_tokens`).
    theme: appearance.Theme = .standard,
    /// **Opt-in crash reports** (docs/PRIVACY.md). Off unless the person turns
    /// it on in Settings → Privacy; when on, a crash writes ONE local
    /// file — the panic message, the stack, the engine version and the OS,
    /// nothing from the project — into a folder the person can open and send
    /// themselves (`crash_report.zig`). Nothing is ever uploaded.
    crash_reports: bool = false,
    /// **When the agent's CLI compacts its conversation**, in tokens:
    /// Settings → Agent. Passed at every spawn — Claude Code's
    /// `CLAUDE_CODE_AUTO_COMPACT_WINDOW`, Codex's
    /// `model_auto_compact_token_limit` — unless the person set their own;
    /// null is Auto, the CLI's own window. A file from before the setting has
    /// no key, which is the default; `parse` clamps a hand-edited one into
    /// the 100k–1M Claude Code accepts.
    agent_compact_tokens: ?u32 = default_agent_compact_tokens,
    /// **Is a newer zigame out?** (`package/engine_release.zig`, docs/EDITOR.md
    /// → "A newer zigame"): whether the first launch asked (it asks once, and
    /// a card left unanswered is "off"), whether the daily check is on (off
    /// unless the person said yes; Settings → Updates), and what the last
    /// check read: when, the newest version, its page, and the
    /// version whose line was dismissed, and **Install updates automatically**
    /// (off unless the person turns it on). A test
    /// build's editor starts with it answered "off", so an editor a test opens
    /// shows the question only when the test asks for it (`update_notice_tests`
    /// hands its chat a state of its own).
    update_check: engine_release.State = if (@import("builtin").is_test) .{ .choice = .off } else .{},
    /// **The offers over the chat box** (`tips.zig`, docs/EDITOR.md → "What zigame can do"):
    /// whether they come (Settings → Appearance), and which this person had.
    tips: tips.State = .{},
    /// **The version whose news this person had** (`whats_new.zig`): "New in
    /// 1.1" comes once after an update, and never on a first launch. A test
    /// build's editor had every one, so its chat holds only what a test puts there.
    news_seen: engine_release.Version = if (@import("builtin").is_test) .of("99") else .{},

    /// What `appearance.apply` needs out of this file.
    pub fn appearancePreferences(self: Settings) appearance.Preferences {
        return .{ .ui_scale_percent = self.ui_scale_percent, .theme = self.theme, .reduced_motion = self.reduced_motion };
    }
};

/// The compaction window a person who never chose gets: far below a
/// 1M-context model's own, so a long build carries a smaller, cheaper
/// context; a model whose own window is smaller caps it there (Claude Code
/// "capped to … by model", Codex clamps to the model's limit).
pub const default_agent_compact_tokens: u32 = 300_000;
/// The windows Settings → Agent offers, in its order; null is Auto.
pub const agent_compact_choices = [_]?u32{ 200_000, default_agent_compact_tokens, 400_000, null };
/// The range a hand-edited window is clamped into: what Claude Code accepts
/// ("100k–1M tokens", 2.1.301).
pub const agent_compact_min: u32 = 100_000;
/// See `agent_compact_min`.
pub const agent_compact_max: u32 = 1_000_000;

/// Loads once, tracks changes, saves on demand and on `deinit`.
pub const Store = struct {
    allocator: std.mem.Allocator,
    /// Absolute path of the JSON file, or null when the pref path is unavailable.
    path: ?[:0]u8,
    /// Live values the shell reads and writes.
    current: Settings,
    /// What the file held when this window last read or wrote it, so `save` can
    /// skip when nothing changed.
    saved: Settings,

    /// Read the file (or fall back to defaults). Never fails. A test reads the
    /// file that `override_variable` names, never this person's own.
    pub fn load(allocator: std.mem.Allocator) Store {
        if (@import("builtin").is_test and std.c.getenv(override_variable) == null) return .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} };
        const path = resolvePath(allocator) catch |err| {
            log.warn("settings: no pref path ({s}); using defaults", .{@errorName(err)});
            return .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} };
        };
        return loadOwnedPath(allocator, path);
    }

    /// `load` from a file the caller names (copied) — how a test reads and
    /// writes an `editor.json` of its own instead of this user's.
    pub fn loadPath(allocator: std.mem.Allocator, file: []const u8) Store {
        const path = allocator.dupeSentinel(u8, file, 0) catch return .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} };
        return loadOwnedPath(allocator, path);
    }

    fn loadOwnedPath(allocator: std.mem.Allocator, owned: [:0]u8) Store {
        var store: Store = .{ .allocator = allocator, .path = owned, .current = .{}, .saved = .{} };
        const path = store.path orelse return store;
        const io = threaded_io.io();
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_file_bytes)) catch |err| {
            if (err == error.FileNotFound) {
                log.info("settings: {s} not found; using defaults", .{path});
            } else {
                log.warn("settings: could not read {s} ({s}); using defaults", .{ path, @errorName(err) });
            }
            return store;
        };
        defer allocator.free(bytes);
        if (parse(allocator, bytes)) |settings| {
            store.current = settings;
            store.saved = settings;
            log.info("settings: loaded {s}", .{path});
        } else |err| {
            log.warn("settings: {s} unreadable ({s}); using defaults", .{ path, @errorName(err) });
        }
        return store;
    }

    /// Write the file if `current` differs from what was last saved.
    pub fn save(self: *Store) void {
        if (std.meta.eql(self.current, self.saved)) return;
        const path = self.path orelse return;
        self.hearOthers();
        const json = encode(self.allocator, self.current) catch |err| {
            log.warn("settings: encode failed ({s})", .{@errorName(err)});
            return;
        };
        defer self.allocator.free(json);
        const io = threaded_io.io();
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json }) catch |err| {
            log.warn("settings: could not write {s} ({s})", .{ path, @errorName(err) });
            return;
        };
        self.saved = self.current;
        log.info("settings: saved {s}", .{path});
    }

    /// Take over what another window wrote, since this one read the file, about
    /// what is said **once to a person** and not once in a window (`SaidOnce`).
    /// Each window keeps its own copy of the settings and writes all of it: the
    /// one that saves last would switch the tips on again and repeat what was had.
    pub fn hearOthers(self: *Store) void {
        const path = self.path orelse return;
        const bytes = std.Io.Dir.cwd().readFileAlloc(threaded_io.io(), path, self.allocator, .limited(max_file_bytes)) catch return;
        defer self.allocator.free(bytes);
        const parsed = std.json.parseFromSlice(SaidOnce, self.allocator, bytes, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();
        const written = parsed.value;
        if (written.tips) |tips_there| {
            // The switch as it was last set, unless it was just set here.
            if (self.current.tips.on == self.saved.tips.on) self.current.tips.on = tips_there.on;
            self.current.tips.seen.addAll(&tips_there.seen);
            self.saved.tips = tips_there;
        }
        if (written.news_seen) |version| {
            if (std.meta.eql(self.current.news_seen, self.saved.news_seen)) self.current.news_seen = version;
            self.saved.news_seen = version;
        }
        if (written.tour_done) {
            self.current.tour_done = true;
            self.saved.tour_done = true;
        }
    }

    /// Save pending changes and release the path.
    pub fn deinit(self: *Store) void {
        self.save();
        if (self.path) |path| self.allocator.free(path);
        self.path = null;
    }
};

/// What a person is told once: the tips and their switch, what a version brought,
/// the first tour. A file without one of the keys (an older zigame wrote it) says
/// nothing about it.
const SaidOnce = struct {
    tips: ?tips.State = null,
    news_seen: ?engine_release.Version = null,
    tour_done: bool = false,
};

fn resolvePath(allocator: std.mem.Allocator) ![:0]u8 {
    const requested: ?[]const u8 = if (std.c.getenv(override_variable)) |value| std.mem.span(value) else null;
    if (try overridePath(allocator, requested)) |path| return path;
    const pref = try sdl3.filesystem.getPrefPath("zigame", "zigame");
    defer sdl3.free(pref);
    return std.mem.concatWithSentinel(allocator, u8, &.{ pref, file_name }, 0);
}

/// **`ZIGAME_EDITOR_SETTINGS=<file>`** points the editor at another settings
/// file — how a live drive tries the interface size or the high-contrast
/// theme without rewriting the person's own `editor.json`.
pub const override_variable = "ZIGAME_EDITOR_SETTINGS";

/// The file `override_variable` names, or null when it names none (unset or
/// empty). Caller frees.
pub fn overridePath(allocator: std.mem.Allocator, requested: ?[]const u8) !?[:0]u8 {
    const text = requested orelse return null;
    if (text.len == 0) return null;
    return try allocator.dupeSentinel(u8, text, 0);
}

/// Decode JSON into `Settings`, clamping values into their valid ranges.
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !Settings {
    var parsed = try std.json.parseFromSlice(Settings, allocator, bytes, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    var settings = parsed.value;
    if (!std.math.isFinite(settings.split_ratio)) settings.split_ratio = 0.38;
    settings.split_ratio = std.math.clamp(settings.split_ratio, 0.1, 0.9);
    if (settings.drawer_width) |dragged| {
        if (!std.math.isFinite(dragged) or dragged <= 0) settings.drawer_width = null;
    }
    settings.ui_scale_percent = appearance.clampPercent(settings.ui_scale_percent);
    if (settings.agent_compact_tokens) |tokens| settings.agent_compact_tokens = std.math.clamp(tokens, agent_compact_min, agent_compact_max);
    settings.update_check.sanitize();
    return settings;
}

/// The person's settings as their file holds them, read once without keeping
/// a store — for what starts before the shell has its own (the agent's first
/// spawn). Defaults in a test build, which never reads the person's file.
pub fn readCurrent(allocator: std.mem.Allocator) Settings {
    if (@import("builtin").is_test) return .{};
    var store = Store.load(allocator);
    defer store.deinit();
    return store.current;
}

/// Encode `Settings` as indented JSON. Caller frees.
pub fn encode(allocator: std.mem.Allocator, settings: Settings) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, settings, .{ .whitespace = .indent_2 });
}

test {
    _ = @import("settings_tests.zig");
}
