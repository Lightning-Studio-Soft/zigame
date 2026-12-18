//! **`/settings` — the editor's own preferences, and the project's mix**
//! (docs/AUDIO.md → "Buses").
//!
//! A transient sheet like `/assets` and `/input`. General
//! contains appearance and the session mix; Game window validates and saves
//! the next run's window through the same ops as CLI and MCP.
//!
//! - **Appearance** — the one editor preference that is persisted
//!   (`editor/settings.zig`: reduced transparency, the accessibility opt-out
//!   macOS calls "Reduce transparency"), written into the same JSON file the
//!   shell loads at start-up.
//! - **Preview mix** — one slider per mix bus the PROJECT declares
//!   (`project.json` → `audio.buses`, `audio/buses.zig`), read through
//!   `ops.getBuses` and written through `ops.setBusVolume`, which is the same
//!   pair `zigame` and the agent use. `master` comes first, because it is the
//!   one that turns everything down. Each strip ends in a **meter**: the RMS
//!   of the bus's last 50 ms on a −60…0 dB bar, from the same `getBuses`
//!   (docs/AUDIO.md → "Meters"), re-read every frame the sheet is open.
//!
//! ⚠ **A bus volume is a session value, not a file.** `set_bus_volume` lasts
//! as long as the session and `project.json` says where a bus STARTS; the sheet
//! says so, and there is no checkpoint for moving it. The separate Audio tab
//! drafts saved bus names and gains, then applies through setAudioSettings.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const api = @import("../ops/api.zig");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const settings = @import("settings.zig");
const update_notice = @import("update_notice.zig");
const appearance = @import("appearance.zig");
const Session = @import("../ops/ops.zig").Session;
const log = @import("../util/log.zig").scoped(.settings);
const Window = @import("../project/manifest.zig").Window;
const InputSheet = @import("input_sheet.zig").InputSheet;
const snap_page_mod = @import("snap_settings_page.zig");
const signing_page_mod = @import("signing_settings_page.zig");
const permissions_page_mod = @import("permissions_settings_page.zig");
const tripo_page_mod = @import("tripo_settings_page.zig");
const lanes_page_mod = @import("lanes_settings_page.zig");
const editor_settings = @import("../project/editor_settings.zig");
const trusted_projects = @import("trusted_projects.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Allocator = std.mem.Allocator;

/// The tag the sheet's panel carries.
pub const sheet_tag = "settings-sheet";
/// The FIRST bus slider drawn, which is the one a scenario drags (a dvui tag
/// has to be unique within a frame).
pub const first_bus_tag = "settings-bus";
/// The reduced-transparency checkbox.
pub const transparency_tag = "settings-transparency";
/// The reduced-motion checkbox.
pub const motion_tag = "settings-motion";
/// The interface size's `−` and `+` buttons and the readout between them.
pub const ui_smaller_tag = "settings-ui-smaller";
pub const ui_larger_tag = "settings-ui-larger";
pub const ui_scale_readout_tag = "settings-ui-scale";
/// The high-contrast checkbox's cell.
pub const high_contrast_tag = "settings-high-contrast";
/// The crash-report checkbox's cell (General → Privacy).
pub const crash_reports_tag = "settings-crash-reports";
/// General → Agent: one button per `settings.agent_compact_choices`, in its
/// order (200k, 300k, 400k, Auto).
pub const agent_compact_tags = [_][]const u8{ "settings-compact-200k", "settings-compact-300k", "settings-compact-400k", "settings-compact-auto" };
/// Each choice's button text, in the same order.
const agent_compact_labels = [_][]const u8{ "200k", "300k", "400k", "Auto" };

comptime {
    std.debug.assert(agent_compact_tags.len == settings.agent_compact_choices.len);
    std.debug.assert(agent_compact_labels.len == settings.agent_compact_choices.len);
}
/// General → Privacy → Trusted projects: most rows drawn (the rest are counted).
pub const max_trusted_rows: usize = 8;
/// Each trusted row's Remove button, by row.
pub const trusted_remove_tags = blk: {
    var tags: [max_trusted_rows][]const u8 = undefined;
    for (&tags, 0..) |*tag, index| tag.* = std.fmt.comptimePrint("settings-trusted-remove-{d}", .{index});
    break :blk tags;
};
/// Each strip's meter FILL, by row (it is only drawn while the bus sounds).
pub const meter_tags = blk: {
    var tags: [max_buses][]const u8 = undefined;
    for (&tags, 0..) |*tag, index| tag.* = std.fmt.comptimePrint("settings-meter-{d}", .{index});
    break :blk tags;
};

/// Sheet size, logical pixels.
pub const sheet_width: f32 = 480;
pub const sheet_height: f32 = 420;

/// Buses held at once — `audio/buses.zig`'s cap, restated so this file does not
/// size itself from another module's number by accident.
pub const max_buses: usize = 16;
/// Longest bus name.
pub const max_name_len: usize = 31;
/// The loudest a slider may ask for. 1 is the file as recorded; above that is
/// gain, and 2 is as far as a mixer slider should ever let somebody go.
pub const max_volume: f32 = 2;

/// One mix bus, as `ops.getBuses` reported it. Fixed storage: the sheet is a
/// field of the preview pane and a refresh must not allocate.
pub const Bus = struct {
    name_text: [max_name_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    volume: f32 = 1,
    /// The strip's meter as the op last reported it (linear RMS / peak).
    rms: f32 = 0,
    peak: f32 = 0,

    pub fn name(self: *const Bus) []const u8 {
        return self.name_text[0..self.name_len];
    }
};

/// **The bus a slider fraction means.** The slider runs `0 … max_volume`, so
/// the fraction and the gain are not the same number, and the two directions
/// have to agree or a slider walks every time it is drawn.
///
/// ```zig
/// const gain = settings_sheet.volumeFromFraction(0.5); // 1.0
/// ```
pub fn volumeFromFraction(fraction: f32) f32 {
    return std.math.clamp(fraction, 0, 1) * max_volume;
}

pub fn fractionFromVolume(volume: f32) f32 {
    if (!std.math.isFinite(volume)) return 0;
    return std.math.clamp(volume / max_volume, 0, 1);
}

/// The quietest level a meter shows: anything below −60 dBFS is an empty bar.
pub const meter_floor_db: f32 = -60;

/// **How much of a meter bar a level fills**: its decibels on a −60…0 dBFS
/// scale, so a quiet bus still moves the bar and full scale fills it. 0 for
/// silence (and for anything not a number).
pub fn meterFraction(level: f32) f32 {
    if (!std.math.isFinite(level) or !(level > 0)) return 0;
    const decibels = 20 * std.math.log10(level);
    return std.math.clamp((decibels - meter_floor_db) / -meter_floor_db, 0, 1);
}

/// What the sheet asked the pane to do.
pub const Outcome = union(enum) {
    none,
    close,
    /// One preference changed and the store must be saved.
    preference,
    /// A bus moved; the caption is for the status strip.
    mixed: []const u8,
    /// Project window settings were saved for the next run.
    window_saved,
    physics_saved,
    audio_saved,
    rendering_saved,
    metadata_saved,
    /// General → Snapping… applied new gizmo steps (`set_snap_settings`).
    snap_saved,
    /// General → Code signing… saved this computer's signing setup
    /// (`set_signing`): the person's own file, never the project, so it is
    /// a notice and no checkpoint.
    signing_saved,
    input_changed: []const u8,
    /// General → Code signing and Blender → "Set up Blender…": the card lives in the CHAT,
    /// so the request crosses
    /// to it through the shell.
    open_blender_card,
    /// General → Agent → "Sign in again…": the sign-in is the CHAT's
    /// (`ChatPane.signInAgain`, its console card and the setup card's Check
    /// again), so the request crosses to it through the shell.
    sign_in_again,
};

/// General → Code signing and Blender's button.
pub const blender_tag = "settings-blender-setup";

/// General → Agent → "Sign in again…".
pub const sign_in_again_tag = "settings-agent-sign-in";

pub const SettingsSheet = struct {
    open: bool = false,
    page: enum { general, window, physics, audio, input, rendering, metadata, snap, signing, permissions, tripo } = .general,
    capture_cancel_rect: ?dvui.Rect.Physical = null,
    physics_page: @import("physics_settings_page.zig").Page = .{},
    audio_page: @import("audio_settings_page.zig").Page = .{},
    rendering_page: @import("rendering_settings_page.zig").Page = .{},
    metadata_page: @import("metadata_settings_page.zig").Page = .{},
    /// General → Snapping…: the gizmo's steps, drafted (a sub-page, so the
    /// sheet keeps its six tabs).
    snap_page: snap_page_mod.Page = .{},
    /// General → Code signing…: this computer's signing setup and its Test,
    /// drafted; a sub-page too.
    signing_page: signing_page_mod.Page = .{},
    /// General → Permissions…: what the person always allows and denies here,
    /// each with Remove, an Add, and the switch that skips every
    /// prompt; a sub-page too. Read when the sheet opens (General shows how
    /// many) and after every change.
    permissions_page: permissions_page_mod.Page = .{},
    /// General → Tripo → Tripo account…: the person's own Tripo key,
    /// set or not, linked and forgotten; a sub-page too. Read when the sheet
    /// opens (General says whether it is linked) and after every change.
    tripo_page: tripo_page_mod.Page = .{},
    /// General → Lanes: how many lane copies are kept and whether they are
    /// uploaded (`lane_keep`), the person's own; read when the sheet opens
    /// and after every change.
    lanes_section: lanes_page_mod.Section = .{},
    window_title: [Window.max_title_bytes + 1]u8 = @splat(0),
    window_width: [16]u8 = @splat(0),
    window_height: [16]u8 = @splat(0),
    window_fullscreen: bool = false,
    window_vsync: bool = true,
    window_problem: []const u8 = "",
    buses: [max_buses]Bus = @splat(.{}),
    bus_count: usize = 0,
    /// Where the Appearance and Privacy rows keep their answers when the sheet
    /// was drawn without the editor's settings store (a test fixture): the
    /// controls still move, nothing is saved and nothing applies them.
    fallback: settings.Settings = .{},
    /// A caption for the strip, written by the last change.
    caption: [96]u8 = @splat(0),
    caption_len: usize = 0,
    /// **General → Privacy → Trusted projects** (docs/PRIVACY.md → "Trusting
    /// a project"): this user's list, read when the sheet opens — never on
    /// the draw path — and written by Remove.
    trusted: ?trusted_projects.List = null,
    /// Where that list lives; resolved when the sheet opens.
    trusted_file: ?[]u8 = null,
    /// The list's file instead of this user's own — how a test gives the
    /// sheet a list of its own (`trusted_projects.filePath` is null in a test
    /// build).
    trusted_file_override: ?[]const u8 = null,
    /// The project's settings revision the drafts were last read at
    /// (`Session.settingsRevision`); `followProject` re-reads when it moves.
    seen_revision: u32 = 0,
    /// Each draft as it was last read from the file: a draft still equal to
    /// its baseline holds no unsaved edit, so a change on disk may replace it.
    baselines: Baselines = .{},

    /// See `SettingsSheet.baselines`.
    pub const Baselines = struct {
        window: WindowDraft = .{ .title = @splat(0), .width = @splat(0), .height = @splat(0), .fullscreen = false, .vsync = true },
        physics_page: @import("physics_settings_page.zig").Page = .{},
        audio_page: @import("audio_settings_page.zig").Page = .{},
        rendering_page: @import("rendering_settings_page.zig").Page = .{},
        metadata_page: @import("metadata_settings_page.zig").Page = .{},
        snap_page: snap_page_mod.Page = .{},
    };

    /// Open the sheet and read the mix.
    pub fn show(self: *SettingsSheet, session: *Session, allocator: Allocator) void {
        self.open = true;
        self.readTrusted(allocator);
        self.refresh(session, allocator);
        self.readWindow(session, allocator);
        self.physics_page.show(session, allocator);
        self.audio_page.show(session, allocator);
        self.rendering_page.show(session, allocator);
        self.metadata_page.show(session, allocator);
        self.snap_page.show(session, allocator);
        self.permissions_page.open(session, allocator);
        self.tripo_page.open(session, allocator);
        self.lanes_section.show(session, allocator);
        self.rebaseline(session);
    }

    /// **Open straight on General → Permissions…** — the chat's `/permissions`
    /// and `/bypass_permissions on`. Call after `show`.
    pub fn openPermissions(self: *SettingsSheet, session: *Session, allocator: Allocator) void {
        self.permissions_page.open(session, allocator);
        self.page = .permissions;
    }

    /// Re-read the buses through `ops.getBuses` — on open and after every
    /// write, so what the sheet shows is what the mixer holds.
    pub fn refresh(self: *SettingsSheet, session: *Session, allocator: Allocator) void {
        const list = session.ops().getBuses(allocator) catch |err| {
            log.warn("/settings: {s}", .{@errorName(err)});
            return;
        };
        defer Session.freeBuses(allocator, list);
        self.bus_count = 0;
        for (list) |row| {
            if (self.bus_count >= max_buses) break;
            var bus: Bus = .{ .volume = row.volume, .rms = row.rms, .peak = row.peak };
            const taken = @min(row.name.len, max_name_len);
            @memcpy(bus.name_text[0..taken], row.name[0..taken]);
            bus.name_len = @intCast(taken);
            self.buses[self.bus_count] = bus;
            self.bus_count += 1;
        }
    }

    pub fn slice(self: *const SettingsSheet) []const Bus {
        return self.buses[0..self.bus_count];
    }

    /// Re-read ONLY the meters (the volumes are the sheet's own until a
    /// slider moves), every frame the mix section is drawn. Answers whether
    /// any strip is sounding, so the pane keeps redrawing while it does.
    fn refreshLevels(self: *SettingsSheet, session: *Session, allocator: Allocator) bool {
        // The list on the stack: a heap list every frame is what made the
        // open General page allocate on every frame it drew. The most strips
        // there are, with their names, fit with room to spare; a bigger mix
        // would still read, from the heap.
        var buffer: [4096]u8 = undefined;
        var scratch: std.heap.BufferFirstAllocator = .init(&buffer, allocator);
        const list = session.ops().getBuses(scratch.allocator()) catch return false;
        defer Session.freeBuses(scratch.allocator(), list);
        var sounding = false;
        for (self.buses[0..self.bus_count]) |*bus| {
            for (list) |row| {
                if (!std.mem.eql(u8, row.name, bus.name())) continue;
                bus.rms = row.rms;
                bus.peak = row.peak;
                if (row.rms > 0) sounding = true;
                break;
            }
        }
        return sounding;
    }

    fn readWindow(self: *SettingsSheet, session: *Session, allocator: Allocator) void {
        self.window_problem = "";
        const bytes = session.ops().getWindowSettings(allocator) catch {
            self.window_problem = "Window settings could not be read.";
            return;
        };
        defer allocator.free(bytes);
        const parsed = std.json.parseFromSlice(Window, allocator, bytes, .{}) catch {
            self.window_problem = "Window settings could not be read.";
            return;
        };
        defer parsed.deinit();
        const value = parsed.value;
        @memset(&self.window_title, 0);
        @memcpy(self.window_title[0..value.title.len], value.title);
        @memset(&self.window_width, 0);
        @memset(&self.window_height, 0);
        _ = std.fmt.bufPrint(&self.window_width, "{d}", .{value.width}) catch unreachable;
        _ = std.fmt.bufPrint(&self.window_height, "{d}", .{value.height}) catch unreachable;
        self.window_fullscreen = value.fullscreen;
        self.window_vsync = value.vsync;
    }

    fn applyWindow(self: *SettingsSheet, session: *Session) bool {
        const width = std.fmt.parseInt(u32, std.mem.sliceTo(&self.window_width, 0), 10) catch 0;
        const height = std.fmt.parseInt(u32, std.mem.sliceTo(&self.window_height, 0), 10) catch 0;
        if (width == 0 or height == 0 or width > Window.max_dimension or height > Window.max_dimension) {
            self.window_problem = "Size must be 1 to 65535 whole pixels.";
            return false;
        }
        const value: Window = .{
            .title = std.mem.sliceTo(&self.window_title, 0),
            .width = width,
            .height = height,
            .fullscreen = self.window_fullscreen,
            .vsync = self.window_vsync,
        };
        value.validate() catch {
            self.window_problem = "Enter a valid window title.";
            return false;
        };
        var buffer: [2048]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        std.json.Stringify.value(value, .{}, &writer) catch unreachable;
        session.ops().setWindowSettings(writer.buffered()) catch {
            self.window_problem = "Window settings could not be saved.";
            return false;
        };
        self.window_problem = "";
        return true;
    }

    /// Release what `show` read (the trusted list, the always-allowed rows).
    pub fn deinit(self: *SettingsSheet, allocator: Allocator) void {
        if (self.trusted) |*list| list.deinit();
        self.trusted = null;
        if (self.trusted_file) |file| allocator.free(file);
        self.trusted_file = null;
        self.permissions_page.deinit();
        self.tripo_page.deinit();
    }

    /// Read the trusted list the Privacy section shows.
    fn readTrusted(self: *SettingsSheet, allocator: Allocator) void {
        self.deinit(allocator);
        self.trusted_file = if (self.trusted_file_override) |file| allocator.dupe(u8, file) catch null else trusted_projects.filePath(allocator);
        const file = self.trusted_file orelse return;
        self.trusted = trusted_projects.loadFile(allocator, blocking_io.io(), file);
    }

    /// A bus by name, or null — what a test asks after a drag.
    pub fn find(self: *const SettingsSheet, name: []const u8) ?*const Bus {
        for (self.buses[0..self.bus_count]) |*bus| {
            if (std.mem.eql(u8, bus.name(), name)) return bus;
        }
        return null;
    }

    fn note(self: *SettingsSheet, comptime format: []const u8, args: anytype) []const u8 {
        const text = std.fmt.bufPrint(&self.caption, format, args) catch "Changed the mix";
        self.caption_len = text.len;
        return self.caption[0..self.caption_len];
    }

    // ─── Following project.json while open ──────────────────────────────────

    /// The game window draft as one comparable value.
    const WindowDraft = struct {
        title: [Window.max_title_bytes + 1]u8,
        width: [16]u8,
        height: [16]u8,
        fullscreen: bool,
        vsync: bool,
    };

    fn windowDraft(self: *const SettingsSheet) WindowDraft {
        return .{
            .title = self.window_title,
            .width = self.window_width,
            .height = self.window_height,
            .fullscreen = self.window_fullscreen,
            .vsync = self.window_vsync,
        };
    }

    /// The drafted pages, by field name — each read with `show`.
    const page_fields = .{ "physics_page", "audio_page", "rendering_page", "metadata_page", "snap_page" };

    /// Remember every draft as the file holds it now, and the revision it
    /// was read at: an untouched draft is one still equal to its baseline.
    fn rebaseline(self: *SettingsSheet, session: *Session) void {
        self.seen_revision = session.settingsRevision();
        self.baselines.window = self.windowDraft();
        inline for (page_fields) |name| @field(self.baselines, name) = @field(self, name);
    }

    /// **The sheet never keeps a stale value**:
    /// when the project's settings moved since the drafts were read — a hand
    /// edit of `project.json` reloaded from disk, the agent's `set_*` op, an
    /// undo — every draft the person has NOT edited is read again, and the
    /// mix with it. A draft with an unsaved edit stays theirs: Apply writes it
    /// over the file, as it always did.
    fn followProject(self: *SettingsSheet, session: *Session, allocator: Allocator) void {
        if (session.settingsRevision() == self.seen_revision) return;
        self.seen_revision = session.settingsRevision();
        if (std.meta.eql(self.windowDraft(), self.baselines.window)) {
            self.readWindow(session, allocator);
            self.baselines.window = self.windowDraft();
        }
        inline for (page_fields) |name| {
            const page = &@field(self, name);
            const baseline = &@field(self.baselines, name);
            const Page = @TypeOf(page.*);
            // Read into a copy: `show` also resets how the page is viewed (its
            // scroll), and a page that follows the file stays where it was.
            var fresh = page.*;
            fresh.show(session, allocator);
            if (sameDraft(Page, page, baseline)) copyDraft(Page, page, &fresh);
            baseline.* = fresh;
        }
        // The buses (names and starting gains) are the mixer's, rebuilt when
        // the file's `audio` changed.
        self.refresh(session, allocator);
    }

    /// The fields that only say how a page is VIEWED — its scroll, a message,
    /// whether a section is open — and are no part of its draft.
    const view_fields = [_][]const u8{ "scroll", "scroll_to_end", "problem", "problem_buffer", "read_ok", "collision_open" };

    /// Whether two copies of a settings page hold the same draft: every field
    /// but the `view_fields`, compared by value.
    fn sameDraft(comptime Page: type, left: *const Page, right: *const Page) bool {
        inline for (@typeInfo(Page).@"struct".field_names) |field_name| {
            const view_only = comptime blk: {
                for (view_fields) |name| {
                    if (std.mem.eql(u8, name, field_name)) break :blk true;
                }
                break :blk false;
            };
            if (!view_only and !std.meta.eql(@field(left.*, field_name), @field(right.*, field_name))) return false;
        }
        return true;
    }

    /// Copy `from`'s draft into `into`, leaving how `into` is viewed alone.
    fn copyDraft(comptime Page: type, into: *Page, from: *const Page) void {
        inline for (@typeInfo(Page).@"struct".field_names) |field_name| {
            const view_only = comptime blk: {
                for (view_fields) |name| {
                    if (std.mem.eql(u8, name, field_name)) break :blk true;
                }
                break :blk false;
            };
            if (!view_only) @field(into.*, field_name) = @field(from.*, field_name);
        }
    }

    /// A page the person just applied holds what the file now says: its new
    /// baseline, so the next change on disk follows into it.
    fn rebaselineSaved(self: *SettingsSheet, outcome: Outcome) void {
        switch (outcome) {
            .window_saved => self.baselines.window = self.windowDraft(),
            .physics_saved => self.baselines.physics_page = self.physics_page,
            .audio_saved => self.baselines.audio_page = self.audio_page,
            .rendering_saved => self.baselines.rendering_page = self.rendering_page,
            .metadata_saved => self.baselines.metadata_page = self.metadata_page,
            .snap_saved => self.baselines.snap_page = self.snap_page,
            else => {},
        }
    }

    // ─── The draw ───────────────────────────────────────────────────────────

    /// One frame of the sheet, and what it asked for. Follows the project's
    /// settings first (`followProject`).
    pub fn draw(
        self: *SettingsSheet,
        session: *Session,
        allocator: Allocator,
        store: ?*settings.Store,
        scene: ds.GlassSceneHandle,
        sheet_rect: dvui.Rect,
        input: *InputSheet,
    ) Outcome {
        self.followProject(session, allocator);
        const outcome = self.drawSheet(session, allocator, store, scene, sheet_rect, input);
        // A typed Tripo key goes the moment its page is left or the sheet
        // closes: it is wiped, never kept for a later visit.
        if (self.page != .tripo or outcome == .close or outcome == .open_blender_card) self.tripo_page.forget();
        self.rebaselineSaved(outcome);
        return outcome;
    }

    fn drawSheet(
        self: *SettingsSheet,
        session: *Session,
        allocator: Allocator,
        store: ?*settings.Store,
        scene: ds.GlassSceneHandle,
        sheet_rect: dvui.Rect,
        input: *InputSheet,
    ) Outcome {
        const theme = ds.tokens.current;
        var sheet = ds.glass(@src())
            .rect(sheet_rect)
            .scene(scene)
            .tag(sheet_tag)
            .gap(0)
            .padding(layout.snap(theme.space_lg))
            .radius(theme.radius_lg)
            .draw();
        defer sheet.deinit();
        // A placed glass panel does not focus itself, so every key would go on
        // reaching whatever had the keyboard before the sheet opened.
        theme_dvui.focusGlassOnPress(sheet);
        // **Esc closes it**, as it closes every sheet — taken before any widget
        // draws, because a focused field would eat it. Not while Input is
        // listening for a key: Escape is how a rebind is cancelled.
        if (input.listening == null) {
            for (dvui.events()) |*event| {
                if (event.handled or event.evt != .key) continue;
                const key = event.evt.key;
                if (key.action != .down or key.code != .escape) continue;
                event.handled = true;
                return .close;
            }
        }

        var outcome: Outcome = .none;
        const previous_page = self.page;
        {
            // Exactly one control height, CAPPED: `min_size_content` alone is
            // a floor, so the title's line box pushes the row taller than the
            // close button in it and the button then sits half a pixel above
            // its centre line (`ui_lint.row_centre`).
            var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
            });
            defer header.deinit();
            self.capture_cancel_rect = header.data().rectScale().r;
            dvui.labelNoFmt(@src(), "Settings", .{}, .{
                .font = ds.fontMedium(theme.font_size_lg),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
            ds.spacer(@src());
            if (ds.iconButton(@src(), "close_settings", ds.icons.x).tag("settings.close").variant(.ghost).draw()) return .close;
        }

        {
            var navigation = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            defer navigation.deinit();
            var tabs = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal, .min_size_content = .{ .h = layout.snap(layout.control_height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(layout.control_height) } });
            defer tabs.deinit();
            const tabs_rect = tabs.data().rectScale().r;
            if (self.capture_cancel_rect) |*rect| rect.h = @max(rect.h, tabs_rect.y + tabs_rect.h - rect.y);
            if (ds.button(@src(), "General").tag("settings.general-tab").size(.sm).gravityY(0.5).variant(if (self.page == .general or self.page == .snap or self.page == .signing or self.page == .permissions or self.page == .tripo) .outlined else .ghost).draw()) self.page = .general;
            if (ds.button(@src(), "Game").tag("settings.window-tab").size(.sm).gravityY(0.5).variant(if (self.page == .window or self.page == .metadata) .outlined else .ghost).draw()) self.page = .window;
            if (ds.button(@src(), "Physics").tag("settings.physics-tab").size(.sm).gravityY(0.5).variant(if (self.page == .physics) .outlined else .ghost).draw()) self.page = .physics;
            if (ds.button(@src(), "Audio").tag("settings.audio-tab").size(.sm).gravityY(0.5).variant(if (self.page == .audio) .outlined else .ghost).draw()) self.page = .audio;
            if (ds.button(@src(), "Input").tag("settings.input-tab").size(.sm).gravityY(0.5).variant(if (self.page == .input) .outlined else .ghost).draw()) self.page = .input;
            if (ds.button(@src(), "Rendering").tag("settings.rendering-tab").size(.sm).gravityY(0.5).variant(if (self.page == .rendering) .outlined else .ghost).draw()) self.page = .rendering;
        }
        if (previous_page == .input and self.page != .input) input.listening = null;
        if (self.page == .metadata) return switch (self.metadata_page.draw(session, allocator, sheet_rect)) {
            .none => .none,
            .saved => .metadata_saved,
            .back => blk: {
                self.page = .window;
                break :blk .none;
            },
        };
        if (self.page == .snap) return switch (self.snap_page.draw(session, sheet_rect)) {
            .none => .none,
            .saved => .snap_saved,
            .back => blk: {
                self.page = .general;
                break :blk .none;
            },
        };
        if (self.page == .signing) return switch (self.signing_page.draw(session, allocator, sheet_rect)) {
            .none => .none,
            .saved => .signing_saved,
            .back => blk: {
                self.page = .general;
                break :blk .none;
            },
        };
        if (self.page == .permissions) return switch (self.permissions_page.draw(session, allocator, sheet_rect)) {
            .none => .none,
            // The person's own answers, outside the project: a notice for
            // the strip, never a checkpoint.
            .changed => |said| .{ .mixed = said },
            .back => blk: {
                self.page = .general;
                break :blk .none;
            },
        };
        if (self.page == .tripo) return switch (self.tripo_page.draw(session, allocator, sheet_rect)) {
            .none => .none,
            // The person's own key, outside every project: a notice for the
            // strip, never a checkpoint.
            .changed => |said| .{ .mixed = said },
            .back => blk: {
                self.page = .general;
                break :blk .none;
            },
        };
        if (self.page == .rendering) return if (self.rendering_page.draw(session, allocator, sheet_rect)) .rendering_saved else .none;
        if (self.page == .input) return switch (input.drawContents(session, allocator, false, null)) {
            .none, .close => .none,
            .rebound => |edit_caption| .{ .input_changed = edit_caption },
            .reset => .{ .input_changed = "Reset the input map to the defaults" },
        };
        if (self.page == .window) return self.drawWindow(session, sheet_rect);
        if (self.page == .physics) return if (self.physics_page.draw(session, allocator, sheet_rect)) .physics_saved else .none;
        if (self.page == .audio) {
            if (!self.audio_page.draw(session, allocator, sheet_rect)) return .none;
            self.refresh(session, allocator);
            return .audio_saved;
        }

        var scroll = ds.scrollArea(@src()).expand(.both).draw();
        defer scroll.deinit();
        var list = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{
            .expand = .horizontal,
            .padding = ds.paddingEach(0, layout.snap(theme.space_sm), layout.snap(theme.space_sm), layout.snap(theme.space_sm)),
        });
        defer list.deinit();

        section(@src(), 0, "Appearance");
        {
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
            });
            defer line.deinit();
            // The live answer, so the box agrees with what is on screen even
            // when nothing persists it (`backdropCapture` is what every glass
            // panel asks).
            var reduced = if (store) |live| live.current.reduced_transparency else !theme_dvui.backdropCapture();
            // `ds.checkbox` has no `tag` door, so the tag goes on a wrapper of
            // exactly one control height — a test aims at the cell, which is
            // where a person clicks anyway.
            var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .gravity_y = 0.5,
                .tag = transparency_tag,
            });
            const toggled = ds.checkbox(@src(), &reduced)
                .size(.sm)
                .label("Reduced transparency")
                .draw();
            cell.deinit();
            if (toggled) {
                theme_dvui.applyPreference(reduced);
                if (store) |live| {
                    live.current.reduced_transparency = reduced;
                    live.save();
                }
                outcome = .preference;
            }
        }
        caption(@src(), 0, "Turns the frosted blur off. Same tint, same hairline.");
        // Reduced motion (docs/EDITOR.md → "Motion"): the same shape as the
        // transparency row above.
        {
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
            });
            defer line.deinit();
            var still = if (store) |live| live.current.reduced_motion else ds.motion.reduced();
            var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .gravity_y = 0.5,
                .tag = motion_tag,
            });
            const toggled = ds.checkbox(@src(), &still)
                .size(.sm)
                .label("Reduced motion")
                .draw();
            cell.deinit();
            if (toggled) {
                // At once, not at the next frame's `appearance.apply`: the
                // box itself is the first thing that should stop moving.
                ds.motion.setReduced(still);
                if (store) |live| {
                    live.current.reduced_motion = still;
                    live.save();
                }
                outcome = .preference;
            }
        }
        caption(@src(), 0, "Sheets, menus and pages appear at once, without easing in or out.");

        section(@src(), 3, "Snapping");
        {
            // Its own group: a summary and a button are not a property row, and
            // as a sibling of the bus rows the layout lint would ask the button
            // to share the sliders' value column (`ui_lint` → column).
            var group = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            defer group.deinit();
            // As tall as the button, which then needs no centring: a small
            // button centred in a taller row lands on a half physical pixel at
            // 175 % (`ui_lint` → snapped).
            // …and starting on a whole physical pixel: the section headings
            // above are font-tall (21.37 logical px), so at 175 % this row
            // would start 0.6 px into one and the button's edges would blur.
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal, .margin = .{ .y = gridPad(group) } });
            defer line.deinit();
            // The steps a Ctrl-drag uses RIGHT NOW: the live manifest, the
            // same value the gizmo reads every frame.
            var summary_buffer: [64]u8 = undefined;
            dvui.labelNoFmt(@src(), snap_page_mod.summary(&summary_buffer, editor_settings.snapOf(session.project.manifest().editor)), .{}, .{
                .font = ds.fontMono(theme.font_size_sm),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
            ds.spacer(@src());
            if (ds.button(@src(), "Snapping…").tag(snap_page_mod.open_tag).size(.sm).draw()) {
                self.snap_page.show(session, allocator);
                // Read from the file just now: that is its baseline.
                self.baselines.snap_page = self.snap_page;
                self.page = .snap;
            }
        }

        // **This computer's code signing** and **Blender**: not
        // the project's, so they sit with the editor's own preferences, on
        // ONE row — the sheet's height is fixed, and a section of their own
        // for Blender pushed every row under it out of reach (twelve
        // Settings tests, 2026-09-29). The signing page drafts and has the
        // Test; the Blender card lives in the chat, so its button only opens
        // it. ⚠ Nothing here reads the signing setup or runs `blender
        // --version`: the page and the card do when they open — a General
        // tab that did would touch the person's own file, or spawn a process,
        // in every editor test that opens /settings.
        section(@src(), 8, "Code signing and Blender");
        {
            var group = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            defer group.deinit();
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal, .margin = .{ .y = gridPad(group) } });
            defer line.deinit();
            // The two buttons first, packed from the right in a box of their
            // own (the keyboard still walks Code signing… then Set up
            // Blender…), and the words in what is left, wrapping: at 13 px the
            // sheet's narrowest width no longer held one line of words beside
            // both buttons, and dvui cut the last one to "Set up Bl…".
            {
                var buttons = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .gravity_x = 1, .gravity_y = 0.5 });
                defer buttons.deinit();
                if (ds.button(@src(), "Code signing…").tag(signing_page_mod.open_tag).size(.sm).draw()) {
                    self.signing_page.show(session, allocator);
                    self.page = .signing;
                }
                if (ds.button(@src(), "Set up Blender…").tag(blender_tag).size(.sm).draw()) outcome = .open_blender_card;
            }
            theme_dvui.words(@src(), "This computer's, for every project", .{
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
        }

        section(@src(), 1, "Preview mix");
        if (self.bus_count == 0) {
            caption(@src(), 1, "Sound did not start in this session; the log says why.");
        } else if (self.drawBuses(session, allocator)) |said| {
            outcome = .{ .mixed = said };
        }

        // **Accessibility and Privacy come last** (Phase 16): after the mix,
        // so a sheet that opens on General shows exactly what it always
        // showed, and the rows a person tunes once live at the end.
        section(@src(), 7, "Accessibility");
        if (self.drawAccessibility(store)) outcome = .preference;
        section(@src(), 4, "Privacy");
        if (self.drawPrivacy(store)) outcome = .preference;
        if (self.drawTrusted(allocator)) |said| outcome = .{ .mixed = said };
        // **Agent** comes after everything else, so no row above moves.
        section(@src(), 9, "Agent");
        if (self.drawAgent(store)) |said| outcome = .{ .mixed = said };
        if (drawSignInAgain()) outcome = .sign_in_again;
        // **Tripo**: the person's own account, this computer's like
        // Code signing — whose row is full — so a section of its own, last,
        // where no row above it moves.
        section(@src(), 10, "Tripo");
        self.drawTripo(session, allocator);
        // **Permissions**: a person asked for a page "to see all
        // settings and remove/add more permissions" — a section of its own
        // whose door opens it (seven tabs do not fit 480 px), last, so no row
        // above it moves; `/permissions` opens the page straight.
        section(@src(), 11, "Permissions");
        self.drawPermissions(session, allocator);
        // **Lanes**: the person's kept
        // lane copies, last, so no row above it moves.
        section(@src(), 12, "Lanes");
        if (self.lanes_section.draw(session, allocator)) |said| outcome = .{ .mixed = said };
        return outcome;
    }

    /// **The person's own Tripo account** (D44 → 1, docs/ASSETS.md →
    /// "Tripo"): linked or not — read when the sheet opened, never here — and
    /// the door to the page that links and forgets it. Nothing here reads or
    /// shows the key.
    fn drawTripo(self: *SettingsSheet, session: *Session, allocator: Allocator) void {
        const theme = ds.tokens.current;
        {
            // Its own group, like Always allowed's, starting on a whole
            // physical pixel under the font-tall heading (`gridPad`).
            var group = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            defer group.deinit();
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal, .margin = .{ .y = gridPad(group) } });
            defer line.deinit();
            dvui.labelNoFmt(@src(), tripo_page_mod.summary(&self.tripo_page), .{}, .{
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
            ds.spacer(@src());
            if (ds.button(@src(), "Tripo account…").tag(tripo_page_mod.open_tag).size(.sm).draw()) {
                self.tripo_page.open(session, allocator);
                self.page = .tripo;
            }
        }
        caption(@src(), 13, "Your own account, for models made from your pictures. The key stays on this computer, never in a project or with the agent.");
    }

    /// **When the agent's CLI compacts its conversation**:
    /// the person's, in `editor.json`, written at
    /// the click. The CLI follows at its next start, and the shell restarts an
    /// idle running one on its own conversation at once
    /// (`AgentSession.followAutoCompact`). Answers the strip's note when a
    /// choice changed.
    fn drawAgent(self: *SettingsSheet, store: ?*settings.Store) ?[]const u8 {
        const theme = ds.tokens.current;
        const current: *settings.Settings = if (store) |live| &live.current else &self.fallback;
        var picked: ?usize = null;
        {
            // Its own group, like Snapping's: a label and a row of choices are
            // not a property row (`ui_lint` → column), starting on a whole
            // physical pixel under the font-tall heading (`gridPad`).
            var group = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            defer group.deinit();
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal, .margin = .{ .y = gridPad(group) } });
            defer line.deinit();
            // The choices first, packed from the right in a box of their own,
            // and the words in what is left, wrapping — General's signing row's
            // rule: at 175 % the sheet's narrowest width held the words beside
            // only three of the four, and dvui cut "Auto" to its ellipsis.
            {
                var choices = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .gravity_x = 1, .gravity_y = 0.5 });
                defer choices.deinit();
                for (settings.agent_compact_choices, 0..) |choice, index| {
                    const chosen = std.meta.eql(current.agent_compact_tokens, choice);
                    if (ds.button(@src(), agent_compact_labels[index]).tag(agent_compact_tags[index]).idExtra(index).variant(if (chosen) .filled else .outlined).size(.sm).draw()) {
                        if (!chosen) picked = index;
                    }
                }
            }
            theme_dvui.words(@src(), "Compact the conversation at", .{
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
        }
        caption(@src(), 12, "Tokens. Earlier keeps each turn smaller and cheaper; Auto leaves it to the CLI.");
        const index = picked orelse return null;
        current.agent_compact_tokens = settings.agent_compact_choices[index];
        if (store) |live| live.save();
        return if (settings.agent_compact_choices[index] == null)
            self.note("The agent compacts when its CLI decides, from its next start", .{})
        else
            self.note("The agent compacts at {s} tokens, from its next start", .{agent_compact_labels[index]});
    }

    /// **Sign the agent in again, on purpose**:
    /// a person signed out, or on another account, finds it here
    /// without an error first. The click only asks; the chat runs the CLI's
    /// own sign-in (`ChatPane.signInAgain`).
    fn drawSignInAgain() bool {
        const theme = ds.tokens.current;
        // Its own group, like the compaction row's, starting on a whole
        // physical pixel under the row above (`gridPad`); the button packed
        // from the right and the words in what is left, wrapping.
        var group = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer group.deinit();
        var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal, .margin = .{ .y = gridPad(group) } });
        defer line.deinit();
        var pressed = false;
        {
            var buttons = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .gravity_x = 1, .gravity_y = 0.5 });
            defer buttons.deinit();
            pressed = ds.button(@src(), "Sign in again…").tag(sign_in_again_tag).size(.sm).draw();
        }
        theme_dvui.words(@src(), "Signed out, or on another account?", .{
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.primary) },
            .gravity_y = 0.5,
        });
        return pressed;
    }

    /// **Permissions** (docs/PRIVACY.md → "What you always allow"):
    /// how many tools the person always allows and denies here, or that every
    /// prompt is skipped, and the door to the page that lists them with Remove
    /// and Add. The answers are the person's, kept outside every project.
    fn drawPermissions(self: *SettingsSheet, session: *Session, allocator: Allocator) void {
        const theme = ds.tokens.current;
        {
            // Its own group, like Snapping's: a summary and a button are not a
            // property row (`ui_lint` → column), starting on a whole physical
            // pixel under the font-tall heading (`gridPad`).
            var group = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            defer group.deinit();
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal, .margin = .{ .y = gridPad(group) } });
            defer line.deinit();
            var summary_buffer: [48]u8 = undefined;
            dvui.labelNoFmt(@src(), permissions_page_mod.summary(&summary_buffer, &self.permissions_page), .{}, .{
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = if (self.permissions_page.skipping()) theme.destructive else theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
            ds.spacer(@src());
            if (ds.button(@src(), "Permissions…").tag(permissions_page_mod.open_tag).size(.sm).draw()) {
                self.openPermissions(session, allocator);
            }
        }
        caption(@src(), 11, "What the agent runs here without asking, what it may never run, and the switch that skips every prompt.");
    }

    /// One slider per bus. Answers the strip's caption when a slider moved.
    fn drawBuses(self: *SettingsSheet, session: *Session, allocator: Allocator) ?[]const u8 {
        const theme = ds.tokens.current;
        var said: ?[]const u8 = null;
        // Live meters: a sounding strip keeps the frame coming.
        if (self.refreshLevels(session, allocator)) dvui.refresh(null, @src(), null);
        for (self.buses[0..self.bus_count], 0..) |*bus, index| {
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .id_extra = index,
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
            });
            defer line.deinit();
            dvui.labelNoFmt(@src(), bus.name(), .{}, .{
                .id_extra = index,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .min_size_content = .{ .w = name_column, .h = 0 },
                .max_size_content = .{ .w = name_column, .h = dvui.max_float_safe },
                .gravity_y = 0.5,
            });
            var fraction = fractionFromVolume(bus.volume);
            var track = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .id_extra = index,
                .expand = .horizontal,
                .gravity_y = 0.5,
                .tag = if (index == 0) first_bus_tag else null,
            });
            const moved = ds.slider(@src(), &fraction).size(.sm).idExtra(index).expand(.horizontal).draw();
            track.deinit();
            var value_buffer: [16]u8 = undefined;
            dvui.labelNoFmt(
                @src(),
                std.fmt.bufPrint(&value_buffer, "{d:.2}", .{bus.volume}) catch "",
                .{},
                .{
                    .id_extra = index,
                    .font = ds.fontMono(theme.font_size_sm),
                    .color_text = .{ .color = theme_dvui.onGlass(.weak) },
                    .min_size_content = .{ .w = value_column, .h = 0 },
                    .max_size_content = .{ .w = value_column, .h = dvui.max_float_safe },
                    .gravity_y = 0.5,
                },
            );
            meter(index, bus.rms);
            if (!moved) continue;
            const volume = volumeFromFraction(fraction);
            session.ops().setBusVolume(.{ .bus = bus.name(), .volume = volume }) catch |err| {
                log.err("/settings: {s}: {s}", .{ bus.name(), @errorName(err) });
                continue;
            };
            // Read the mixer back rather than believing the slider: `master`
            // and a bus are two different numbers, and only the engine knows
            // what it clamped.
            said = self.note("{s} at {d:.2}", .{ bus.name(), volume });
            self.refresh(session, allocator);
        }
        caption(@src(), 2, "The mix for this session. `project.json` says where each bus starts.");
        return said;
    }

    /// **The interface size and the high-contrast theme** (Phase 16).
    /// Both are the editor's own and go to
    /// `editor.json`; neither is applied here — the frame loop applies what
    /// the store says BETWEEN frames (`appearance.apply`), because a scale or
    /// a palette changed half-way through a frame paints half the panes in
    /// each. Answers true when a preference changed.
    fn drawAccessibility(self: *SettingsSheet, store: ?*settings.Store) bool {
        const theme = ds.tokens.current;
        const current: *settings.Settings = if (store) |live| &live.current else &self.fallback;
        var changed = false;
        // Its own group, like Snapping's: two buttons round a readout are not
        // a property row, and as siblings of the bus rows the layout lint
        // would hold the `−` to the sliders' value column (`ui_lint` → column).
        var group = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer group.deinit();
        {
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
            });
            defer line.deinit();
            dvui.labelNoFmt(@src(), "Interface size", .{}, .{
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
            ds.spacer(@src());
            const percent = appearance.clampPercent(current.ui_scale_percent);
            if (ds.iconButton(@src(), "ui_smaller", ds.icons.minus).tag(ui_smaller_tag).variant(.ghost).size(.sm).disabled(percent <= appearance.min_ui_scale_percent).draw()) {
                current.ui_scale_percent = appearance.step(percent, .smaller);
                changed = true;
            }
            var readout_buffer: [8]u8 = undefined;
            dvui.labelNoFmt(@src(), std.fmt.bufPrint(&readout_buffer, "{d} %", .{appearance.clampPercent(current.ui_scale_percent)}) catch "", .{ .align_x = 0.5 }, .{
                .tag = ui_scale_readout_tag,
                .font = ds.fontMono(theme.font_size_sm),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .min_size_content = .{ .w = readout_column, .h = 0 },
                .max_size_content = .{ .w = readout_column, .h = dvui.max_float_safe },
                // No `gravity_x`: a child of a horizontal row with a gravity
                // strictly between 0 and 1 is placed like an overlay, in the
                // middle of the row, not between the two buttons.
                .gravity_y = 0.5,
            });
            if (ds.iconButton(@src(), "ui_larger", ds.icons.plus).tag(ui_larger_tag).variant(.ghost).size(.sm).disabled(percent >= appearance.max_ui_scale_percent).draw()) {
                current.ui_scale_percent = appearance.step(percent, .larger);
                changed = true;
            }
        }
        {
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
            });
            defer line.deinit();
            var high_contrast = current.theme == .high_contrast;
            var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .gravity_y = 0.5,
                .tag = high_contrast_tag,
            });
            const toggled = ds.checkbox(@src(), &high_contrast)
                .size(.sm)
                .label("High contrast")
                .draw();
            cell.deinit();
            if (toggled) {
                current.theme = if (high_contrast) .high_contrast else .standard;
                changed = true;
            }
        }
        caption(@src(), 5, "Bigger type and controls, or every label and focus ring at WCAG AA.");
        if (changed) if (store) |live| live.save();
        return changed;
    }

    /// **Opt-in crash reports** (docs/PRIVACY.md): off unless turned on here.
    /// When on, a crash writes one file on this computer — the message, the
    /// stack, the engine version and the OS, nothing from the project — and
    /// nothing is ever sent. The switch goes to `editor.json`; the frame loop
    /// hands it to `crash_report.setEnabled` every frame.
    fn drawPrivacy(self: *SettingsSheet, store: ?*settings.Store) bool {
        const theme = ds.tokens.current;
        const current: *settings.Settings = if (store) |live| &live.current else &self.fallback;
        var enabled = current.crash_reports;
        // ⚠ In a ROW, like every other checkbox here: a cell with
        // `gravity_y = 0.5` placed straight in the vertical list is laid out
        // like an overlay, not packed, and this one first landed on top of
        // the bus sliders (`appearance_tests.zig`).
        var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = layout.control_height },
        });
        var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .min_size_content = .{ .w = 0, .h = layout.control_height },
            .gravity_y = 0.5,
            .tag = crash_reports_tag,
        });
        const toggled = ds.checkbox(@src(), &enabled)
            .size(.sm)
            .label("Write a crash report if the editor crashes")
            .draw();
        cell.deinit();
        line.deinit();
        caption(@src(), 6, "Stays on this computer. No project paths or content; nothing is uploaded.");
        var changed = false;
        if (toggled) {
            current.crash_reports = enabled;
            changed = true;
        }
        // **A newer zigame** (`update_notice.zig`): the daily check's switch,
        // Check for updates and Release notes — the person's, in `editor.json`.
        if (update_notice.drawSettings(&current.update_check)) changed = true;
        if (changed) if (store) |live| live.save();
        return changed;
    }

    /// A trusted row's words: the folder's name, then the folder it is in,
    /// so a long path cut at the row's end keeps the name
    /// (`D:\games\Fox Game` reads "Fox Game · D:\games").
    fn trustedRowText(buffer: []u8, path: []const u8) []const u8 {
        const trimmed = std.mem.trimEnd(u8, path, "/\\");
        const cut = std.mem.lastIndexOfAny(u8, trimmed, "/\\") orelse return path;
        const name = trimmed[cut + 1 ..];
        if (name.len == 0) return path;
        const parent = if (cut == 0) trimmed[0..1] else trimmed[0..cut];
        return std.fmt.bufPrint(buffer, "{s} · {s}", .{ name, parent }) catch path;
    }

    /// **Trusted projects** (docs/PRIVACY.md → "Trusting a project"): every
    /// folder this person trusted on the trust card, with Remove — which
    /// makes the card ask again the next time that folder opens. Answers the
    /// strip's caption when a row was removed.
    fn drawTrusted(self: *SettingsSheet, allocator: Allocator) ?[]const u8 {
        const theme = ds.tokens.current;
        var said: ?[]const u8 = null;
        dvui.labelNoFmt(@src(), "Trusted projects", .{}, .{
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.primary) },
        });
        const list = if (self.trusted) |*live| live else {
            caption(@src(), 7, "This computer keeps no list, so every project asks each time it opens.");
            return null;
        };
        if (list.items().len == 0) {
            caption(@src(), 8, "None yet. The chat asks the first time a folder opens, and a yes is kept here.");
            return null;
        }
        var removed: ?usize = null;
        for (list.items()[0..@min(list.items().len, max_trusted_rows)], 0..) |entry, index| {
            var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
                .id_extra = index,
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
            });
            defer line.deinit();
            // Remove first, at the row's end (a right-gravity child takes its
            // space from the right), so a long path elides into what is left
            // instead of pushing Remove off the row.
            if (ds.button(@src(), "Remove").size(.sm).idExtra(index).gravityX(1).tag(trusted_remove_tags[index]).draw()) removed = index;
            var text_buffer: [600]u8 = undefined;
            dvui.labelNoFmt(@src(), trustedRowText(&text_buffer, entry.path), .{ .ellipsize = true }, .{
                .id_extra = index,
                .expand = .horizontal,
                .font = ds.fontMono(theme.font_size_sm),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .gravity_y = 0.5,
            });
        }
        if (list.items().len > max_trusted_rows) {
            var more_buffer: [48]u8 = undefined;
            caption(@src(), 9, std.fmt.bufPrint(&more_buffer, "and {d} more", .{list.items().len - max_trusted_rows}) catch "and more");
        }
        caption(@src(), 10, "Remove one and the card asks again the next time it opens.");
        if (removed) |index| {
            const path = list.items()[index].path;
            const name = std.fs.path.basename(path);
            said = self.note("{s} is no longer trusted", .{name});
            _ = list.remove(path);
            if (self.trusted_file) |file| trusted_projects.saveFile(list, allocator, blocking_io.io(), file) catch |err| {
                log.warn("trusted list not written ({s})", .{@errorName(err)});
            };
        }
        return said;
    }

    fn drawWindow(self: *SettingsSheet, session: *Session, rect: dvui.Rect) Outcome {
        const theme = ds.tokens.current;
        {
            const height = layout.snapDown(@max(40, rect.h - 2 * layout.snap(theme.space_lg) - 2 * layout.snap(layout.control_height) - layout.snap(68)));
            var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .min_size_content = .{ .h = height }, .max_size_content = .{ .w = dvui.max_float_safe, .h = height } });
            defer viewport.deinit();
            var scroll = ds.scrollArea(@src()).expand(.both).draw();
            defer scroll.deinit();
            windowField(@src(), "Title", "settings.window.title", &self.window_title, session.project.manifest().name);
            self.windowSize();
            {
                var flags = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
                defer flags.deinit();
                var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_lg) }, .{ .expand = .horizontal, .min_size_content = .{ .h = layout.snap(40) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(40) } });
                defer row.deinit();
                windowCheckbox(@src(), "Fullscreen", "settings.window.fullscreen", &self.window_fullscreen);
                windowCheckbox(@src(), "VSync", "settings.window.vsync", &self.window_vsync);
            }
        }
        {
            var status = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal, .min_size_content = .{ .h = layout.snap(layout.control_height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(layout.control_height) } });
            defer status.deinit();
            dvui.labelNoFmt(@src(), if (self.window_problem.len > 0) self.window_problem else "Applies on the next game run.", .{}, .{
                .tag = if (self.window_problem.len > 0) "settings.window.problem" else null,
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = if (self.window_problem.len > 0) theme.destructive else theme_dvui.onGlass(.weak) },
                .gravity_y = 0.5,
            });
        }
        var footer = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer footer.deinit();
        var buttons = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal, .min_size_content = .{ .h = layout.snap(layout.control_height) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(layout.control_height) } });
        defer buttons.deinit();
        if (ds.button(@src(), "Apply window settings").tag("settings.window.apply").variant(.filled).size(.sm).draw() and self.applyWindow(session)) return .window_saved;
        ds.spacer(@src());
        if (ds.button(@src(), "Project details…").tag("settings.metadata.open").size(.sm).draw()) self.page = .metadata;
        return .none;
    }

    fn windowSize(self: *SettingsSheet) void {
        const theme = ds.tokens.current;
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal, .min_size_content = .{ .h = layout.snap(40) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(40) } });
        defer row.deinit();
        windowLabel("Size");
        var values = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal });
        defer values.deinit();
        {
            // Split an odd physical width at a pixel boundary; two expanding
            // fields otherwise divide the last pixel and blur both borders.
            const width = @max(layout.snap(48), layout.snapDown((values.data().contentRect().w - layout.snap(16) - 2 * layout.snap(theme.space_sm)) / 2));
            var first = dvui.box(@src(), .{ .dir = .horizontal }, .{ .min_size_content = .{ .w = width, .h = layout.snap(40) }, .max_size_content = .{ .w = width, .h = layout.snap(40) } });
            defer first.deinit();
            windowValue(@src(), "settings.window.width", &self.window_width, "Width");
        }
        dvui.labelNoFmt(@src(), "×", .{}, .{ .min_size_content = .{ .w = layout.snap(16) }, .max_size_content = .{ .w = layout.snap(16), .h = dvui.max_float_safe }, .gravity_y = 0.5, .font = ds.font(theme.font_size_md), .color_text = .{ .color = theme_dvui.onGlass(.weak) } });
        windowValue(@src(), "settings.window.height", &self.window_height, "Height");
    }
};

fn windowField(src: std.builtin.SourceLocation, label: []const u8, tag: []const u8, buffer: []u8, placeholder: []const u8) void {
    const theme = ds.tokens.current;
    var row = dvui.box(src, .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{ .expand = .horizontal, .min_size_content = .{ .h = layout.snap(40) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(40) } });
    defer row.deinit();
    windowLabel(label);
    windowValue(@src(), tag, buffer, placeholder);
}

fn windowLabel(label: []const u8) void {
    const theme = ds.tokens.current;
    dvui.labelNoFmt(@src(), label, .{}, .{ .min_size_content = .{ .w = layout.snap(64) }, .max_size_content = .{ .w = layout.snap(64), .h = dvui.max_float_safe }, .gravity_y = 0.5, .font = ds.font(theme.font_size_md), .color_text = .{ .color = theme_dvui.onGlass(.primary) } });
}

fn windowValue(src: std.builtin.SourceLocation, tag: []const u8, buffer: []u8, placeholder: []const u8) void {
    var cell = dvui.box(src, .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 0.5, .min_size_content = .{ .h = layout.snap(40) }, .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(40) }, .tag = tag });
    defer cell.deinit();
    _ = @import("inspect_drawer.zig").textFieldEx(@src(), 0, buffer, .{ .fill_cell = true, .placeholder = placeholder });
}

fn windowCheckbox(src: std.builtin.SourceLocation, label: []const u8, tag: []const u8, value: *bool) void {
    var cell = dvui.box(src, .{ .dir = .horizontal }, .{ .gravity_y = 0.5, .min_size_content = .{ .h = layout.snap(layout.control_height) }, .tag = tag });
    defer cell.deinit();
    _ = ds.checkbox(@src(), value).size(.sm).label(label).draw();
}

/// **The top margin that puts `box`'s first child on a whole physical pixel.**
/// dvui places a box when it is created, so its physical top is known here,
/// this frame; a row under a font-tall heading otherwise inherits the heading's
/// fraction (`layout.snappedRow` fixes where the NEXT row starts, not where
/// this one does).
fn gridPad(box: *dvui.BoxWidget) f32 {
    const scale = dvui.windowNaturalScale();
    if (!(scale > 0)) return 0;
    const top = box.data().contentRectScale().r.y;
    const up = @ceil(top - 0.01) - top;
    return if (up > 0.01) up / scale else 0;
}

/// A section heading, in the accent — the same shape the shortcut sheet's
/// groups use.
fn section(src: std.builtin.SourceLocation, index: usize, title: []const u8) void {
    const theme = ds.tokens.current;
    dvui.labelNoFmt(src, title, .{}, .{
        .id_extra = index,
        .font = ds.fontMedium(theme.font_size_md),
        .color_text = .{ .color = theme.accent },
        .padding = ds.paddingXY(0, layout.snap(theme.space_2xs)),
    });
}

/// Words of explanation under a control, wrapped at the sheet's width
/// (`theme_dvui.words`): at 13 px "Stays on this computer…" and "Tools the
/// agent runs here…" were cut with "…" at 175 %.
fn caption(src: std.builtin.SourceLocation, index: usize, text: []const u8) void {
    const theme = ds.tokens.current;
    theme_dvui.words(src, text, .{
        .id_extra = index,
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.weak) },
    });
}

/// The bus-name column and the readout, both fixed so the sliders share one
/// left and one right edge down the list.
const name_column: f32 = 84;
const value_column: f32 = 40;
/// The interface size's readout: room for "200 %" in the small mono face.
const readout_column: f32 = 48;

/// The meter at the end of each strip: its width and its bar's height.
pub const meter_width: f32 = 48;
const meter_height: f32 = 6;

/// **One strip's meter**: a track the width of `meter_width` and a fill as far
/// as the level's decibels reach on it (`meterFraction`). The fill is PAINTED
/// inside the track rather than being a box of its own — a filled box's lone
/// child is expected in its middle (`ui_lint.centred`), and a meter's fill is
/// deliberately at its left — and its right edge is rounded down onto the
/// physical grid, so the bar never blurs at 175 %. The fill carries its tag by
/// hand (`meter_tags`); a silent strip draws the empty track only.
fn meter(index: usize, rms: f32) void {
    const theme = ds.tokens.current;
    const width = layout.snap(meter_width);
    const height = layout.snap(meter_height);
    var track = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = index,
        .min_size_content = .{ .w = width, .h = height },
        .max_size_content = .{ .w = width, .h = height },
        .gravity_y = 0.5,
        .background = true,
        .color_fill = .{ .color = theme.surface_2 },
        .corners = dvui.CornerRect.round(layout.snap(2)),
    });
    defer track.deinit();
    const fraction = meterFraction(rms);
    if (!(fraction > 0)) return;
    const area = track.data().contentRectScale().r;
    const filled = @floor(area.w * fraction);
    if (!(filled > 0)) return;
    const bar: dvui.Rect.Physical = .{ .x = area.x, .y = area.y, .w = filled, .h = area.h };
    bar.fill(dvui.CornerRect.Physical.round(@round(2 * dvui.windowNaturalScale())), .{ .color = .{ .color = theme.accent } });
    if (index < meter_tags.len) dvui.tag(meter_tags[index], .{ .id = track.data().id, .rect = bar, .visible = true });
}

test {
    _ = @import("settings_buses_tests.zig");
    _ = @import("settings_meters_tests.zig");
    _ = @import("settings_trusted_tests.zig");
    // General → Agent: when the agent's CLI compacts.
    _ = @import("settings_compact_tests.zig");
    // The sheets follow project.json while open (hot reload, ops, undo).
    _ = @import("settings_follow_tests.zig");
    // Scrolling a page: the wheel stays the sheet's, and a frame allocates nothing.
    _ = @import("settings_scroll_tests.zig");
    // Every sheet sits on a frosted scrim that fades with it.
    _ = @import("settings_scrim_tests.zig");
    _ = @import("snap_settings_page.zig");
    _ = @import("signing_settings_page.zig");
    _ = @import("permissions_settings_page.zig");
    _ = @import("tripo_settings_page.zig");
    _ = @import("lanes_settings_page.zig");
}
