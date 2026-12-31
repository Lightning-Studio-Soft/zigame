//! Editor settings persisted as a small JSON file in the user's app-data directory.
//!
//! The directory comes from `SDL_GetPrefPath("zigame", "zigame")`, which resolves
//! (and creates) the per-user, per-application data folder on every platform:
//! `%APPDATA%\zigame\zigame\` on Windows, `~/.local/share/zigame/zigame/` on Linux,
//! `~/Library/Application Support/zigame/zigame/` on macOS. The file itself goes
//! through `std.Io` (a single-threaded instance; these are two synchronous calls).
//! A missing or unreadable file means defaults; a corrupt file is logged and
//! replaced on the next save. Two editors, or an editor and a command, each
//! write what they changed and leave the rest as the other one wrote it.
const std = @import("std");
const sdl3 = @import("sdl3");
const appearance = @import("appearance.zig");
const engine_release = @import("../package/engine_release.zig");
const whole_file = @import("../util/whole_file.zig");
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
    /// The card about Git came once by itself (`git_card.zig`).
    git_offered: bool = false,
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
    /// Settings → Coding agents. Passed at every spawn — Claude Code's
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
    /// **The accounts whose agent answered although its own status says "signed out"**: a
    /// Codex on a provider of the person's own. The setup card does not ask those to sign in
    /// again, until a turn fails for it (`agent_card.zig`). An account by its id, the usual
    /// one by its agent's name: another account of the same agent is still asked.
    accounts_that_answer: tips.Seen = .{},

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
/// The windows Settings → Coding agents offers, in its order; null is Auto.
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
    /// What the file held when this window last read or wrote it, so `save`
    /// can tell what changed since.
    saved: Settings,
    /// What could not be written: `save` runs on every frame, and on Windows a
    /// file that nobody may write is asked for a quarter of a second. So it is
    /// asked for again once something else changes, and at the end.
    refused: ?Settings = null,

    /// Read the file (or fall back to defaults). Never fails. A test reads the
    /// file that `override_variable` names, never this person's own.
    pub fn load(allocator: std.mem.Allocator) Store {
        const requested: ?[]const u8 = if (std.c.getenv(override_variable)) |value| std.mem.span(value) else null;
        const path = filePath(allocator, requested) catch |err| none: {
            log.warn("settings: no pref path ({s}); using defaults", .{@errorName(err)});
            break :none null;
        };
        return if (path) |owned| loadOwnedPath(allocator, owned) else .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} };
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
        const read = whole_file.read(allocator, threaded_io.io(), path, max_file_bytes) catch |err| {
            log.warn("settings: could not read {s} ({s}); using defaults", .{ path, @errorName(err) });
            return store;
        };
        const bytes = read orelse {
            log.info("settings: {s} not found; using defaults", .{path});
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

    /// Write what `current` changed since it was last read or saved. What
    /// another editor or a command wrote meanwhile stays in the file. It runs on
    /// every frame, so it waits for nobody who is writing: a later frame does it.
    pub fn save(self: *Store) void {
        self.write(false);
    }

    /// `save` for who has no later frame: it waits for its turn. Whether the file has it all now.
    pub fn saveAndWait(self: *Store) bool {
        self.refused = null;
        self.write(true);
        return std.meta.eql(self.current, self.saved);
    }

    fn write(self: *Store, waits: bool) void {
        if (std.meta.eql(self.current, self.saved)) return;
        if (self.refused) |refused| if (std.meta.eql(self.current, refused)) return;
        const path = self.path orelse return;
        const io = threaded_io.io();
        var turn = (if (waits) whole_file.Turn.take(io, path) else whole_file.Turn.takeNow(io, path)) catch |err| {
            if (waits) log.warn("settings: {s} not written ({s})", .{ path, @errorName(err) });
            return;
        };
        defer turn.end(io);
        self.hearOthers();
        const json = encode(self.allocator, self.onTopOf(io, path)) catch |err| {
            log.warn("settings: encode failed ({s})", .{@errorName(err)});
            return;
        };
        defer self.allocator.free(json);
        whole_file.replace(io, path, json, .{ .in_place = true }) catch |err| {
            log.warn("settings: could not write {s} ({s})", .{ path, @errorName(err) });
            self.refused = self.current;
            return;
        };
        self.refused = null;
        self.saved = self.current;
        log.info("settings: saved {s}", .{path});
    }

    /// The settings in the file as it is now, with what `current` changed.
    fn onTopOf(self: *const Store, io: std.Io, path: []const u8) Settings {
        const bytes = (whole_file.read(self.allocator, io, path, max_file_bytes) catch null) orelse return self.current;
        defer self.allocator.free(bytes);
        var theirs = parse(self.allocator, bytes) catch return self.current;
        carryChanges(Settings, &theirs, &self.current, &self.saved);
        // `hearOthers` has just put into `current` what the file says about these,
        // and a file that an older zigame wrote says nothing about them.
        inline for (comptime std.meta.fieldNames(SaidOnce)) |name| @field(theirs, name) = @field(self.current, name);
        return theirs;
    }

    /// Take over what another window wrote, since this one read the file, about
    /// what is said **once to a person** and not once in a window (`SaidOnce`).
    /// Each window keeps its own copy of these: one that did not hear would switch
    /// the tips on again and repeat what was had.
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
        if (written.git_offered) {
            self.current.git_offered = true;
            self.saved.git_offered = true;
        }
        if (written.accounts_that_answer) |ids| {
            if (std.meta.eql(self.current.accounts_that_answer, self.saved.accounts_that_answer)) self.current.accounts_that_answer = ids;
            self.saved.accounts_that_answer = ids;
        }
        if (written.tour_done) {
            self.current.tour_done = true;
            self.saved.tour_done = true;
        }
    }

    /// Save pending changes and release the path.
    pub fn deinit(self: *Store) void {
        _ = self.saveAndWait();
        if (self.path) |path| self.allocator.free(path);
        self.path = null;
    }
};

/// What a person is told once: the tips and their switch, what a version brought,
/// the first tour, the card about Git, and that an agent is signed out which answers all the same.
/// A file without one of the keys (an older zigame wrote it) says nothing about it.
const SaidOnce = struct {
    tips: ?tips.State = null,
    news_seen: ?engine_release.Version = null,
    accounts_that_answer: ?tips.Seen = null,
    tour_done: bool = false,
    git_offered: bool = false,
};

/// Put into `theirs` each setting that is not in `now` what it was `before`.
fn carryChanges(comptime Group: type, theirs: *Group, now: *const Group, before: *const Group) void {
    inline for (comptime std.meta.fieldNames(Group)) |name| {
        const Setting = @FieldType(Group, name);
        if (Setting == engine_release.State) {
            carryChanges(Setting, &@field(theirs, name), &@field(now, name), &@field(before, name));
        } else if (!std.meta.eql(@field(now, name), @field(before, name))) {
            @field(theirs, name) = @field(now, name);
        }
    }
}

/// **`ZIGAME_EDITOR_SETTINGS=<file>`** points the editor at another settings
/// file — how a live drive tries the interface size or the high-contrast
/// theme without rewriting the person's own `editor.json`.
pub const override_variable = "ZIGAME_EDITOR_SETTINGS";

/// The settings file: `requested`, what `override_variable` says, or this
/// person's own when it says nothing (unset or empty). **Null for that in a
/// test build**, so no test ever reads or writes it. Caller frees.
pub fn filePath(allocator: std.mem.Allocator, requested: ?[]const u8) !?[:0]u8 {
    if (requested) |file| {
        if (file.len > 0) return try allocator.dupeSentinel(u8, file, 0);
    }
    if (@import("builtin").is_test) return null;
    const pref = try sdl3.filesystem.getPrefPath("zigame", "zigame");
    defer sdl3.free(pref);
    return try std.mem.concatWithSentinel(allocator, u8, &.{ pref, file_name }, 0);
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
