//! **Settings** (docs/EDITOR.md → "Settings"): the editor's own preferences
//! and the project's, on one sheet. The gear in the title bar, `Ctrl+,` and
//! `/settings` open it.
//!
//! This file is the sheet: its side list and search (`settings_nav.zig`), the
//! page that is up, and the drafts that follow the project. What a page holds
//! is in the page's own file, its settings' words in `settings_catalog.zig`,
//! and the one shape its rows have in `settings_rows.zig`.
//!
//! - **This computer**: the person's, kept in `editor.json` or beside it. A
//!   change counts at once.
//! - **This project**: `project.json`'s. A page drafts it and Apply writes it
//!   through the op the CLI and the agent use; a page with something not
//!   applied has a dot in the list, and its draft stays while others are read.
//!
//! On the welcome screen no project is open: `Host.session` is null, and the
//! sheet has the pages that need none (`Page.needsProject`).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const motion = @import("motion.zig");
const settings = @import("settings.zig");
const update_notice = @import("update_notice.zig");
const catalog = @import("settings_catalog.zig");
const rows = @import("settings_rows.zig");
const settings_nav = @import("settings_nav.zig");
const settings_mix = @import("settings_mix.zig");
const Session = @import("../ops/ops.zig").Session;
const InputSheet = @import("input_sheet.zig").InputSheet;
const appearance_page_mod = @import("appearance_settings_page.zig");
const agent_page_mod = @import("agent_settings_page.zig");
const privacy_page_mod = @import("privacy_settings_page.zig");
const art_page_mod = @import("art_settings_page.zig");
const window_page_mod = @import("window_settings_page.zig");
const snap_page_mod = @import("snap_settings_page.zig");
const kept_group = @import("kept_settings_group.zig");

const Allocator = std.mem.Allocator;

pub const Page = catalog.Page;

/// The tag the sheet's panel carries.
pub const sheet_tag = "settings-sheet";
/// The page's content, right of the side list.
pub const content_tag = "settings.content";
pub const close_tag = "settings.close";

// The controls' tags, by the page that draws them.
pub const first_bus_tag = settings_mix.first_bus_tag;
pub const meter_tags = settings_mix.meter_tags;
pub const meter_width = settings_mix.meter_width;
pub const transparency_tag = appearance_page_mod.transparency_tag;
pub const motion_tag = appearance_page_mod.motion_tag;
pub const ui_smaller_tag = appearance_page_mod.ui_smaller_tag;
pub const ui_larger_tag = appearance_page_mod.ui_larger_tag;
pub const ui_scale_readout_tag = appearance_page_mod.ui_scale_readout_tag;
pub const high_contrast_tag = appearance_page_mod.high_contrast_tag;
pub const crash_reports_tag = privacy_page_mod.crash_reports_tag;
pub const max_trusted_rows = privacy_page_mod.max_trusted_rows;
pub const trusted_remove_tags = privacy_page_mod.trusted_remove_tags;
pub const agent_compact_tags = agent_page_mod.agent_compact_tags;
pub const sign_in_again_tag = agent_page_mod.sign_in_again_tag;
pub const Provider = agent_page_mod.Provider;
pub const blender_tag = art_page_mod.blender_tag;

pub const Bus = settings_mix.Bus;
pub const max_volume = settings_mix.max_volume;
pub const volumeFromFraction = settings_mix.volumeFromFraction;
pub const fractionFromVolume = settings_mix.fractionFromVolume;
pub const meterFraction = settings_mix.meterFraction;

/// Sheet size, logical pixels; a smaller window gets a smaller one.
pub const sheet_width: f32 = 800;
pub const sheet_height: f32 = 640;
/// A sheet narrower than this has the list as icons alone.
const rail_below: f32 = 620;
/// A sheet with less room than this inside has the words about a page at the top
/// of what scrolls: over it they would leave the page a line or two.
const words_scroll_below: f32 = 240;

/// What the sheet asked the pane to do.
pub const Outcome = union(enum) {
    none,
    close,
    /// One preference changed, and the store was saved.
    preference,
    /// Something outside the project changed; the caption is for the strip.
    mixed: []const u8,
    /// Project window settings were saved for the next run.
    window_saved,
    physics_saved,
    audio_saved,
    network_saved,
    rendering_saved,
    performance_saved,
    /// Performance → "Why is it slow?": the panel `F3` opens says it, over the
    /// picture this sheet covers.
    why_slow,
    metadata_saved,
    /// Something the game keeps from an older zigame was turned on or off
    /// (`behaviour_ops.turn`), in the words its checkpoint takes.
    behaviour_turned: []const u8,
    /// New gizmo steps were applied (`set_snap_settings`).
    snap_saved,
    /// This computer's signing setup was saved (`set_signing`): the person's
    /// own file, never the project, so it is a notice and no checkpoint.
    signing_saved,
    input_changed: []const u8,
    /// Art tools → "Set up Blender…": the card lives in the CHAT, so the
    /// request crosses to it through the shell.
    open_blender_card,
    /// Agent → "Sign in again…": the sign-in is the CHAT's
    /// (`ChatPane.signInAgain`, its console card and the setup card's Check
    /// again), so the request crosses to it through the shell.
    sign_in_again,
    /// Agent → "Set up" beside one that isn't there or doesn't work: the
    /// setup card is the CHAT's too (`ChatPane.setUpAgent`).
    set_up_agent: Provider,
};

/// Where the sheet is drawn, and what it changes.
pub const Host = struct {
    /// Null on the welcome screen: no project is open.
    session: ?*Session,
    allocator: Allocator,
    /// The person's `editor.json`; null in a test fixture, whose controls move
    /// a copy nothing saves.
    store: ?*settings.Store,
    scene: ds.GlassSceneHandle,
    rect: dvui.Rect,
    /// The binding editor of the Input page.
    input: ?*InputSheet = null,
};

pub const SettingsSheet = struct {
    open: bool = false,
    page: Page = .appearance,
    nav: settings_nav.Nav = .{},
    /// Where a press cancels a binding that is being captured: the side list
    /// and the header (`InputSheet.prepareInput`).
    navigation_rects: [2]?dvui.Rect.Physical = @splat(null),

    appearance_page: appearance_page_mod.Page = .{},
    agent_page: agent_page_mod.Page = .{},
    /// The crash report, and this user's trusted projects: read when the sheet
    /// opens.
    privacy_page: privacy_page_mod.Page = .{},
    updates_scroll: dvui.ScrollInfo = .{},
    /// What the person always allows and denies here, and the switch that skips
    /// every prompt. Read when the sheet or the page opens and after every
    /// change.
    permissions_page: @import("permissions_settings_page.zig").Page = .{},
    /// How many lane copies are kept and whether they are uploaded
    /// (`lane_keep`); read when the sheet opens and after every change.
    lanes_section: @import("lanes_settings_page.zig").Section = .{},
    /// The person's own Tripo key, on the Art tools page: set or not, linked
    /// and forgotten. Read when the sheet or the page opens.
    tripo_page: @import("tripo_settings_page.zig").Page = .{},
    /// This computer's signing setup and its Test, drafted. ⚠ Read when its
    /// page opens and never before: it is the machine's own file.
    signing_page: @import("signing_settings_page.zig").Page = .{},

    window_page: window_page_mod.Page = .{},
    physics_page: @import("physics_settings_page.zig").Page = .{},
    audio_page: @import("audio_settings_page.zig").Page = .{},
    network_page: @import("network_settings_page.zig").Page = .{},
    /// The session's mix, over the starting volumes on the Audio page.
    mix: settings_mix.Mix = .{},
    rendering_page: @import("rendering_settings_page.zig").Page = .{},
    performance_page: @import("performance_settings_page.zig").Page = .{},
    metadata_page: @import("metadata_settings_page.zig").Page = .{},
    snap_page: snap_page_mod.Page = .{},
    /// What the game keeps from an older zigame, on the Project details page.
    kept: kept_group.Group = .{},

    /// Where the preferences keep their answers when the sheet was drawn
    /// without the editor's settings store (a test fixture): the controls
    /// still move, nothing is saved and nothing applies them.
    fallback: settings.Settings = .{},
    /// A caption for the strip, written by the last change.
    caption: [200]u8 = @splat(0),
    /// The project's settings revision the drafts were last read at
    /// (`Session.settingsRevision`); `followProject` re-reads when it moves.
    seen_revision: u32 = 0,
    /// Each draft as it was last read from the file: a draft still equal to
    /// its baseline holds no unsaved edit, so a change on disk may replace it.
    baselines: Baselines = .{},
    /// Each as its page was read last, by which a row knows that nobody typed in it. It is
    /// behind the baseline while something typed keeps the page from following the file.
    read: Baselines = .{},

    /// See `SettingsSheet.baselines`.
    pub const Baselines = struct {
        window_page: window_page_mod.Page = .{},
        physics_page: @import("physics_settings_page.zig").Page = .{},
        audio_page: @import("audio_settings_page.zig").Page = .{},
        network_page: @import("network_settings_page.zig").Page = .{},
        rendering_page: @import("rendering_settings_page.zig").Page = .{},
        performance_page: @import("performance_settings_page.zig").Page = .{},
        metadata_page: @import("metadata_settings_page.zig").Page = .{},
        snap_page: snap_page_mod.Page = .{},
    };

    /// The pages that draft the project's settings: each is read with `show`
    /// and has a baseline of the same name.
    const Drafted = struct { field: []const u8, page: Page };
    const drafted = [_]Drafted{
        .{ .field = "window_page", .page = .window },
        .{ .field = "physics_page", .page = .physics },
        .{ .field = "audio_page", .page = .audio },
        .{ .field = "network_page", .page = .network },
        .{ .field = "rendering_page", .page = .rendering },
        .{ .field = "performance_page", .page = .performance },
        .{ .field = "metadata_page", .page = .metadata },
        .{ .field = "snap_page", .page = .snap },
    };

    /// **Open the sheet** on the page it was left on, and read what it shows.
    /// `session` is null on the welcome screen.
    pub fn show(self: *SettingsSheet, session: ?*Session, allocator: Allocator) void {
        self.open = true;
        _ = self.nav.clear();
        rows.forget();
        self.privacy_page.show(allocator);
        if (self.page == .agent) self.agent_page.accounts.show(allocator);
        const live = session orelse {
            if (self.page.needsProject()) self.page = .appearance;
            return;
        };
        self.mix.refresh(live, allocator);
        inline for (drafted) |draft| @field(self, draft.field).show(live, allocator);
        self.kept.show(live);
        self.permissions_page.open(live, allocator);
        self.tripo_page.open(live, allocator);
        self.lanes_section.show(live, allocator);
        if (self.page == .signing) self.enter(live, allocator);
        self.rebaseline(live);
    }

    /// **Open straight on one page**, after `show`: a deep link
    /// (`/permissions`, `/bypass_permissions on`), a search's answer, the list.
    pub fn go(self: *SettingsSheet, page: Page, session: ?*Session, allocator: Allocator) void {
        if (session == null and page.needsProject()) return;
        _ = self.nav.clear();
        rows.forget();
        self.page = page;
        if (page == .agent) self.agent_page.accounts.show(allocator);
        if (session) |live| self.enter(live, allocator);
    }

    /// What a page reads when it is opened, not with the sheet.
    fn enter(self: *SettingsSheet, session: *Session, allocator: Allocator) void {
        switch (self.page) {
            .signing => if (!self.signing_page.dirty()) self.signing_page.show(session, allocator),
            .permissions => self.permissions_page.open(session, allocator),
            .art_tools => self.tripo_page.open(session, allocator),
            .audio => self.mix.refresh(session, allocator),
            .physics => {
                self.physics_page.collision_open = false;
                self.physics_page.search = .{ .opening = false };
            },
            else => {},
        }
    }

    /// The sheet goes off the screen, however: an account's form and a sign-in that runs
    /// there go with it, and nobody waits for one that nobody sees.
    pub fn closed(self: *SettingsSheet) void {
        self.agent_page.accounts.forget();
    }

    /// Release what `show` read (the trusted list, the always-allowed rows).
    pub fn deinit(self: *SettingsSheet, allocator: Allocator) void {
        self.privacy_page.deinit(allocator);
        self.permissions_page.deinit();
        self.tripo_page.deinit();
        self.agent_page.accounts.deinit();
    }

    pub fn slice(self: *const SettingsSheet) []const Bus {
        return self.mix.slice();
    }

    /// A bus by name, or null — what a test asks after a drag.
    pub fn find(self: *const SettingsSheet, name: []const u8) ?*const Bus {
        return self.mix.find(name);
    }

    fn note(self: *SettingsSheet, comptime format: []const u8, args: anytype) []const u8 {
        return std.fmt.bufPrint(&self.caption, format, args) catch "Settings changed";
    }

    // ─── Following project.json while open ──────────────────────────────────

    /// Remember every draft as the file holds it now, and the revision it
    /// was read at: an untouched draft is one still equal to its baseline.
    fn rebaseline(self: *SettingsSheet, session: *Session) void {
        self.seen_revision = session.settingsRevision();
        inline for (drafted) |draft| {
            @field(self.baselines, draft.field) = @field(self, draft.field);
            @field(self.read, draft.field) = @field(self, draft.field);
        }
    }

    /// **The sheet never keeps a stale value**:
    /// when the project's settings moved since the drafts were read — a hand
    /// edit of `project.json` reloaded from disk, the agent's `set_*` op, an
    /// undo — every draft the person has NOT edited is read again, and the
    /// mix with it. A draft with an unsaved edit stays theirs: Apply writes
    /// what they changed, and nothing else (`settings_patch.zig`).
    fn followProject(self: *SettingsSheet, session: *Session, allocator: Allocator) void {
        if (session.settingsRevision() == self.seen_revision) return;
        self.seen_revision = session.settingsRevision();
        inline for (drafted) |draft| {
            const page = &@field(self, draft.field);
            const baseline = &@field(self.baselines, draft.field);
            const Draft = @TypeOf(page.*);
            // Read into a copy: `show` also resets how the page is viewed (its
            // scroll), and a page that follows the file stays where it was.
            var fresh = page.*;
            fresh.show(session, allocator);
            // One that could not be read holds nothing of anybody's.
            const read = &@field(self.read, draft.field);
            if (!wasRead(Draft, page) or nothingLeft(page, read, baseline, &fresh)) {
                copyDraft(Draft, page, &fresh);
                read.* = fresh;
            }
            baseline.* = fresh;
        }
        // The buses (names and starting gains) are the mixer's, rebuilt when
        // the file's `audio` changed.
        self.mix.refresh(session, allocator);
    }

    /// The fields that only say how a page is VIEWED — its scroll, whether a
    /// section is open, a search, a button for a value the file had — and are no part of
    /// its draft.
    const view_fields = [_][]const u8{ "scroll", "scroll_to_end", "collision_open", "more_open", "own_values", "search", "left" };
    /// What reading or writing the file came to. No draft differs in it, and a
    /// page that is read again has it anew.
    const said_fields = [_][]const u8{ "problem", "problem_buffer", "problem_at", "read_ok" };
    /// What a page was read with, by which it knows what was changed on it
    /// (`settings_patch.zig`): no part of what it says.
    const read_fields = [_][]const u8{ "was", "original", "original_gains", "original_count", "saved", "saved_effects" };

    fn isOneOf(comptime names: []const []const u8, comptime field_name: []const u8) bool {
        for (names) |name| {
            if (std.mem.eql(u8, name, field_name)) return true;
        }
        return false;
    }

    /// Whether the file could be read when `page` was, or its rows were.
    fn wasRead(comptime Draft: type, page: *const Draft) bool {
        if (@hasField(Draft, "read_ok")) return page.read_ok;
        return if (@hasField(Draft, "keys")) page.keys.read_ok else true;
    }

    /// Whether two copies of a settings page hold the same draft: every field
    /// but the `view_fields`, the `said_fields` and the `read_fields`, compared by value.
    fn sameDraft(comptime Draft: type, left: *const Draft, right: *const Draft) bool {
        @setEvalBranchQuota(20_000);
        inline for (@typeInfo(Draft).@"struct".field_names) |field_name| {
            if (comptime isOneOf(&(view_fields ++ said_fields ++ read_fields), field_name)) continue;
            if (!sameValue(&@field(left.*, field_name), &@field(right.*, field_name))) return false;
        }
        return true;
    }

    /// Text is compared up to its end: a field typed in and put back keeps old
    /// bytes past it. A draft in a page's draft (`settings_keys.zig`) is one too.
    fn sameValue(left: anytype, right: @TypeOf(left)) bool {
        const Value = @TypeOf(left.*);
        const info = @typeInfo(Value);
        if (info == .@"struct") return sameDraft(Value, left, right);
        if (info != .array) return std.meta.eql(left.*, right.*);
        if (info.array.child == u8) return std.mem.eql(u8, std.mem.sliceTo(left, 0), std.mem.sliceTo(right, 0));
        for (left, right) |*one, *other| {
            if (!sameValue(one, other)) return false;
        }
        return true;
    }

    /// Whether a page has nothing left to apply: every row says what the file says now, or
    /// what it said when the page was `read` or when it was looked at last (`baseline`).
    fn nothingLeft(page: anytype, read: @TypeOf(page), baseline: @TypeOf(page), fresh: @TypeOf(page)) bool {
        @setEvalBranchQuota(20_000);
        if (sameValue(page, read) or sameValue(page, baseline) or sameValue(page, fresh)) return true;
        const info = @typeInfo(@TypeOf(page.*));
        if (info == .@"struct") {
            inline for (info.@"struct".field_names) |field_name| {
                if (comptime isOneOf(&(view_fields ++ said_fields ++ read_fields), field_name)) continue;
                if (!nothingLeft(&@field(page.*, field_name), &@field(read.*, field_name), &@field(baseline.*, field_name), &@field(fresh.*, field_name))) return false;
            }
            return true;
        }
        if (info != .array or info.array.child == u8) return false;
        for (page, read, baseline, fresh) |*one, *first, *last, *now| {
            if (!nothingLeft(one, first, last, now)) return false;
        }
        return true;
    }

    /// Copy `from`'s draft into `into`, leaving how `into` is viewed alone.
    fn copyDraft(comptime Draft: type, into: *Draft, from: *const Draft) void {
        inline for (@typeInfo(Draft).@"struct".field_names) |field_name| {
            if (comptime isOneOf(&view_fields, field_name)) continue;
            const Value = @TypeOf(@field(into.*, field_name));
            if (@typeInfo(Value) == .@"struct") {
                copyDraft(Value, &@field(into.*, field_name), &@field(from.*, field_name));
            } else @field(into.*, field_name) = @field(from.*, field_name);
        }
    }

    /// A page the person just applied holds what the file now says: its new
    /// baseline, so the next change on disk follows into it.
    fn rebaselineSaved(self: *SettingsSheet, outcome: Outcome) void {
        const applied: Page = switch (outcome) {
            .window_saved => .window,
            .physics_saved => .physics,
            .audio_saved => .audio,
            .network_saved => .network,
            .rendering_saved => .rendering,
            .performance_saved => .performance,
            .metadata_saved => .metadata,
            .snap_saved => .snap,
            else => return,
        };
        inline for (drafted) |draft| {
            if (draft.page == applied) {
                @field(self.baselines, draft.field) = @field(self, draft.field);
                @field(self.read, draft.field) = @field(self, draft.field);
            }
        }
    }

    /// The pages holding a change that is not applied.
    pub fn changedPages(self: *const SettingsSheet) std.EnumSet(Page) {
        var changed: std.EnumSet(Page) = .empty;
        inline for (drafted) |draft| {
            const page = &@field(self, draft.field);
            if (!sameDraft(@TypeOf(page.*), page, &@field(self.baselines, draft.field))) changed.insert(draft.page);
        }
        if (self.signing_page.dirty()) changed.insert(.signing);
        return changed;
    }

    // ─── The draw ───────────────────────────────────────────────────────────

    /// One frame of the sheet, and what it asked for. Follows the project's
    /// settings first (`followProject`).
    pub fn draw(self: *SettingsSheet, host: Host) Outcome {
        if (host.session) |session| {
            self.followProject(session, host.allocator);
            self.kept.follow(session);
        }
        const before = self.page;
        const outcome = self.drawSheet(host);
        if (self.page != before) if (host.input) |input| {
            input.listening = null;
        };
        // A typed Tripo key goes the moment its page is left or the sheet
        // closes: it is wiped, never kept for a later visit.
        if (self.page != .art_tools or self.nav.searching() or outcome == .close or outcome == .open_blender_card) self.tripo_page.forget();
        // An account's form and a sign-in under way go the same way.
        if (self.page != .agent or outcome == .close) self.agent_page.accounts.forget();
        self.rebaselineSaved(outcome);
        return outcome;
    }

    fn drawSheet(self: *SettingsSheet, host: Host) Outcome {
        const theme = ds.tokens.current;
        var sheet = ds.glass(@src())
            .rect(host.rect)
            .scene(host.scene)
            .tag(sheet_tag)
            .gap(0)
            .padding(layout.snap(theme.space_lg))
            .radius(theme.radius_lg)
            .draw();
        defer sheet.deinit();
        // A placed glass panel does not focus itself, so every key would go on
        // reaching whatever had the keyboard before the sheet opened.
        theme_dvui.focusGlassOnPress(sheet);
        const rail = host.rect.w < rail_below;
        // Opened from the keyboard, it takes a name to find at once.
        if (sheet.floater) |floater| {
            if (!rail and dvui.firstFrame(floater.data().id) and ds.focusVisible()) self.nav.focus_field = true;
        }
        if (self.escaped(host)) return .close;

        const gap = layout.snap(theme.space_lg);
        const across = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{ .expand = .both });
        defer across.deinit();
        const inner = across.data().contentRect();
        const inner_pixels = across.data().contentRectScale();
        const nav_width = layout.snap(if (rail) settings_nav.rail_width else settings_nav.width);
        const changed = self.changedPages();
        if (self.nav.draw(self.page, host.session != null, rail, inner.h, changed)) |page| self.go(page, host.session, host.allocator);
        {
            const line_x = inner_pixels.r.x + @round((nav_width + gap / 2) * inner_pixels.s);
            const line: dvui.Rect.Physical = .{ .x = line_x, .y = inner_pixels.r.y, .w = 1, .h = inner_pixels.r.h };
            line.fill(.{}, .{ .color = .{ .color = theme.border_subtle } });
        }

        const content_width = layout.snapDown(@max(0, inner.w - nav_width - gap));
        const content = dvui.box(@src(), .{ .dir = .vertical }, .{
            .min_size_content = .{ .w = content_width, .h = inner.h },
            .max_size_content = .{ .w = content_width, .h = inner.h },
            .tag = content_tag,
        });
        defer content.deinit();
        rows.beginPage(content_width - rows.gutter(), changed.contains(self.page));
        const searching = self.nav.searching();
        var used = layout.snap(layout.control_height);
        {
            // Exactly one control height, CAPPED: `min_size_content` alone is
            // a floor, so the title's line box pushes the row taller than the
            // close button in it and the button then sits half a pixel above
            // its centre line (`ui_lint.row_centre`).
            const header = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.snap(layout.control_height) },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.snap(layout.control_height) },
            });
            defer header.deinit();
            const header_rect = header.data().rectScale().r;
            self.navigation_rects = .{ .{ .x = inner_pixels.r.x, .y = inner_pixels.r.y, .w = nav_width * inner_pixels.s, .h = inner_pixels.r.h }, header_rect };
            // A page's name takes the row up to the button (no page's is long
            // enough to be cut).
            theme_dvui.oneLine(@src(), if (searching) "Search" else self.page.title(), .{}, .{
                .expand = .horizontal,
                .font = ds.fontMedium(theme.font_size_lg),
                .color_text = .{ .color = theme_dvui.onGlass(.primary) },
                .padding = .{ .x = rows.textColumn(), .w = rows.text_inset },
                .gravity_y = 0.5,
            });
            if (ds.iconButton(@src(), "close_settings", ds.icons.x).tag(close_tag).variant(.ghost).size(.sm).draw()) return .close;
        }
        if (searching) {
            if (rail) {
                self.nav.drawField();
                used += settings_nav.fieldHeight();
            }
        } else if (inner.h < words_scroll_below) {
            rows.leadWith(self.page.about());
        } else {
            const about = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
            // Last frame's words: what this frame lays the page out under.
            used += about.data().rect.h;
            rows.paragraph(@src(), 0, self.page.about(), theme_dvui.onGlass(.weak), null);
            about.deinit();
        }
        used += layout.snap(theme.space_md);
        _ = dvui.spacer(@src(), .{ .min_size_content = .{ .h = layout.snap(theme.space_md) } });

        const height = layout.snapDown(@max(0, inner.h - used));
        const fade = motion.pageFade("settings", if (searching) std.enums.values(Page).len else @backingInt(self.page));
        defer fade.restore();
        if (searching) {
            const open: catalog.Open = if (host.session == null) .nothing else if (self.kept.any()) .older_project else .project;
            if (self.nav.drawFound(open, height)) |setting| {
                self.go(setting.info().page, host.session, host.allocator);
                rows.show(setting);
            }
            return .none;
        }
        return self.drawPage(host, height);
    }

    /// **Esc** leaves the search over the settings, then the page's own, then
    /// closes the sheet, as it closes every sheet — taken before any widget draws,
    /// because a focused field would eat it. Not while Input is listening for a
    /// key: Escape is how a rebind is cancelled. True when the sheet should close.
    fn escaped(self: *SettingsSheet, host: Host) bool {
        if (host.input) |input| if (input.listening != null) return false;
        for (dvui.events()) |*event| {
            if (event.handled or event.evt != .key) continue;
            const key = event.evt.key;
            if (key.action != .down or key.code != .escape) continue;
            event.handled = true;
            if (self.nav.clear()) return false;
            return switch (self.page) {
                .agent => !self.agent_page.accounts.search.clear(),
                .permissions => !self.permissions_page.search.clear(),
                .privacy => !self.privacy_page.search.clear(),
                .physics => !self.physics_page.search.clear(),
                .input => if (host.input) |input| !input.clearFilter() else true,
                else => true,
            };
        }
        return false;
    }

    fn drawPage(self: *SettingsSheet, host: Host, height: f32) Outcome {
        const current: *settings.Settings = if (host.store) |live| &live.current else &self.fallback;
        switch (self.page) {
            .appearance => if (self.appearance_page.draw(current, host.store != null, height)) return saved(host),
            .agent => switch (self.agent_page.draw(current, host.session != null, height)) {
                .none => {},
                .sign_in_again => return .sign_in_again,
                .accounts => |words| return .{ .mixed = words },
                .set_up => |provider| return .{ .set_up_agent = provider },
                .compact => |index| {
                    _ = saved(host);
                    return .{ .mixed = if (settings.agent_compact_choices[index] == null)
                        self.note("The agent compacts when its CLI decides, from its next start", .{})
                    else
                        self.note("The agent compacts at {s} tokens, from its next start", .{agent_page_mod.agent_compact_labels[index]}) };
                },
            },
            .privacy => switch (self.privacy_page.draw(host.allocator, current, height)) {
                .none => {},
                .preference => return saved(host),
                .removed => |name| return .{ .mixed = self.note("{s} is no longer trusted", .{name}) },
            },
            .updates => {
                const body = rows.body(@src(), &self.updates_scroll, height, "updates.viewport");
                defer body.end();
                if (update_notice.drawSettings(&current.update_check)) return saved(host);
            },
            else => if (host.session) |session| return self.drawSessionPage(host, session, height),
        }
        return .none;
    }

    /// A preference changed in the store's own copy: write it.
    fn saved(host: Host) Outcome {
        if (host.store) |live| live.save();
        return .preference;
    }

    /// The pages that need an open project.
    fn drawSessionPage(self: *SettingsSheet, host: Host, session: *Session, height: f32) Outcome {
        const allocator = host.allocator;
        switch (self.page) {
            .appearance, .agent, .privacy, .updates => {},
            // The person's own answers and files, outside the project: a
            // notice for the strip, never a checkpoint.
            .permissions => switch (self.permissions_page.draw(session, allocator, height)) {
                .none => {},
                .changed => |said| return .{ .mixed = said },
            },
            .lanes => if (self.lanes_section.draw(session, allocator, height)) |said| return .{ .mixed = said },
            .art_tools => switch (art_page_mod.draw(&self.tripo_page, session, allocator, height)) {
                .none => {},
                .open_blender_card => return .open_blender_card,
                .changed => |said| return .{ .mixed = said },
            },
            .signing => if (self.signing_page.draw(session, allocator, height) == .saved) return .signing_saved,
            .window => if (self.window_page.draw(session, allocator, height)) return .window_saved,
            .metadata => switch (self.metadata_page.draw(&self.kept, session, allocator, height)) {
                .none => {},
                .saved => return .metadata_saved,
                .turned => |caption| return .{ .behaviour_turned = caption },
            },
            .rendering => if (self.rendering_page.draw(session, allocator, height)) return .rendering_saved,
            .performance => switch (self.performance_page.draw(session, allocator, height)) {
                .none => {},
                .saved => return .performance_saved,
                .why_slow => return .why_slow,
            },
            .physics => if (self.physics_page.draw(session, allocator, height)) return .physics_saved,
            .snap => if (self.snap_page.draw(session, allocator, height) == .saved) return .snap_saved,
            .network => if (self.network_page.draw(session, allocator, height)) return .network_saved,
            .audio => switch (self.audio_page.draw(&self.mix, session, allocator, height)) {
                .none => {},
                .saved => {
                    self.mix.refresh(session, allocator);
                    return .audio_saved;
                },
                .moved => |moved| return .{ .mixed = self.note("{s} at {d:.2}", .{ self.mix.buses[moved.bus].name(), moved.volume }) },
            },
            .input => if (host.input) |input| {
                const page = dvui.box(@src(), .{ .dir = .vertical }, .{
                    .expand = .horizontal,
                    .min_size_content = .{ .h = height },
                    .max_size_content = .{ .w = dvui.max_float_safe, .h = height },
                });
                defer page.deinit();
                switch (input.drawContents(session, allocator, false, null)) {
                    .none, .close => {},
                    .rebound => |caption| return .{ .input_changed = caption },
                    .reset => return .{ .input_changed = "Reset the input map to the defaults" },
                }
            },
        }
        return .none;
    }
};

/// **Every file the sheet is drawn from**, by base name (`isOwnSource`).
pub const source_files = [_][]const u8{
    "settings_sheet.zig",            "settings_nav.zig",              "settings_rows.zig",
    "settings_mix.zig",              "appearance_settings_page.zig",  "agent_settings_page.zig",
    "privacy_settings_page.zig",     "permissions_settings_page.zig", "permissions_turbo.zig",
    "lanes_settings_page.zig",       "art_settings_page.zig",         "tripo_settings_page.zig",
    "signing_settings_page.zig",     "window_settings_page.zig",      "metadata_settings_page.zig",
    "rendering_settings_page.zig",   "physics_settings_page.zig",     "audio_settings_page.zig",
    "snap_settings_page.zig",        "input_sheet.zig",               "update_notice.zig",
    "kept_settings_group.zig",       "accounts_settings.zig",         "account_form.zig",
    "sign_in_panel.zig",             "sign_in_ways.zig",              "settings_keys.zig",
    "performance_settings_page.zig", "network_settings_page.zig",     "search_field.zig",
};

/// Whether a ui-dump `src_file` (a base name, or a path) is one of the
/// sheet's own files.
pub fn isOwnSource(src_file: []const u8) bool {
    const name = std.fs.path.basename(src_file);
    for (source_files) |own| {
        if (std.mem.eql(u8, name, own)) return true;
    }
    return false;
}

test {
    _ = catalog;
    _ = @import("settings_pages_tests.zig");
    _ = @import("settings_buses_tests.zig");
    _ = @import("settings_meters_tests.zig");
    _ = @import("settings_trusted_tests.zig");
    // Agent: when the agent's CLI compacts.
    _ = @import("settings_compact_tests.zig");
    // The sheets follow project.json while open (hot reload, ops, undo).
    _ = @import("settings_follow_tests.zig");
    // Scrolling a page: the wheel stays the sheet's, and a frame allocates nothing.
    _ = @import("settings_scroll_tests.zig");
    // Every sheet sits on a frosted scrim that fades with it.
    _ = @import("settings_scrim_tests.zig");
    _ = @import("sheet_blur_tests.zig");
    _ = @import("sheet_fit_tests.zig");
    _ = @import("sheet_blur_scan_tests.zig");
    _ = snap_page_mod;
    // Project details: what a game keeps from an older zigame.
    _ = kept_group;
    // Rendering and Performance: the rows that are one key of project.json.
    _ = @import("settings_keys.zig");
    // The pages with an Apply of their own: what they write.
    _ = @import("settings_patch.zig");
    _ = @import("performance_settings_page.zig");
    _ = @import("signing_settings_page.zig");
    _ = @import("permissions_settings_page.zig");
    _ = @import("tripo_settings_page.zig");
    _ = @import("lanes_settings_page.zig");
}
