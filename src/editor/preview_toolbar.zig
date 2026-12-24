//! **The overlay tool bar** over the picture: its tools,
//! chips and dividers, the scene title and selection pill, the overflow sheet when the
//! bar is narrow, and the debug-draw menu.
//!
//! Methods of `PreviewPane`, re-declared on it (`preview_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const api = @import("../ops/api.zig");
const gizmo_mod = @import("gizmo.zig");
const shortcuts = @import("shortcuts.zig");
const time_controls = @import("../ops/time_controls.zig");
const debug_menu = @import("debug_menu.zig");
const context_mod = @import("context.zig");
const Context = context_mod.Context;
const log = @import("../util/log.zig").scoped(.preview);
const preview_pane = @import("preview_pane.zig");
const PreviewPane = preview_pane.PreviewPane;
const selection_pill_max_chars = preview_pane.selection_pill_max_chars;
const Tool = preview_pane.Tool;
const max_tools = preview_pane.max_tools;
const overflow_menu_width = preview_pane.overflow_menu_width;
const toolbar_tag = preview_pane.toolbar_tag;
const scene_title_tag = preview_pane.scene_title_tag;
const selection_pill_tag = preview_pane.selection_pill_tag;
const glassEdges = preview_pane.glassEdges;
const toolbarWidth = preview_pane.toolbarWidth;
const BarTier = preview_pane.BarTier;
const planBar = preview_pane.planBar;
const overflow_step_tag = preview_pane.overflow_step_tag;
const overflow_load_tag = preview_pane.overflow_load_tag;
const overflow_search_tag = preview_pane.overflow_search_tag;
const overflow_search_clear_tag = preview_pane.overflow_search_clear_tag;
const list_find = @import("list_find.zig");
const search_field = @import("search_field.zig");
const titleWidth = preview_pane.titleWidth;
const pillWidth = preview_pane.pillWidth;

/// **The debug-draw menu**, hung from the bug chip — or from the `⋯` when
/// a narrow bar has folded the chip into it — like the `⋯` menu: a column
/// of checkboxes, one per layer. A tick goes through `ops.setDebugDraw`.
pub fn drawDebugMenu(self: *PreviewPane, free: ds.PreviewFrameHandle, scene: ds.GlassSceneHandle) void {
    const theme = ds.tokens.current;
    const scale = dvui.windowNaturalScale();
    const padding = layout.snapAt(theme.space_2xs, scale);
    const gap = debug_menu.rowGap(scale);
    const margin = layout.snapAt(theme.space_2xs, scale);
    const menu_width = @min(debug_menu.width, free.bounds.w);
    const measured: ?f32 = if (self.debug_menu_column) |id| (if (dvui.minSizeGet(id)) |size| size.h else null) else null;
    const menu_height = @min(debug_menu.height(scale, glassEdges(scale), measured), @max(0, free.bounds.h - 2 * margin));
    var left = free.bounds.x + (free.bounds.w - menu_width) / 2;
    const anchor = dvui.tagGet(Tool.debug.tagName().?) orelse dvui.tagGet(Tool.overflow.tagName().?);
    if (anchor) |tagged| {
        const chip_rect = dvui.windowRectScale().rectFromPhysical(tagged.rect);
        left = chip_rect.x;
    }
    const right_edge = free.bounds.x + free.bounds.w - menu_width - margin;
    left = @max(free.bounds.x + margin, @min(left, @max(free.bounds.x + margin, right_edge)));
    var sheet = ds.glass(@src())
        .rect(.{ .x = layout.snapAt(left, scale), .y = layout.snapAt(free.bounds.y + margin, scale), .w = menu_width, .h = menu_height })
        .scene(scene)
        .tag(debug_menu.menu_tag)
        .gap(gap)
        .padding(padding)
        .radius(theme.radius_md)
        .draw();
    defer sheet.deinit();
    // A key opened it (F1, a chip pressed with Enter): the keyboard goes
    // with it (`theme_dvui.focusGlassOnPress`).
    theme_dvui.focusGlassOnPress(sheet);
    // The search has the keyboard, and a field's keys never reach the pane's
    // own Esc (`preview_input.escapeStack`).
    if (dvui.focusedSubwindowId() == dvui.subwindowCurrentId() and self.debug_search.escaped()) {
        self.show_debug_menu = false;
        return;
    }
    const session = self.scene.session;
    const drawn = debug_menu.drawRows(session.debug_draw, &self.debug_search);
    self.debug_menu_column = drawn.column;
    if (drawn.changed) |changed| {
        _ = session.ops().setDebugDraw(.{ .only = changed }) catch |err| log.err("debug draw: {s}", .{@errorName(err)});
    }
}

/// **The tool bar: a row of the pane, above the picture**.
/// Full pane width, `chrome_toolbar_height` tall, opaque
/// `surface_1` with the same hairline under it the title bar has — there is
/// nothing behind it to see, so there is nothing for glass to do.
///
/// Left to right: the **scene's name**, the **chips** immediately after it,
/// and the **selection** as a pill at the right. The frame rate is
/// not here; it is in the status strip under the picture, where it has been
/// since the look landed and where a number that changes every frame
/// belongs.
///
/// It used to be a `ds.glass` panel floating over the top of the picture,
/// which is where a game draws its own HUD: the top-down template's
/// `Pickups: 0 / 3` sat under it at a person's 1280 x 720 window
/// (`chrome_tests.zig` → "nothing the editor draws covers the game's own
/// HUD corner", which measures that corner from `gpu/hud.zig`'s own
/// layout).
pub fn drawToolBar(self: *PreviewPane, ctx: *Context) void {
    const theme = ds.tokens.current;
    const scale = dvui.windowNaturalScale();
    const state = self.scene.playState();
    const gap = layout.snapAt(theme.space_2xs, scale);

    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = layout.snapAt(theme.chrome_toolbar_height, scale) },
        // Controls and the framed picture share one left edge.
        .padding = ds.paddingXY(layout.snap(theme.preview_inset), 0),
        .background = true,
        .color_fill = .{ .color = theme.surface_1 },
        .border = ds.paddingEach(0, 0, ds.hairline(scale), 0),
        .color_border = .{ .color = theme.border_subtle },
        .tag = toolbar_tag,
    });
    defer row.deinit();
    // `scenePoint` keeps picking and the camera off this rect. The row no
    // longer sits over the picture, so nothing can fall through it any
    // more — the guard stays because the rule is "the bar is a solid hit
    // target", not "the bar happens to be elsewhere".
    self.bar_rect = row.data().borderRectScale().r;

    // Both plans up front: the ladder weighs the title and the pill against
    // what the chips need, so it has to know both widths before it can say
    // which one is drawn (`planBar`).
    var wide_buffer: [max_tools]Tool = @splat(.play);
    const wide = self.toolbarPlan(.wide, state, &wide_buffer);
    var narrow_buffer: [max_tools]Tool = @splat(.play);
    const narrow = self.toolbarPlan(.narrow, state, &narrow_buffer);
    var compact_buffer: [max_tools]Tool = @splat(.play);
    const compact = self.toolbarPlan(.compact, state, &compact_buffer);

    const title = self.sceneTitle();
    var pill_buffer: [selection_pill_max_chars * 4 + 4]u8 = undefined;
    const selection = self.selectionPillText(&pill_buffer);
    const plan = planBar(.{
        .room = row.data().contentRect().w,
        .title = titleWidth(title),
        .pill = if (selection) |text| pillWidth(text, false, true, scale) else 0,
        .chips_wide = toolbarWidth(wide, scale),
        .chips_narrow = toolbarWidth(narrow, scale),
        .chips_compact = toolbarWidth(compact, scale),
        .gap = gap,
        .scale = scale,
    });
    const slots = if (plan.compact) compact else if (plan.narrow) narrow else wide;
    self.bar_compact = plan.compact;
    if (!plan.narrow) self.show_overflow = false;

    if (plan.title_width > 0) drawSceneSwitcher(self, title, plan.title_width, plan.title_name);
    {
        // ⚠ **A snapped MARGIN, not gravity.** A 28 px strip centred in a
        // 40 px row lands on a half physical pixel at 175 % (70 − 49 = 21),
        // so every chip would draw two soft edges and report `snapped`.
        // Rounding the top margin down puts the strip on the grid and
        // leaves the odd physical pixel underneath, where no edge follows
        // it — the same trick the title bar centres its pills with.
        const inset = layout.snapDown(@max(0, (theme.chrome_toolbar_height - theme.chrome_chip_size) / 2));
        var strip = dvui.box(@src(), .{ .dir = .horizontal, .gap = gap }, .{ .margin = .{ .y = inset } });
        defer strip.deinit();
        for (slots, 0..) |slot, index| self.drawTool(ctx, slot, state, index);
    }
    ds.gapH(@src(), plan.trail);
    if (plan.show_pill) {
        if (selection) |text| {
            ds.pill(@src(), text)
                .tone(.accent)
                .icon("box", ds.icons.box)
                .tag(selection_pill_tag)
                .gravityY(0.5)
                .draw();
        }
    }
}

/// **The scene switcher**: the open scene's name between a scene icon and a
/// chevron, on a ghost button that opens the scenes sheet. A CELL of a
/// stated, snapped width — everything to its right is positioned from it,
/// so a fractional width puts every chip on a half pixel. Its name stays
/// readable: the bar folds its least-used chips into `⋯` before it shortens
/// the name (`planBar`), and the tooltip names the scene at any width.
fn drawSceneSwitcher(self: *PreviewPane, title: []const u8, width: f32, with_name: bool) void {
    const theme = ds.tokens.current;
    const pad = layout.snap(preview_pane.switcher_padding);
    const inner = @max(0, width - 2 * pad);
    var button: dvui.ButtonWidget = undefined;
    button.init(@src(), .{}, .{
        .min_size_content = .{ .w = inner, .h = layout.control_height },
        .max_size_content = .{ .w = inner, .h = layout.control_height },
        .padding = ds.paddingXY(pad, 0),
        .margin = .{},
        .background = true,
        .corners = dvui.CornerRect.round(theme.radius_md),
        .color_fill = .{ .color = .transparent },
        .color_fill_hover = .{ .color = ds.alpha(.white, theme.opacity_ghost_hover) },
        .color_fill_press = .{ .color = ds.alpha(.white, theme.opacity_ghost_press) },
        .gravity_y = 0.5,
        .tag = scene_title_tag,
    });
    button.processEvents();
    button.drawBackground();
    button.drawFocus();
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(preview_pane.switcher_gap) }, .{ .expand = .both });
        defer row.deinit();
        ds.icon(@src(), ds.Source.namedIcon("scene_switcher", ds.icons.clapperboard)).size(.sm).gravityY(0.5).draw();
        if (with_name) {
            // Ends in "…" only past the cap (`titleMaxWidth`) or at the
            // ladder's last rung, never as a stub: under `titleMinWidth`
            // the name is not drawn at all.
            dvui.labelNoFmt(@src(), title, .{ .ellipsize = true }, .{
                .font = ds.fontMedium(theme.font_size_md),
                .color_text = .{ .color = theme.text_primary },
                .padding = .{},
                .expand = .horizontal,
                .max_size_content = .{ .w = @max(0, width - preview_pane.switcherChrome(dvui.windowNaturalScale())), .h = dvui.max_float_safe },
                .gravity_y = 0.5,
            });
        }
        ds.icon(@src(), ds.Source.namedIcon("scene_switcher_chevron", ds.icons.chevron_down)).size(.sm).gravityY(0.5).draw();
    }
    const clicked = button.clicked();
    const rect = button.data().borderRectScale().r;
    button.deinit();
    var tip_buffer: [160]u8 = undefined;
    const tip = std.fmt.bufPrint(&tip_buffer, "Scene: {s} · click to switch", .{title}) catch "Scene · click to switch";
    ds.tooltip(@src(), rect).text(tip).draw();
    if (clicked) self.openScenes();
}

/// **What the bar's left says**: the open scene's name — `main` for
/// `scenes/main.json` — falling back to the project's name when no scene is
/// open.
///
/// The scene, not the project, on purpose: the title bar names the project
/// one row up, and what the preview adds is which of the project's scenes
/// is on screen. That is also the thing that CHANGES — a `Trigger` that
/// loads `win.json` moves the picture to another scene, and until now
/// nothing in the chrome said so.
pub fn sceneTitle(self: *const PreviewPane) []const u8 {
    const session = self.scene.session;
    if (session.scene_path) |path| {
        const stem = std.fs.path.stem(std.fs.path.basename(path));
        if (stem.len > 0) return stem;
    }
    return session.project.manifest().name;
}

/// The selection as the bar's pill says it, shortened so one long entity
/// name cannot push the chips off the row's centre. Null with no selection.
pub fn selectionPillText(self: *const PreviewPane, buffer: []u8) ?[]const u8 {
    const label = self.drawer.selectionLabel() orelse return null;
    if (label.len <= selection_pill_max_chars) return label;
    // Cut on a codepoint boundary: a `…` after half a UTF-8 sequence is
    // not text, and an entity may be named in any language.
    var cut = selection_pill_max_chars;
    while (cut > 0 and (label[cut] & 0xC0) == 0x80) cut -= 1;
    return std.fmt.bufPrint(buffer, "{s}…", .{label[0..cut]}) catch label[0..cut];
}

/// One slot of the tool bar. Every clickable one is a `ds.chip`: a square
/// in a strip, whose STATE the caller sets (`.active` for a held mode)
/// rather than only the state the mouse produces.
pub fn drawTool(self: *PreviewPane, ctx: *Context, slot: Tool, state: api.PlayState, index: usize) void {
    const stopped = state == .stopped;
    // The play chips name their chord from the one table, like the gizmo's.
    var play_key: [16]u8 = undefined;
    var play_tip: [32]u8 = undefined;
    const play_chord = shortcuts.chordText(&play_key, .play_pause);
    switch (slot) {
        .separator => drawDivider(@src(), index),
        .play => if (self.chip(@src(), "play", ds.icons.play, state == .playing, index, std.fmt.bufPrint(&play_tip, "Play ({s})", .{play_chord}) catch "Play", slot.tagName())) {
            // While lanes exist, Play opens the picked copy in a window of
            // its own.
            if (!(stopped and self.playCopyInWindow())) {
                // Play snapshots the world; the checkpoint an edit owes is of
                // the EDIT-mode scene, so it goes in first.
                self.flushCheckpoint();
                self.scene.play();
            }
        },
        .play_copy => if (self.lane_views) |views| @import("lane_views_play.zig").drawPick(views, unixNow(self)),
        .merge => if (self.chip(@src(), "merge", ds.icons.git_merge, self.merge_sheet.isOpen(), index, "Merge a copy into main…", slot.tagName())) {
            if (self.lane_views) |views| if (views.mergeTarget()) |name| self.openMergeSheet(name);
        },
        .pause => if (self.chip(@src(), "pause", ds.icons.pause, state == .paused, index, std.fmt.bufPrint(&play_tip, "Pause ({s})", .{play_chord}) catch "Pause", slot.tagName())) self.scene.pause(),
        .stop => if (self.chip(@src(), "stop", ds.icons.square, stopped, index, std.fmt.bufPrint(&play_tip, "Stop ({s})", .{shortcuts.chordText(&play_key, .stop_play)}) catch "Stop", slot.tagName())) {
            // Finish the recording BEFORE the world is restored, so the
            // file's closing digest is the state the run actually ended in.
            if (self.recorder.isRecording()) self.stopRecording();
            self.scene.stop();
        },
        .step => {
            var step_key: [16]u8 = undefined;
            const tip = std.fmt.bufPrint(&play_tip, "Step one frame ({s})", .{shortcuts.chordText(&step_key, .step_frame)}) catch "Step one frame";
            if (self.chip(@src(), "step", ds.icons.step_forward, false, index, tip, slot.tagName())) self.stepFrame();
        },
        .speed => {
            // The chip says the speed by its icon — a snail below real
            // time, a fast-forward above — and is lit whenever the game
            // is not running at 1x, so a slow-motion session never looks
            // like a normal one.
            const scale = self.scene.session.time_scale;
            const icon = if (scale < 1) ds.icons.snail else if (scale > 1) ds.icons.fast_forward else ds.icons.gauge;
            var label_buffer: [16]u8 = undefined;
            var speed_tip: [64]u8 = undefined;
            const tip = std.fmt.bufPrint(&speed_tip, "Speed {s} · play from here · restart", .{time_controls.label(&label_buffer, scale)}) catch "Speed";
            if (self.chip(@src(), "speed", icon, scale != 1 or self.show_time_menu, index, tip, slot.tagName())) {
                self.show_time_menu = !self.show_time_menu;
            }
        },
        .move, .rotate, .scale => self.drawGizmoChip(slot, index),
        .space => {
            const local = self.gizmo.space == .local;
            const icon = if (local) ds.icons.box else ds.icons.globe;
            var tip_buffer: [64]u8 = undefined;
            var key_buffer: [16]u8 = undefined;
            const key = shortcuts.chordText(&key_buffer, .toggle_space);
            const tip = std.fmt.bufPrint(&tip_buffer, "{s} axes ({s})", .{ if (local) "Local" else "World", key }) catch "Axes";
            if (self.chip(@src(), "gizmo_space", icon, local, index, tip, slot.tagName())) {
                self.gizmo.toggleSpace();
                self.setNotice(if (self.gizmo.space == .local) "Local axes" else "World axes");
            }
        },
        .camera => {
            const game_camera = self.scene.active_camera == .game;
            const icon = if (game_camera) ds.icons.video else ds.icons.orbit;
            if (self.chip(@src(), "camera_toggle", icon, game_camera, index, "The game's camera / the editor's", slot.tagName())) {
                self.scene.toggleCamera();
            }
        },
        .hud => {
            // HUD text: off skips the collect and the extra pass
            // entirely, so it is also the way to look at the scene without
            // the game's own text.
            const on = self.scene.show_hud;
            const icon = if (on) ds.icons.captions else ds.icons.captions_off;
            if (self.chip(@src(), "hud_toggle", icon, on, index, "HUD text (Label components)", slot.tagName())) self.scene.toggleHud();
        },
        .debug => {
            // Held while any layer is on, so a picture full of lines says
            // where they come from; the menu is where they are switched.
            const on = self.scene.session.debug_draw.any();
            var tip_buffer: [96]u8 = undefined;
            const tip = debug_menu.tooltip(&tip_buffer, self.scene.session.debug_draw);
            if (self.chip(@src(), "debug_draw", ds.icons.bug, on or self.show_debug_menu, index, tip, slot.tagName())) {
                self.show_debug_menu = !self.show_debug_menu;
                if (self.show_debug_menu) self.debug_search.reset();
            }
        },
        .screenshot => if (self.chip(@src(), "screenshot", ds.icons.camera, false, index, "Screenshot to .zigame/screenshots", slot.tagName())) {
            self.takeScreenshot();
        },
        .record => {
            var tip_buffer: [48]u8 = undefined;
            var key_buffer: [16]u8 = undefined;
            const key = shortcuts.chordText(&key_buffer, .toggle_record);
            const tip = std.fmt.bufPrint(&tip_buffer, "Record a video of play ({s})", .{key}) catch "Record a video of play";
            if (self.chip(@src(), "record", ds.icons.circle, false, index, tip, slot.tagName())) self.toggleRecord();
        },
        .recording => if (self.drawRecordingChip(index)) self.toggleRecord(),
        // Snapshots are of the LIVE world, so they only mean anything while
        // there is one (docs/TESTING.md "Snapshots") — but they keep their
        // PLACE either way. A bar that is narrower when stopped moves every
        // control to its left the moment Play is pressed, so the chip under
        // the pointer is not the one that was there a moment ago.
        .snapshot => {
            var tip_buffer: [48]u8 = undefined;
            var key_buffer: [16]u8 = undefined;
            const key = shortcuts.chordText(&key_buffer, .snapshot);
            const tip = std.fmt.bufPrint(&tip_buffer, "Snapshot the live world ({s})", .{key}) catch "Snapshot the live world";
            const clicked = self.chipEnabled(@src(), "snapshot", ds.icons.save, self.snapshot_naming, !stopped, index, tip, slot.tagName());
            if (clicked and !stopped) {
                if (self.snapshot_naming) self.commitSnapshotField() else self.openSnapshotField();
            }
        },
        .name_field => self.drawSnapshotField(),
        // Load works in every state: while playing it swaps the live world,
        // and from a stopped editor it PLAYS from the snapshot — the way to
        // test a late level without playing to it (`loadSnapshotNamed`).
        .load => {
            const tip = if (stopped) "Play from a snapshot (snapshots/*.json)" else "Load a snapshot (snapshots/*.json)";
            if (self.chipEnabled(@src(), "load_snapshot", ds.icons.folder_open, self.show_snapshots, true, index, tip, slot.tagName())) {
                self.toggleSnapshots();
            }
        },
        .perf => {
            var tip_buffer: [48]u8 = undefined;
            var key_buffer: [16]u8 = undefined;
            const key = shortcuts.chordText(&key_buffer, .toggle_perf_overlay);
            const tip = std.fmt.bufPrint(&tip_buffer, "Performance ({s})", .{key}) catch "Performance";
            if (self.chip(@src(), "perf_overlay", ds.icons.chart_column_stacked, self.perf_overlay.open, index, tip, slot.tagName())) self.perf_overlay.toggle();
        },
        .overflow => if (self.chip(@src(), "bar_overflow", ds.icons.ellipsis, self.show_overflow, index, "More: step, recording, snapshots, performance, HUD, debug draw, screenshot", slot.tagName())) {
            self.show_overflow = !self.show_overflow;
            if (self.show_overflow) self.overflow_search.reset();
        },
        .inspect => {
            const open = self.drawer.state.open;
            const icon = if (open) ds.icons.panel_right_close else ds.icons.panel_right_open;
            var tip_buffer: [40]u8 = undefined;
            var key_buffer: [16]u8 = undefined;
            const key = shortcuts.chordText(&key_buffer, .toggle_drawer);
            const tip = std.fmt.bufPrint(&tip_buffer, "Inspect ({s})", .{key}) catch "Inspect";
            if (self.chip(@src(), "inspect_toggle", icon, open, index, tip, slot.tagName())) self.drawer.state.toggle();
        },
    }
    _ = ctx;
}

/// The three gizmo modes, each captioned with its key from
/// `editor/shortcuts.zig` so the tooltip and the binding are one source.
pub fn drawGizmoChip(self: *PreviewPane, slot: Tool, index: usize) void {
    const mode: gizmo_mod.Mode = switch (slot) {
        .move => .translate,
        .rotate => .rotate,
        else => .scale,
    };
    const action: shortcuts.Action = switch (slot) {
        .move => .gizmo_translate,
        .rotate => .gizmo_rotate,
        else => .gizmo_scale,
    };
    const label = switch (slot) {
        .move => "Move",
        .rotate => "Rotate",
        else => "Scale",
    };
    const icon = switch (slot) {
        .move => ds.icons.move,
        .rotate => ds.icons.rotate_cw,
        else => ds.icons.maximize_2,
    };
    var tip_buffer: [40]u8 = undefined;
    var key_buffer: [16]u8 = undefined;
    const key = shortcuts.chordText(&key_buffer, action);
    const tip = std.fmt.bufPrint(&tip_buffer, "{s} ({s})", .{ label, key }) catch label;
    const held = self.gizmo.mode == mode;
    const clicked = switch (slot) {
        .move => self.chip(@src(), "gizmo_move", icon, held, index, tip, slot.tagName()),
        .rotate => self.chip(@src(), "gizmo_rotate", icon, held, index, tip, slot.tagName()),
        else => self.chip(@src(), "gizmo_scale", icon, held, index, tip, slot.tagName()),
    };
    if (clicked) self.setGizmoMode(mode, label);
}

/// One tool-bar chip with a tooltip. `held` is the tool being used, which
/// is `ChipState.active` — a filled square — as opposed to `.current`,
/// which is where you ARE in a sequence and belongs to the history strip.
pub fn chip(
    self: *PreviewPane,
    src: std.builtin.SourceLocation,
    comptime name: [:0]const u8,
    icon: []const u8,
    held: bool,
    index: usize,
    tip: []const u8,
    tag_name: ?[]const u8,
) bool {
    return self.chipEnabled(src, name, icon, held, true, index, tip, tag_name);
}

/// …and the same with an enabled flag: a disabled slot keeps its PLACE
/// (see `.snapshot`) and is drawn faded, which is what `ChipState.faded`
/// means — present, not in play, still clickable so nothing moves under
/// the pointer.
pub fn chipEnabled(
    self: *PreviewPane,
    src: std.builtin.SourceLocation,
    comptime name: [:0]const u8,
    icon: []const u8,
    held: bool,
    enabled: bool,
    index: usize,
    tip: []const u8,
    tag_name: ?[]const u8,
) bool {
    _ = self;
    const state: ds.ChipState = if (!enabled) .faded else if (held) .active else .rest;
    var built = ds.chip(src, name, icon).state(state).tooltip(tip).idExtra(index);
    // **Tagged, so a gate presses it by name.** A tag has to be unique in a
    // frame, and every slot appears at most once (`toolbarPlan`).
    if (tag_name) |named| built = built.tag(named);
    return built.draw();
}

/// What the `⋯` holds in a narrow pane: the same actions the bar's
/// secondary chips run, as named rows — a menu is where a control that no
/// longer has an icon on the bar can still say what it is.
///
/// It hangs from the `⋯` chip itself, just inside the top of the picture:
/// the bar is opaque and outside the picture now, so the menu is the one
/// thing the bar still floats over the game's view, and a menu that opens
/// somewhere other than under the button that opened it is a menu nobody
/// connects to the press. The chip's rect is read back through its tag,
/// which the bar set earlier in this same frame.
pub fn drawOverflowSheet(
    self: *PreviewPane,
    free: ds.PreviewFrameHandle,
    scene: ds.GlassSceneHandle,
    state: api.PlayState,
) void {
    const theme = ds.tokens.current;
    const scale = dvui.windowNaturalScale();
    var offered: [menu_rows.len]MenuEntry = undefined;
    var count: usize = 0;
    for (menu_rows) |row| {
        if (!row.offered(self, state)) continue;
        offered[count] = .{ .row = row, .text = row.text(self, state) };
        count += 1;
    }
    const rows = search_field.rowsShown(list_find.order(self.overflow_search.text(), MenuEntry, offered[0..count], menuWords).count());
    const padding = layout.snapAt(theme.space_2xs, scale);
    // On the 4 px grid (`ui_lint.grid`) like the time menu: at 2 px every
    // row sat 2.29 px after the one above it at 175 %.
    const gap = layout.snapAt(theme.space_2xs, scale);
    const margin = layout.snapAt(theme.space_2xs, scale);
    const width = @min(overflow_menu_width, free.bounds.w);
    const over = if (list_find.needed(count)) search_field.height() + gap else 0;
    const wanted = over + rows * layout.control_height + (rows - 1) * gap + 2 * padding + glassEdges(scale);
    // No taller than the picture it hangs over: the rows scroll.
    const height = @min(wanted, @max(0, layout.snapDown(free.bounds.h - 2 * margin)));
    var left = free.bounds.x + (free.bounds.w - width) / 2;
    if (Tool.overflow.tagName()) |named| {
        if (dvui.tagGet(named)) |tagged| {
            const chip_rect = dvui.windowRectScale().rectFromPhysical(tagged.rect);
            left = chip_rect.x + chip_rect.w - width;
        }
    }
    const right_edge = free.bounds.x + free.bounds.w - width - margin;
    left = @max(free.bounds.x + margin, @min(left, @max(free.bounds.x + margin, right_edge)));
    var sheet = ds.glass(@src())
        .rect(.{ .x = layout.snapAt(left, scale), .y = layout.snapAt(free.bounds.y + margin, scale), .w = width, .h = height })
        .scene(scene)
        .gap(gap)
        .padding(padding)
        .radius(theme.radius_md)
        .draw();
    defer sheet.deinit();
    // A key opened it (F1, a chip pressed with Enter): the keyboard goes
    // with it (`theme_dvui.focusGlassOnPress`).
    theme_dvui.focusGlassOnPress(sheet);

    // A field's keys never reach the pane's own Esc (`preview_input.escapeStack`).
    if (dvui.focusedSubwindowId() == dvui.subwindowCurrentId() and self.overflow_search.escaped()) {
        self.show_overflow = false;
        return;
    }

    self.overflow_search.draw(@src(), count, .{ .tag = overflow_search_tag, .clear_tag = overflow_search_clear_tag, .placeholder = "Search the menu" });
    var found = list_find.order(self.overflow_search.text(), MenuEntry, offered[0..count], menuWords);
    const taken = self.overflow_search.settle(found.count());
    var scroll = ds.scrollArea(@src()).expand(.both).draw();
    defer scroll.deinit();
    const column = dvui.box(@src(), .{ .dir = .vertical, .gap = gap }, .{ .expand = .horizontal });
    defer column.deinit();
    var position: usize = 0;
    while (found.next()) |index| : (position += 1) {
        const strip = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = @backingInt(offered[index].row), .expand = .horizontal });
        defer strip.deinit();
        self.overflow_search.mark(position, strip.data());
        if (!offered[index].draw(self) and taken != position) continue;
        self.show_overflow = false;
        offered[index].row.run(self);
        return;
    }
    if (position == 0) search_field.nothing(@src(), "entry", self.overflow_search.text());
}

/// **The rows of the `⋯` menu**, in its order.
const MenuRow = enum {
    speed,
    space,
    camera,
    step,
    record,
    snapshot,
    load,
    perf,
    hud,
    debug,
    screenshot,

    /// Whether the menu has it now: the compact bar folds three more chips in
    /// (`toolbarPlan`), and a stopped game is no live world to snapshot.
    fn offered(self: MenuRow, pane: *const PreviewPane, state: api.PlayState) bool {
        return switch (self) {
            .speed, .space, .camera => pane.bar_compact,
            .snapshot => state != .stopped,
            else => true,
        };
    }

    fn text(self: MenuRow, pane: *const PreviewPane, state: api.PlayState) []const u8 {
        return switch (self) {
            .speed => "Speed, play from here, restart…",
            .space => if (pane.gizmo.space == .local) "Handles on the world axes" else "Handles on the object's axes",
            .camera => if (pane.scene.active_camera == .game) "The editor's camera" else "The game's camera",
            .step => "Step one frame",
            .record => if (pane.recorder.isRecording()) "Stop recording" else "Record a video of play",
            .snapshot => "Snapshot the live world",
            .load => if (state == .stopped) "Play from a snapshot…" else "Load a snapshot",
            .perf => if (pane.perf_overlay.open) "Hide performance" else "Show performance",
            .hud => if (pane.scene.show_hud) "Hide HUD text" else "Show HUD text",
            .debug => "Debug draw…",
            .screenshot => "Screenshot",
        };
    }

    fn icon(self: MenuRow, pane: *const PreviewPane) []const u8 {
        return switch (self) {
            .speed => ds.icons.gauge,
            .space => if (pane.gizmo.space == .local) ds.icons.globe else ds.icons.box,
            .camera => if (pane.scene.active_camera == .game) ds.icons.orbit else ds.icons.video,
            .step => ds.icons.step_forward,
            .record => if (pane.recorder.isRecording()) ds.icons.circle_dot else ds.icons.circle,
            .snapshot => ds.icons.save,
            .load => ds.icons.folder_open,
            .perf => ds.icons.chart_column_stacked,
            .hud => if (pane.scene.show_hud) ds.icons.captions else ds.icons.captions_off,
            .debug => ds.icons.bug,
            .screenshot => ds.icons.camera,
        };
    }

    fn run(self: MenuRow, pane: *PreviewPane) void {
        switch (self) {
            .speed => pane.show_time_menu = true,
            .space => pane.gizmo.toggleSpace(),
            .camera => pane.scene.toggleCamera(),
            .step => pane.stepFrame(),
            .record => pane.toggleRecord(),
            .snapshot => pane.openSnapshotField(),
            .load => if (!pane.show_snapshots) pane.toggleSnapshots(),
            .perf => pane.perf_overlay.toggle(),
            .hud => pane.scene.toggleHud(),
            .debug => {
                pane.show_debug_menu = true;
                pane.debug_search.reset();
            },
            .screenshot => pane.takeScreenshot(),
        }
    }
};
const menu_rows = std.enums.values(MenuRow);

/// Every row the `⋯` menu can have: the compact bar while the game plays.
pub const most_menu_rows = menu_rows.len;

/// One row as it reads now.
const MenuEntry = struct {
    row: MenuRow,
    text: []const u8,

    /// True when it was pressed.
    fn draw(self: MenuEntry, pane: *const PreviewPane) bool {
        var button = switch (self.row) {
            inline else => |row| layout.button(@src(), self.text, .ghost).icon("overflow_" ++ @tagName(row), row.icon(pane)),
        };
        button = button.iconFirst().expand(.horizontal).gravityX(0);
        return switch (self.row) {
            .step => button.tag(overflow_step_tag),
            .load => button.tag(overflow_load_tag),
            else => button,
        }.draw();
    }
};

/// What the search reads of a row.
fn menuWords(entry: *const MenuEntry) list_find.Entry {
    return .{ .name = entry.text, .also = @tagName(entry.row) };
}

/// **Which slots the tool bar holds this frame.** One list, measured by
/// `toolbarWidth` and then drawn from, because a horizontal box in dvui
/// does not shrink when it is too wide — it overflows, and its last
/// children are simply not drawn.
pub fn toolbarPlan(self: *const PreviewPane, tier: BarTier, state: api.PlayState, buffer: []Tool) []const Tool {
    var count: usize = 0;
    const recording = self.recorder.isRecording();
    // **The compact tier** (Phase 16): Play, Pause, Stop, the three handle
    // modes, `⋯` and Inspect — 267 logical pixels, which the picture has
    // at the shell's minimum width; Speed, the axes and the camera become
    // rows of the `⋯` menu.
    if (tier == .compact) {
        // The running recording takes the handles' place: how to stop it stays
        // in sight at any width.
        const slots: []const Tool = if (recording)
            &.{ .play, .pause, .stop, .recording, .separator, .overflow, .separator, .inspect }
        else
            &.{ .play, .pause, .stop, .separator, .move, .rotate, .scale, .separator, .overflow, .separator, .inspect };
        for (slots) |slot| {
            buffer[count] = slot;
            count += 1;
        }
        return buffer[0..count];
    }
    const narrow = tier == .narrow;
    // **Step joins the `⋯` in a narrow pane; Speed keeps its place.** With
    // both chips the narrow strip no longer fit the preview's own minimum
    // width at 175 %: Inspect, the last chip, was squeezed to 17 px
    // (`status_strip_tests.zig`, `screen_editor_tests.zig`). Speed stays
    // because it SAYS something — a lit snail is a game in slow motion —
    // and `Ctrl+.` steps from anywhere.
    const leading = if (narrow)
        &[_]Tool{ .play, .pause, .stop, .speed, .separator, .move, .rotate, .scale, .space, .separator, .camera }
    else
        &[_]Tool{ .play, .pause, .stop, .step, .speed, .separator, .move, .rotate, .scale, .space, .separator, .camera };
    for (leading) |slot| {
        buffer[count] = slot;
        count += 1;
        // While lanes exist, which copy Play opens sits right after it.
        if (slot == .play and self.laneViewsShown()) {
            buffer[count] = .play_copy;
            count += 1;
            // …and Merge…, where the bar has room (a view's `⋯` has it too).
            if (!narrow) {
                buffer[count] = .merge;
                count += 1;
            }
        }
    }
    if (!narrow) {
        buffer[count] = .hud;
        count += 1;
        buffer[count] = .debug;
        count += 1;
        buffer[count] = .screenshot;
        count += 1;
    }
    buffer[count] = .separator;
    count += 1;
    if (narrow) {
        if (recording) {
            buffer[count] = .recording;
            count += 1;
        }
        buffer[count] = .overflow;
        count += 1;
    } else {
        buffer[count] = if (recording) .recording else .record;
        count += 1;
        buffer[count] = .snapshot;
        count += 1;
        if (self.snapshot_naming and state != .stopped) {
            buffer[count] = .name_field;
            count += 1;
        }
        buffer[count] = .load;
        count += 1;
        buffer[count] = .perf;
        count += 1;
    }
    buffer[count] = .separator;
    count += 1;
    buffer[count] = .inspect;
    count += 1;
    return buffer[0..count];
}

/// The wall clock in Unix seconds: how old each copy's last checkpoint is.
fn unixNow(self: *const PreviewPane) i64 {
    return std.Io.Timestamp.now(self.scene.session.io, .real).toSeconds();
}

pub fn drawDivider(src: std.builtin.SourceLocation, index: usize) void {
    const theme = ds.tokens.current;
    // ⚠ No margin: the row's gap is the spacing between controls, and a
    // margin on a 1 px box reads to `ui_lint.elided` as "wants 9, has 1" —
    // dvui's capture has no margin in it, so the rule estimates it from the
    // vertical axis, where this box has none.
    var divider = dvui.box(src, .{}, .{
        .id_extra = index,
        // 12, not 14 or 16: a divider centred in a 28 px row lands on a
        // HALF physical pixel unless its height and the row's share their
        // parity (49 − 21 is even; 49 − 28 is not), and 12 is the one value
        // on the 4 px grid that works at 1.0, 1.75 and 2.0 alike.
        .min_size_content = .{ .w = ds.hairline(dvui.windowNaturalScale()), .h = 12 },
        .gravity_y = 0.5,
        .background = true,
        .color_fill = .{ .color = theme.border },
    });
    divider.deinit();
}
