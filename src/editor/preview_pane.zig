//! Right pane: the engine's offscreen frame shown as a dvui image, the auto-hiding
//! overlay (Play / Pause / Stop, camera toggle, screenshot, FPS), the status strip
//! and the log drawer. Play / Pause / Stop and the screenshot go through the
//! session's ops, so the buttons and the agent's tools share one implementation.
//!
//! Flow per frame (see `game.runEditor`): the layout-settle pass records the
//! pane's content rect and handles input here; `renderScene` then sizes the target
//! to that rect (re-created after a short debounce so a window drag does not churn
//! textures) and renders; the visible pass draws the texture at the same rect.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const motion = @import("motion.zig");
const sdl3 = @import("sdl3");
const wgpu = @import("wgpu");
const gpu_errors = @import("../gpu/gpu_errors.zig");
const api = @import("../ops/api.zig");
const picture_errors = @import("../ops/picture_errors.zig");
const log_buffer = @import("../ops/log_buffer.zig");
const Session = @import("../ops/ops.zig").Session;

/// The size Shift+F11 captures at (docs/RENDERING.md → "Capture"): 4K, full
/// resolution, never scaled.
pub const photo_width: u32 = 3840;
pub const photo_height: u32 = 2160;
const preview_scene = @import("preview_scene.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const frame_costs = @import("../gpu/frame_costs.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const input_map = @import("../runtime/input_map.zig");
const local_players = @import("../runtime/local_players.zig");
const sdl_keys = @import("../runtime/sdl_keys.zig");
const gizmo_mod = @import("gizmo.zig");
const screen_edit = @import("screen_edit.zig");
const screen_layout = @import("../ui/layout.zig");
const shortcuts = @import("shortcuts.zig");
const keyboard_focus = @import("keyboard_focus.zig");
const editor_settings = @import("../project/editor_settings.zig");
const camera_sheet_mod = @import("camera_sheet.zig");
const prefabs_sheet_mod = @import("prefabs_sheet.zig");
const prefab_mod = @import("../scene/prefab.zig");
const bench = @import("../harness/bench.zig");
const recorder_mod = @import("recorder.zig");
const time_controls = @import("../ops/time_controls.zig");
const console_mod = @import("console.zig");
const follow_scroll = @import("follow_scroll.zig");
const pointer_lock = @import("pointer_lock.zig");
const frame_readout = @import("frame_readout.zig");
const harness_cards = @import("harness_cards.zig");
const perf_overlay_mod = @import("perf_overlay.zig");
const asset_drop = @import("asset_drop.zig");
const model_bounds = @import("../assets/model_bounds.zig");
const assets_sheet_mod = @import("assets_sheet.zig");
const input_sheet_mod = @import("input_sheet.zig");
const settings_sheet_mod = @import("settings_sheet.zig");
const features_sheet_mod = @import("features_sheet.zig");
const glass_capture = @import("glass_capture.zig");
const theme_sheet_mod = @import("theme_sheet.zig");
const style_sheet_mod = @import("style_sheet.zig");
const sound_sheet_mod = @import("sound_sheet.zig");
const state_graph_sheet_mod = @import("state_graph_sheet.zig");
const screens_sheet_mod = @import("screens_sheet.zig");
const upgrade_card_mod = @import("upgrade_card.zig");
const scenes_sheet_mod = @import("scenes_sheet.zig");
const publish_sheet_mod = @import("publish_sheet.zig");
const lane_views_mod = @import("lane_views.zig");
const merge_sheet_mod = @import("merge_sheet.zig");
const settings_mod = @import("settings.zig");
const overlay_mod = @import("../gpu/overlay_pipeline.zig");
const debug_menu = @import("debug_menu.zig");
const search_field = @import("search_field.zig");
const debug_draw = @import("../debug_draw/debug_draw.zig");
const debug_draw_file = @import("../project/debug_draw_file.zig");
const serialization = @import("../scene/serialization.zig");
const field_access = @import("../ecs/field_access.zig");
// **The one door to composed transforms** (docs/RENDERING.md → "Hierarchy:
// locals in the file, worlds in the frame"). Nothing in the editor reads a
// `Transform` component and treats it as a world value.
const world_matrices = @import("../scene/world_matrices.zig");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const history = @import("../history/history.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const context_mod = @import("context.zig");
const Context = context_mod.Context;
const Selection = context_mod.Selection;

const PreviewScene = preview_scene.PreviewScene;
const FlyCamera = preview_scene.FlyCamera;
const InspectDrawer = inspect_drawer.InspectDrawer;
const log = @import("../util/log.zig").scoped(.preview);

/// Overlay stays fully visible this long after the pointer leaves, then fades.
const overlay_linger_seconds: f64 = 1.5;
/// Fade duration after the linger (pointer gone for ~2 s in total).
const overlay_fade_seconds: f64 = 0.5;
/// The pane must hold a size this long before the target is re-created.
const resize_debounce_seconds: f64 = 0.12;
pub const drawer_height: f32 = 180;
/// How long a status-strip note stays up.
pub const notice_seconds: f64 = 4.0;
/// The most of the status strip's row a direct-edit notice may take before it
/// elides, so the status line beside it keeps some room.
pub const notice_share: f32 = 0.4;
/// How long a burst of direct edits must be quiet before it is committed. Long
/// enough that five palette clicks in a row are one checkpoint, short enough
/// that a person who stops to look has already been saved.
const checkpoint_quiet_seconds: f64 = 0.7;
/// Longest status-strip note.
pub const notice_bytes: usize = context_mod.DirectEdits.caption_bytes;
/// The `F1` sheet: how wide it is, how much of that the chord column takes, and
/// the scroll bar the rows must not run under.
///
/// 720 and 190 rather than 560 and 150, because BOTH columns were clipping and
/// only the right one was noticed: measured with the real fonts in a real frame
/// (`field_edit_tests.zig`), the widest chord needs 182 logical pixels and the
/// widest description 300-odd at 10 px — 452 at the body's 13, which the 680
/// this was cut off at the end of — and a cheat sheet whose columns end in `…`
/// is not one. The scroll bar is subtracted because dvui draws it OVER the
/// content, not beside it.
pub const shortcut_sheet_width: f32 = 720;
pub const shortcut_key_width: f32 = 190;
pub const shortcut_scrollbar_width: f32 = 16;
/// Longest scene path `Ctrl+S` copies onto the stack before saving.
pub const scene_path_bytes: usize = 512;
/// A `Ctrl + drag` shorter than this is a click that missed, not a box select.
/// How far a Ctrl-drag must travel before it is a box select rather than a
/// click that missed a gizmo handle. **The same number a click uses**
/// (`inspect_drawer.click_slop`), so a press-and-release is exactly one of the
/// two and never both.
const box_select_slop: f32 = inspect_drawer.click_slop;

/// True once a Ctrl-drag has travelled far enough to be a box select rather
/// than a click that happened to miss a gizmo handle. The marquee appears at
/// the same moment the gesture becomes one, so nothing is ever cleared without
/// a rectangle having been on screen to say so.
/// Whether a pointer position belongs to the 3D scene: inside the viewport and
/// **not over the overlay bar**. The bar is a solid hit target — a click in the
/// gap between two of its buttons used to fall straight through and pick
/// whatever the pane was drawing behind it. Same rule as the drawer's
/// footprint (`viewportRect`), and for the same reason: `.handled` only covers
/// the events a widget bothers to claim.
pub fn scenePoint(viewport: dvui.Rect.Physical, bar: ?dvui.Rect.Physical, point: dvui.Point.Physical) bool {
    if (!viewport.contains(point)) return false;
    if (bar) |chrome| {
        if (chrome.contains(point)) return false;
    }
    return true;
}

pub fn boxTravelled(origin: dvui.Point.Physical, current: dvui.Point.Physical) bool {
    const dx = current.x - origin.x;
    const dy = current.y - origin.y;
    return @abs(dx) + @abs(dy) > box_select_slop;
}

/// What the status strip says after `Ctrl+S`. Its own function so a test can
/// assert the strip names the REAL file: it used to read `Saved UUUU…` when the
/// path it was formatting had just been freed by the op it called
/// (`ops.rememberScenePath`, gate run 2026-09-04).
pub fn savedNotice(buffer: []u8, path: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "Saved {s}", .{path}) catch "Saved";
}
/// Longest `Transform` partial update the gizmo writes, comfortably over the
/// three vectors it can contain.
const transform_json_bytes: usize = 224;
/// Longest snapshot name the inline field takes (`snapshots/<name>.json`).
pub const snapshot_name_bytes: usize = 48;
/// Snapshots the Load sheet lists. A project with more has older ones cut off,
/// which is a listing, not a loss: `load_snapshot <name>` still reaches them.
pub const max_snapshot_rows: usize = 128;
/// The perf line's fixed buffer — formatted once every
/// `harness_cards.perf_interval_frames` simulated frames, never per frame.
const perf_bytes: usize = 96;
/// **The scene switcher** at the bar's left: a scene icon, the scene's name
/// and a chevron, on a ghost button. Its padding on each side and the gap
/// between its three parts, in logical pixels.
pub const switcher_padding: f32 = 6;
pub const switcher_gap: f32 = 4;
/// What the switcher takes besides the name at `scale`: its padding, the two
/// icons (`icon_sm`) and the two gaps, each on whole physical pixels the way
/// `drawSceneSwitcher` lays them out (6 px of padding is 10.5 at 175 %, drawn
/// as 11: counted as 10.5, the name lost the pixel and ended in "…").
pub fn switcherChrome(scale: f32) f32 {
    const pad = layout.snapAt(switcher_padding, scale);
    const gap = layout.snapAt(switcher_gap, scale);
    return 2 * pad + 2 * ds.tokens.current.icon_sm + 2 * gap;
}
/// **The widest the switcher may be**, in logical pixels: a name is a label,
/// not a column, and past 180 pixels of it the chips beside it earn more.
fn titleMaxWidth(scale: f32) f32 {
    return switcherChrome(scale) + 180;
}
/// …and the narrowest it draws its name at: about six letters. Narrower, it
/// is its two icons alone (`titleIconWidth`), never a stub and a `…`; the
/// tooltip names the scene at every width.
pub fn titleMinWidth(scale: f32) f32 {
    return switcherChrome(scale) + 44;
}
/// The switcher with no name: the scene icon and the chevron.
fn titleIconWidth(scale: f32) f32 {
    return 2 * layout.snapAt(switcher_padding, scale) + 2 * ds.tokens.current.icon_sm + layout.snapAt(switcher_gap, scale);
}
/// Longest selection the bar's pill spells out. A 64-byte entity name would
/// otherwise be a 400 px pill, and the chips centre in what is left of the row.
pub const selection_pill_max_chars: usize = 22;

// ─── The tool bar ───────────────────────────

/// One slot of the tool bar above the picture. The bar is described as a LIST
/// because the same list is measured (`toolbarWidth`, to decide whether the
/// secondary group still fits) and then filled, so the two can never disagree
/// and lose a chip off the end (`toolbarPlan`).
pub const Tool = enum {
    play,
    /// While lanes exist: which copy Play opens, in a window of its own.
    play_copy,
    /// While lanes exist (and the bar is wide): Merge…, the merge sheet for
    /// the copy Play's list picked.
    merge,
    pause,
    stop,
    /// One fixed step (pausing first) — the time controls' own button.
    step,
    /// The speed, and the menu behind it: slow motion, fast-forward, pause on
    /// error, play from here, restart from the last checkpoint.
    speed,
    move,
    rotate,
    scale,
    /// World / local axes.
    space,
    /// The game's camera or the editor's.
    camera,
    hud,
    /// Debug draw: the bug chip that opens the layer menu.
    debug,
    screenshot,
    record,
    /// Record while one runs: red, with its time, in every tier of the bar.
    recording,
    snapshot,
    /// The inline "name this snapshot" field, only while it is open.
    name_field,
    load,
    /// The perf overlay (`F3`).
    perf,
    /// The `⋯` that holds the harness group in a narrow pane.
    overflow,
    inspect,
    /// A hairline between groups, not a control.
    separator,

    /// The slot's logical width. Everything but the separator and the name
    /// field is one `ds.chip` square.
    pub fn width(self: Tool, scale: f32) f32 {
        return switch (self) {
            .separator => ds.hairline(scale),
            .name_field => snapshot_field_width,
            .play_copy => lane_views_mod.play_pick_width,
            .recording => layout.snapAt(preview_recording.recording_slot_width, scale),
            else => ds.tokens.current.chrome_chip_size,
        };
    }

    /// **The name a test presses this slot by** (`dvui.tagGet`), or null for
    /// the two slots that are not a chip.
    ///
    /// The gates used to aim at Play and Stop with arithmetic off the bar's
    /// left edge — `bar.x + border + gap + 14`, plus a sweep for the slop.
    /// That only worked while Play was the first thing in the bar; the row has
    /// a scene title at its left now and the chips are centred in what is
    /// left, so a coordinate is a guess about a layout and a tag is a
    /// question about a control (docs/TESTING.md).
    pub fn tagName(self: Tool) ?[]const u8 {
        return switch (self) {
            .play => "preview-tool-play",
            .play_copy => lane_views_mod.play_pick_tag,
            .merge => "preview-tool-merge",
            .pause => "preview-tool-pause",
            .stop => "preview-tool-stop",
            .step => "preview-tool-step",
            .speed => "preview-tool-speed",
            .move => "preview-tool-move",
            .rotate => "preview-tool-rotate",
            .scale => "preview-tool-scale",
            .space => "preview-tool-space",
            .camera => "preview-tool-camera",
            .hud => "preview-tool-hud",
            .debug => "preview-tool-debug",
            .screenshot => "preview-tool-screenshot",
            .record => "preview-tool-record",
            // Record's own name, one control: pressed where it was, it starts
            // and stops (`preview_recording.drawRecordingChip`).
            .recording => null,
            .snapshot => "preview-tool-snapshot",
            .load => "preview-tool-load",
            .perf => "preview-tool-perf",
            .overflow => "preview-tool-overflow",
            .inspect => "preview-tool-inspect",
            .separator, .name_field => null,
        };
    }
};

/// Room for the longest plan `toolbarPlan` can build (25 slots today: lanes' Play
/// list and Merge chip, and the snapshot's name field).
pub const max_tools: usize = 28;
/// The inline snapshot-name field's width, including its confirm button.
const snapshot_field_width: f32 = 150 + 4 + layout.control_height;
/// The `⋯` sheet under the bar.
pub const overflow_menu_width: f32 = 260;
/// dvui's `LabelWidget.defaults.padding` — a flat 6 px a side, which is part of
/// every `ds.pill`'s width and therefore of `pillWidth`.
const label_padding: f32 = 6;

/// Tags for the chrome, so a test finds a control by NAME rather than by a
/// coordinate that a look change moves (docs/TESTING.md).
pub const toolbar_tag = "preview-toolbar";
/// The scene's name at the bar's left.
pub const scene_title_tag = "preview-scene-title";
/// The "Esc releases the mouse" pill, up while a game holds the pointer.
pub const lock_hint_tag = "preview.lock-hint";
/// What is selected, at the bar's right.
pub const selection_pill_tag = "preview-selection-pill";

/// **A glass panel's own two edges**, in logical pixels: what a caller sizing
/// one has to add to the content it means to hold.
///
/// ⚠ It is `ds.thinLine`, not `ds.hairline`. A glass edge is DECORATION — the
/// design system draws it exactly one physical pixel wide at every scale
/// (dvui-ds `70bba41`) — while `hairline` rounds UP for structure and is two
/// physical pixels at 175 %. Modelling the panel with the structural number
/// over-reserved two physical pixels of height: the tool bar came out 51
/// physical px around a 49 px chip, the chips sat at the top of it, and every
/// one of the fourteen reported `row_centre` at 1.75.
pub fn glassEdges(scale: f32) f32 {
    return 2 * ds.thinLine(scale);
}

/// **The chip strip's width**: every slot and the gaps between them. The row
/// around it owns its own padding, so this is what the strip needs and nothing
/// else — which is the number `planBar` weighs the title and the pill against.
pub fn toolbarWidth(slots: []const Tool, scale: f32) f32 {
    const theme = ds.tokens.current;
    const gap = layout.snapAt(theme.space_2xs, scale);
    var total: f32 = 0;
    for (slots, 0..) |slot, index| {
        if (index > 0) total += gap;
        total += slot.width(scale);
    }
    return total;
}

/// **The bar's drawn height**: `chrome_toolbar_height` of row plus the hairline
/// under it — the same construction the title bar uses, and the reason the
/// picture below starts on a whole physical pixel at every scale.
pub fn barHeight(scale: f32) f32 {
    const theme = ds.tokens.current;
    return layout.snapAt(theme.chrome_toolbar_height, scale) + ds.hairline(scale);
}

/// What `planBar` is given: the room the row has and what wants to sit in it,
/// all in logical pixels.
pub const BarRoom = struct {
    /// The row's content width (its padding already taken off).
    room: f32,
    /// The scene title at its natural width.
    title: f32,
    /// The selection pill, or 0 when nothing is selected.
    pill: f32,
    /// The chip strip with the secondary group spelled out…
    chips_wide: f32,
    /// …and with it collapsed into one `⋯`…
    chips_narrow: f32,
    /// …and, when even that does not fit, with Speed, the axes and the camera
    /// folded in too (Phase 16: an interface size of 125 % on a 175 % display
    /// puts the default window at the shell's minimum, a 317-logical-pixel
    /// picture the narrow strip's 368 pixels did not fit — its last chips,
    /// Inspect among them, were simply not drawn). 0: no such tier.
    chips_compact: f32 = 0,
    /// The row's gap between children.
    gap: f32,
    /// Physical pixels per logical one, so the plan's own lengths land on whole
    /// pixels (see `BarPlan.lead`).
    scale: f32 = 1,
};

/// Which of the tool bar's three strips `toolbarPlan` lays out.
pub const BarTier = enum { wide, narrow, compact };

/// What the bar can afford this frame, and where it puts it.
pub const BarPlan = struct {
    /// The secondary group is collapsed into `⋯`.
    narrow: bool = false,
    /// …and Speed, the axes and the camera with it (`BarRoom.chips_compact`).
    compact: bool = false,
    /// Room the scene switcher gets; 0 means it is not drawn at all.
    title_width: f32 = 0,
    /// The switcher spells the scene's name; false, it is its icons alone.
    title_name: bool = false,
    /// The selection pill is drawn.
    show_pill: bool = false,
    /// The room reserved for it, rounded UP to a whole physical pixel so the
    /// pill cannot overflow what the row set aside for it.
    pill_width: f32 = 0,
    /// No leading spacer: controls follow the title, or start at the preview
    /// inset when it is hidden. Spare room belongs after the controls.
    lead: f32 = 0,
    trail: f32 = 0,
};

/// A length rounded UP to the next whole physical pixel, given the scale. Used
/// for the room a control is ALLOTTED, where rounding down would let it spill
/// out of what the row set aside.
fn snapUpAt(logical: f32, scale: f32) f32 {
    if (!std.math.isFinite(logical) or !std.math.isFinite(scale) or !(scale > 0)) return logical;
    // A length already on a pixel stays there: 228.00001 is 228, not 229.
    return @ceil(logical * scale - 1e-3) / scale;
}

/// The room a bar needs: the strip, its trailing spacer,
/// whichever of the title and the pill are present, and one gap
/// between each pair.
fn barNeeds(title: f32, pill: f32, chips: f32, gap: f32) f32 {
    var children: f32 = 2;
    var total = chips;
    if (title > 0) {
        total += title;
        children += 1;
    }
    if (pill > 0) {
        total += pill;
        children += 1;
    }
    return total + (children - 1) * gap;
}

/// **The narrow ladder**: what gives way as the bar narrows, in order.
///
/// 1. The least-used chips fold into `⋯` (the narrow strip).
/// 2. The selection pill goes: a readout, not a control.
/// 3. Speed, the axes and the camera fold in too (the compact strip).
/// 4. Only then does the scene switcher's name shorten, never below
///    `titleMinWidth`; under that the switcher is its icon and chevron,
///    and under THAT (the shell's narrowest preview) it goes.
///
/// The scene's name is what the bar is about, so it is the last thing to be
/// squeezed: a name cut to "ma…" said nothing, and the chips it made room
/// for were the ones nobody reaches for.
///
/// It is deliberately monotone: nothing that has yielded comes back at a
/// narrower width, so the bar cannot flicker between two arrangements while a
/// window is dragged. Pure arithmetic, so `chrome_tests.zig` asserts the whole
/// ladder without a frame.
pub fn planBar(room: BarRoom) BarPlan {
    // On whole pixels from the start, rounded up, so every rung below is
    // decided on the width the name is really given.
    const title_full = if (room.title > 0) snapUpAt(@min(room.title, titleMaxWidth(room.scale)), room.scale) else 0;
    var pill = room.pill;
    const narrow = barNeeds(title_full, pill, room.chips_wide, room.gap) > room.room;
    var strip = if (narrow) room.chips_narrow else room.chips_wide;
    if (barNeeds(title_full, pill, strip, room.gap) > room.room) pill = 0;
    const compact = narrow and room.chips_compact > 0 and barNeeds(title_full, pill, strip, room.gap) > room.room;
    if (compact) strip = room.chips_compact;
    var title = title_full;
    var title_name = title > 0;
    if (title > 0 and barNeeds(title, pill, strip, room.gap) > room.room) {
        // Adding the switcher costs itself plus one more gap.
        const without = barNeeds(0, pill, strip, room.gap);
        title = @max(0, room.room - without - room.gap);
        if (title < titleMinWidth(room.scale)) {
            title_name = false;
            title = if (title >= titleIconWidth(room.scale)) titleIconWidth(room.scale) else 0;
        }
    }

    // Every length the row lays out with, on a whole physical pixel.
    var plan: BarPlan = .{ .narrow = narrow, .compact = compact, .show_pill = pill > 0, .title_name = title_name and title > 0 };
    // A shortened name gives up the part pixel, so the row never overflows.
    if (title > 0) plan.title_width = if (title >= title_full) title else @floor(title * room.scale + 1e-3) / room.scale;
    if (pill > 0) plan.pill_width = snapUpAt(pill + 1, room.scale);
    var children: f32 = 2;
    if (plan.title_width > 0) children += 1;
    if (plan.pill_width > 0) children += 1;
    const spare = @max(0, room.room - plan.title_width - plan.pill_width - strip - (children - 1) * room.gap);
    plan.trail = layout.snapAt(spare, room.scale);
    return plan;
}

/// **The width a `ds.pill` comes out**, so a floating row of them can be given
/// a rect before it is drawn.
///
/// ⚠ It re-derives the design system's own arithmetic — `pillMetrics` is not
/// exported from `ds.zig` — plus dvui's flat 6 px label padding. The lint's
/// `contained` rule over the status row is what keeps the copy honest: a pill
/// wider than the panel it was sized for is a finding, not a silent clip.
/// **A sheet centred over the picture**, at most `width` x `height` logical
/// pixels and never wider or taller than the picture itself. A `ds.glass`
/// panel floats in its own subwindow and is GIVEN its rect, so unlike the
/// self-sizing box it replaces it has to be placed rather than gravitated.
/// Tags on the two sheets the preview floats over the picture, so a test can
/// read their rects back and check they clear the drawer.
pub const shortcut_sheet_tag = "preview-shortcut-sheet";
/// The F1 sheet's "Take the tour" button (`tour.zig`).
pub const shortcut_tour_tag = "preview-shortcut-tour";
/// Beside it: the sheet "What zigame can do".
pub const shortcut_features_tag = "preview-shortcut-features";
/// The first key on that sheet: what the tour points at there.
pub const shortcut_first_key_tag = "preview-shortcut-first-key";
/// The search over the keys, and its clear button.
pub const shortcut_search_tag = "preview-shortcut-search";
pub const shortcut_search_clear_tag = "preview-shortcut-search-clear";
/// The engine's name and version in the F1 sheet's header.
pub const version_caption_tag = "preview-shortcut-version";
/// What that caption says: `zigame 1.0.0`, from `version.zig`.
pub const version_caption = @import("../version.zig").caption;
pub const snapshot_sheet_tag = "preview-snapshot-sheet";
/// The Load-snapshot sheet's FIRST row, so a test presses a real row by name.
pub const snapshot_row_tag = "preview-snapshot-row";

// ─── The time menu ──────────────────────

/// The menu the Speed chip opens.
pub const time_menu_tag = "preview-time-menu";
/// One button per `time_controls.presets` speed, in the same order.
pub const speed_tags = [_][]const u8{ "preview-speed-0.25", "preview-speed-0.5", "preview-speed-1", "preview-speed-2", "preview-speed-4" };
/// The menu's three rows under the speeds.
pub const pause_on_error_tag = "preview-time-pause-on-error";
pub const play_here_tag = "preview-time-play-here";
pub const restart_tag = "preview-time-restart";
/// The `⋯` menu's Step row: where the Step chip goes in a narrow pane.
pub const overflow_step_tag = "preview-overflow-step";
/// The `⋯` menu's Load-snapshot row: the Load chip of a narrow pane.
pub const overflow_load_tag = "preview-overflow-load";
/// The search over the `⋯` menu, once it has more than ten rows, and its clear
/// button.
pub const overflow_search_tag = "preview-overflow-search";
pub const overflow_search_clear_tag = "preview-overflow-search-clear";
/// The time menu's width: five speed buttons that never elide their `0.25×`.
pub const time_menu_width: f32 = 300;

comptime {
    std.debug.assert(speed_tags.len == time_controls.presets.len);
}

/// The pill that says what a hovering file will do.
pub const drop_pill_tag = "preview-drop-pill";
/// The "preparing preview…" line, drawn IN the picture's place until the render
/// target exists. Tagged so `chrome_tests.zig` can tell the picture's own
/// stand-in from a piece of chrome drawn over the picture.
pub const placeholder_tag = "preview-placeholder";

/// Centre a sheet in `free` — the part of the picture nothing is docked over
/// (`ds.previewFrame().reserve`), never the whole picture.
/// **What the mixer has on**, for the status strip's pill.
///
/// ⚠ Named, not anonymous: two `return`s of the same anonymous struct declare
/// two unrelated types on this Zig master, so a function that answers from more
/// than one place has to name what it answers with.
pub const NowPlaying = struct {
    /// The loudest track, or empty for a one-shot with no name worth showing.
    track: []const u8,
};

/// The tag the "something is playing" pill carries.
pub const sound_pill_tag = "sound-pill";
/// The tag the network pill carries while a match is hosted or joined
/// (docs/NETWORKING.md → "The doors").
pub const net_pill_tag = "net-pill";
/// The tag the status strip's `logs` toggle carries.
pub const logs_toggle_tag = "preview.logs";
/// The tag the status line carries while it counts errors: a click opens the
/// log drawer on this run's errors (`PreviewPane.LogView.run_errors`).
pub const errors_tag = "preview.errors";
/// The tag of the drawer's "all lines" button, back from this run's errors to
/// the whole log.
pub const log_all_tag = "preview.log-all";
/// The tag of the scrim under the merge sheet, over the whole lane grid.
pub const merge_scrim_tag = "merge-scrim";
/// The tag of the log drawer's list of lines (where a wheel scrolls it).
pub const log_list_tag = "preview.log-list";
/// The tag of "Jump to latest", shown while the log is scrolled up from its end.
pub const log_latest_tag = "preview.log-latest";

pub fn sheetRect(free: dvui.Rect, width: f32, height: f32) dvui.Rect {
    const scale = dvui.windowNaturalScale();
    const margin = layout.snapAt(ds.tokens.current.space_md, scale);
    const across = @min(width, @max(0, free.w - 2 * margin));
    const down = @min(height, @max(0, free.h - 2 * margin));
    return .{
        .x = layout.snapAt(free.x + (free.w - across) / 2, scale),
        .y = layout.snapAt(free.y + (free.h - down) / 2, scale),
        .w = across,
        .h = down,
    };
}

/// What a sheet as tall as what is in it is sized by (`fittedSheetRect`).
pub const Fitted = struct {
    /// The panel's own tag.
    tag: []const u8,
    /// The tag of the list in it, for a sheet that keeps the list in a box of
    /// `layout.list_viewport`. Without one, the rows under a list are placed
    /// first, from the bottom (`gravity_y = 1`), so that a list too long for
    /// `most` pushes nothing out.
    list: ?[]const u8 = null,
    width: f32,
    /// It never gets taller than this, nor than the window: the list scrolls.
    most: f32 = dvui.max_float_safe,
    /// It stays as tall as it was, whatever is in it: a search narrows its list,
    /// and nothing jumps while somebody types.
    still: bool = false,
};

/// What `fittedSheetRect` gave a sheet in the last frame.
const Placed = struct {
    height: f32,
    /// Its top, from the top of the room it was given, and that room's height.
    top: f32,
    room: f32,
};

/// `sheetRect` for a sheet as tall as what is in it: the height its panel, and
/// the list in it, asked for in the last frame. It opens in the middle; from
/// then on its top stays where it is while there is room under it, so what was
/// clicked stays under the pointer. One on its way out keeps the height it had:
/// the frame that closes it is cut short.
pub fn fittedSheetRect(free: dvui.Rect, fitted: Fitted) dvui.Rect {
    const key = motion.id("fitted-sheet").update(fitted.tag);
    const placed = dvui.dataGet(null, key, "placed", Placed);
    const asked = heightFor(fitted) orelse {
        // Nothing is known of it yet: measured out of sight, and in its place from the next pass on.
        var hidden = sheetRect(free, fitted.width, layout.control_height);
        hidden.y -= 2 * (free.y + free.h);
        return hidden;
    };
    const height = if (placed != null and (fitted.still or ds.anim.inert())) placed.?.height else asked;
    var rect = sheetRect(free, fitted.width, height);
    if (placed) |last| if (last.room == free.h) {
        const margin = layout.snap(ds.tokens.current.space_md);
        rect.y = @max(free.y + margin, @min(free.y + last.top, free.y + free.h - margin - rect.h));
    };
    dvui.dataSet(null, key, "placed", Placed{ .height = height, .top = rect.y - free.y, .room = free.h });
    return rect;
}

fn heightFor(fitted: Fitted) ?f32 {
    const panel = heightAsked(fitted.tag) orelse return null;
    const list = if (fitted.list) |tag| heightAsked(tag) orelse 0 else 0;
    return @min(fitted.most, panel + @max(0, list - layout.list_viewport));
}

/// The height the widget tagged `tag` asked for in the last frame.
pub fn heightAsked(tag: []const u8) ?f32 {
    const last = dvui.tagGet(tag) orelse return null;
    const asked = dvui.minSizeGet(last.id) orelse return null;
    return asked.h;
}

/// **The scene switcher at its natural width**: the name in the face it is
/// drawn in, plus the switcher's padding, icons and gaps. What `planBar`
/// starts from before the ladder takes any of it away.
pub fn titleWidth(text: []const u8) f32 {
    const theme = ds.tokens.current;
    return ds.fontMedium(theme.font_size_md).textSize(text).w + switcherChrome(dvui.windowNaturalScale());
}

pub fn pillWidth(text: []const u8, mono: bool, with_icon: bool, scale: f32) f32 {
    const theme = ds.tokens.current;
    const face = if (mono) ds.fontMonoMedium(theme.font_size_sm) else ds.fontMedium(theme.font_size_md);
    var total = face.textSize(text).w + 2 * label_padding + 2 * layout.snapAt(theme.space_md, scale);
    if (with_icon) total += theme.icon_sm + layout.snapAt(theme.space_xs, scale);
    return total;
}
/// The commit-subject prefix every checkpoint made by a **direct edit** (a
/// gizmo drag, a delete, a duplicate, a drop, the Keep card) must carry, so the
/// history model can tell a person's edit from an agent's turn
/// (docs/HISTORY.md). Taken from `history.prefix`, never retyped — see
/// `PreviewPane.checkpoint` for why it is not written yet.
pub const direct_edit_prefix = history.prefix.direct_edit;
const preview_input = @import("preview_input.zig");
const preview_gizmo = @import("preview_gizmo.zig");
const preview_drop = @import("preview_drop.zig");
const preview_copies = @import("preview_copies.zig");
const preview_sheets = @import("preview_sheets.zig");
const preview_commands = @import("preview_commands.zig");
const preview_play = @import("preview_play.zig");
const preview_recording = @import("preview_recording.zig");
const recordings_mod = @import("recordings.zig");
const preview_toolbar = @import("preview_toolbar.zig");
const preview_status = @import("preview_status.zig");
const tour_steps = @import("tour_steps.zig");

/// Every file the preview pane's code lives in: this one and the siblings its methods
/// moved to. What a test means by "drawn by this pane" when it filters widgets or
/// lint findings by their `src_file`.
pub const source_files = [_][]const u8{
    "preview_pane.zig",
    "preview_input.zig",
    "preview_gizmo.zig",
    "preview_drop.zig",
    "preview_copies.zig",
    "preview_sheets.zig",
    "preview_commands.zig",
    "preview_play.zig",
    "preview_recording.zig",
    "recording_card.zig",
    "preview_toolbar.zig",
    "preview_status.zig",
    "help_menu.zig",
    "search_field.zig",
};

/// Whether `src_file` (a widget's or a lint finding's) is one of `source_files`.
pub fn ownsSourceFile(src_file: []const u8) bool {
    for (source_files) |name| {
        if (std.mem.endsWith(u8, src_file, name)) return true;
    }
    return false;
}

/// One row of the Load-snapshot sheet, copied out of `api.SnapshotSummary` so
/// the sheet owns no allocation and the op's result is freed immediately.
/// A file that could not be read is LISTED with its reason and not offered:
/// the point of the sheet is to see what is there.
pub const SnapshotRow = struct {
    name: [snapshot_name_bytes]u8 = @splat(0),
    name_len: usize = 0,
    /// "scenes/main.json · frame 412", or the reason it is unreadable.
    detail: [96]u8 = @splat(0),
    detail_len: usize = 0,
    /// The header did not parse: the row is shown, greyed, and does nothing.
    broken: bool = false,

    pub fn nameText(self: *const SnapshotRow) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn detailText(self: *const SnapshotRow) []const u8 {
        return self.detail[0..self.detail_len];
    }
};

/// What a finished recording leaves for the chat pane's card: how much was
/// captured and where it went (`Shell.update` takes it once, the same way it
/// takes the Keep offer).
pub const RecordingOffer = struct {
    /// Project-relative `.replay` path; owned by the pane until it is taken.
    path: []u8,
    frames: u64,
    rows: usize,
};

pub const PreviewPane = struct {
    /// What the log drawer lists (`log_view`).
    pub const LogView = enum { all, run_errors };

    allocator: std.mem.Allocator,
    scene: PreviewScene,
    renderer: *dvui.render_backend,
    /// The last screenshot the button wrote (owned), and a counter the shell
    /// watches to hand the path to the chat pane's context block.
    last_screenshot: ?[]u8 = null,
    screenshot_seq: u32 = 0,
    /// The target wrapped for dvui; re-wrapped whenever the target is re-created.
    texture: ?dvui.Texture = null,
    /// Content rect from the latest layout pass, physical pixels.
    content_rect: ?dvui.Rect.Physical = null,
    wanted_width: u32 = 0,
    wanted_height: u32 = 0,
    wanted_since: f64 = 0,
    hovered: bool = false,
    /// **The picture has the keyboard** (Phase 16):
    /// it is a tab stop, and a keyboard that walked onto it
    /// gets the shortcut table exactly as a pointer over it would — `W`, `F`,
    /// `Delete`, `F1`. Read from the frame's focus when the picture draws.
    picture_focused: bool = false,
    /// Right button held: relative mouse look.
    looking: bool = false,
    last_pointer_seconds: f64 = -100,
    show_logs: bool = false,
    /// What the log drawer lists: the whole log (the `logs` toggle, ``Ctrl+` ``)
    /// or the errors since the last Play or scene reload (a click on the status
    /// line's "N errors").
    log_view: LogView = .all,
    /// Whether the log follows its newest line: only while the person is at
    /// its end (`follow_scroll.zig`).
    log_follow: follow_scroll.Follow = .{},
    /// The strip's fps and ms: one second's mean, rewritten at most twice a
    /// second (`frame_readout.zig`).
    frame_readout: frame_readout.Readout = .{},
    /// **The game has the keyboard** while it plays and the person last turned
    /// to it: play starting, or a press on the picture (`noteGameFocus`).
    game_focused: bool = false,
    /// Whether the session was playing last frame, to see play start.
    was_playing: bool = false,
    /// The pointer, locked for a game that asked (`pointer_lock.zig`).
    pointer_lock: pointer_lock.Lock = .{},
    /// Test seam: the window's focus and relative mode, for a frame with no
    /// OS window. Null in the editor, which asks `Context.window`.
    lock_probe: ?*pointer_lock.Probe = null,
    /// Esc released the pointer: the key is held back from the game until it
    /// comes up, so that press does not also pause or quit it.
    escape_swallowed: bool = false,
    /// The log drawer's console: its input line, history and watch strip
    /// (`console.zig`). `Shell.update` hands
    /// it the chat's `/` commands every frame.
    console: console_mod.Console = .{},
    /// Hot reload feedback: the session's reload count last seen and when, so
    /// the status strip can say "reloaded" for a few seconds.
    seen_reloads: u32 = 0,
    reload_seen_at: f64 = -100,
    /// Keyboard → `zigame.input` while the preview owns the keys (see
    /// `feedScriptInput`); it remembers what it reported so it can release it.
    key_feed: input_map.KeyFeed = .{},
    /// This frame's held keys (a field only to keep it off the frame stack).
    held_keys: input_map.HeldKeys = .{},
    /// The same, and the feeds, for everyone but player 1 at this machine.
    other_players: local_players.OtherPlayers = .{},
    /// Selection + the inspect drawer.
    drawer: InspectDrawer = .{},
    /// A left press inside the 3D viewport (not yet a drag or released), for
    /// the click-vs-drag test; null otherwise.
    click_press_pos: ?dvui.Point.Physical = null,
    /// Double-click bookkeeping: a second click on the same entity within
    /// `inspect_drawer.double_click_seconds`/`double_click_slop` also opens
    /// the drawer.
    last_click_time: f64 = -1000,
    last_click_pos: dvui.Point.Physical = .{ .x = 0, .y = 0 },
    last_click_entity: ?api.Entity = null,

    // ─── Direct manipulation ────────────

    /// Mode, space, hover and the live drag (`editor/gizmo.zig` — pure).
    gizmo: gizmo_mod.Gizmo = .{},
    screen_nodes: std.ArrayList(screen_layout.Node) = .empty,
    screen_drag: ?screen_edit.Drag = null,
    game_taps: input_map.HostInput = .{},
    game_input_frame: u64 = std.math.maxInt(u64),
    /// The mouse's motion no step of the game has had, and how many this frame
    /// runs.
    game_look: input_map.Look = .{},
    game_steps: u32 = 1,
    /// What the keyboard and the controllers hold, borrowed from a test; null
    /// polls the real devices (`sdl_keys.collectHeld`). A person's key is down
    /// for several frames and a harness key event for one, so a test that
    /// holds Esc across frames says so here (the input sheet's `device_input`
    /// is the same seam).
    device_input: ?*const input_map.HostInput = null,
    /// With `device_input`: what players 2 and up hold.
    device_others: ?*const [local_players.max_players - 1]input_map.HostInput = null,
    /// The selection as the editor and the session last AGREED on it, and the
    /// session's `selection_revision` at that moment: what `syncSelection`
    /// compares against to tell who changed it since.
    selection_synced: context_mod.Selection = .{},
    session_selection_revision: u64 = 0,
    /// This frame's gizmo geometry, handed to the renderer as
    /// `WorldRenderer.overlay_batch` and reset every frame. Owned here so the
    /// renderer never allocates.
    overlay: overlay_mod.Batch,
    /// Ctrl was held on the last mouse event: the snapping flag, and what makes
    /// the construction grid appear.
    snapping: bool = false,
    /// The selection's transforms as they were when the drag started, and the
    /// entities they belong to. A drag re-applies its `Delta` to THESE every
    /// frame rather than integrating, so Esc restores exactly and a slow drag
    /// and a fast one over the same path agree.
    drag_entities: [Selection.capacity]api.Entity = @splat(0),
    drag_start: [Selection.capacity]Transform = @splat(.{}),
    drag_count: usize = 0,
    /// The most recent `Delta` of the live drag, for the release's caption.
    drag_delta: ?gizmo_mod.Delta = null,
    /// Box select: where `Ctrl + drag` on empty space started, and where the
    /// pointer is now (both physical pixels, pane-relative handling in
    /// `boxSelect`).
    box_origin: ?dvui.Point.Physical = null,
    box_current: dvui.Point.Physical = .{ .x = 0, .y = 0 },
    /// `Alt + drag` orbits; middle-drag pans. Both take the pointer the same
    /// way the look-drag does.
    orbiting: bool = false,
    panning: bool = false,
    /// Where an orbit turns around: the selection's centroid at the moment the
    /// drag started, or the last one used when nothing is selected.
    orbit_pivot: math.Vec = math.vec3(0, 0, 0),
    /// The last three direct-edit captions, read by the chat pane's turn
    /// context (`Shell.update` copies the pointer, as it does the selection).
    direct_edits: context_mod.DirectEdits = .{},
    /// Play state last frame, so Stop is caught exactly once.
    last_play_state: api.PlayState = .stopped,
    /// Set on that Stop when there is something to offer; `takeKeepOffer`
    /// hands it to the shell, which asks the chat pane to show the card.
    keep_offer: ?u32 = null,
    /// The F1 / `?` shortcut sheet is showing.
    show_shortcuts: bool = false,
    /// What a sheet's button asked the tour for, waiting for the shell, which
    /// owns the tour (`tour.zig`).
    tour_requested: ?tour_steps.Request = null,
    /// Direct edits waiting to become one checkpoint (`PendingCheckpoint`), and
    /// this frame's clock, so every verb can reach it without threading `ctx`
    /// through five call sites.
    pending: PendingCheckpoint = .{},
    now: f64 = 0,
    /// Where the overlay bar is, while it is readable. `scenePoint` keeps
    /// picking and the camera off it, so the gaps BETWEEN its buttons are part
    /// of the bar rather than of the scene behind it. Null while it is faded
    /// out, when there is nothing there to click.
    bar_rect: ?dvui.Rect.Physical = null,

    // ─── The harness on the bar ──

    /// The `.replay` recorder behind the Record toggle (`editor/recorder.zig`).
    recorder: recorder_mod.Recorder = .{},
    /// A finished recording waiting for `Shell.update` to hand it to the chat
    /// pane, which shows the card. Owns `path`.
    recording_offer: ?RecordingOffer = null,
    /// The recordings of this session, their pictures and their videos.
    recordings: recordings_mod.Shelf,
    /// What the notice over the picture says about one (`preview_recording.zig`).
    recording_notice: preview_recording.Notice = .{},
    /// The recording Watch is playing: its notice comes back when that ends.
    watched: ?*recordings_mod.Item = null,
    /// The snapshot name field is open on the overlay bar.
    snapshot_naming: bool = false,
    snapshot_name: [snapshot_name_bytes]u8 = @splat(0),
    /// Whether that field held the keyboard last frame. False is a REQUEST:
    /// the field asks for focus (and selects its text) until dvui says it has
    /// it — the same rule as `/history`'s Save version field.
    snapshot_name_focused: bool = false,
    /// Snapshots taken since the editor opened, for the default name.
    snapshot_index: u32 = 0,
    /// The Speed chip's menu is open.
    show_time_menu: bool = false,
    /// What the preview showed before Play (or Play from here) switched it to
    /// the game's camera; the next Stop puts it back.
    camera_before_play: ?preview_scene.CameraKind = null,
    /// The session's `play_from_here_count` this pane last followed.
    seen_play_from_here: u64 = 0,
    /// `Session.error_trips` as last seen, so a pause on error is answered
    /// (drawer open, row revealed, a note) exactly once.
    seen_error_trips: u32 = 0,
    /// `gpu_errors.count()` as last seen: a new GPU error is a note, once.
    seen_gpu_errors: u32 = 0,
    /// What the steps of the window's frame took (`advanceFrame`).
    stepped_ns: u64 = 0,
    /// The game was playing as they began.
    stepped_play: bool = false,
    /// The tool bar drew its compact tier this frame (`BarPlan.compact`): the
    /// `⋯` menu then carries Speed, the axes and the camera as well.
    bar_compact: bool = false,
    /// The overlay bar's `⋯` menu is open. Only reachable in a narrow pane
    /// (`bar_overflow_width`), and closed again the moment the pane is wide
    /// enough for the buttons themselves.
    show_overflow: bool = false,
    /// The help button's menu is open, and where the button is.
    show_help_menu: bool = false,
    help_anchor: dvui.Rect.Natural = .{},
    /// The last page a press opened in the browser. A test opens none and reads this.
    opened_page: ?[]const u8 = null,
    /// The debug-draw menu is open.
    show_debug_menu: bool = false,
    /// The project's debug-draw layers have been read from its
    /// `.zigame/debug_draw.json` into the session (once).
    debug_draw_loaded: bool = false,
    /// The layers that file holds now, so it is written only when they change.
    debug_draw_saved: debug_draw.Toggles = .{},
    /// The debug-draw menu's rows column, whose last-frame min size sizes the
    /// panel (`debug_menu.columnHeight`).
    debug_menu_column: ?dvui.Id = null,
    /// The Load-snapshot sheet is open, and what `ops.listSnapshots` answered
    /// when it was. One row per file, header only: the name, the scene it came
    /// from, the frame it was taken on — or why it could not be read.
    show_snapshots: bool = false,
    /// **The perf overlay** over the picture (`F3`, the tool bar's chip):
    /// frame time by system against the project's budget.
    perf_overlay: perf_overlay_mod.PerfOverlay = .{},
    snapshot_rows: [max_snapshot_rows]SnapshotRow = @splat(.{}),
    snapshot_row_count: usize = 0,
    /// Snapshots the sheet has no row for: the last line of its list says how many.
    snapshots_left_out: usize = 0,
    /// The searches of the snapshots sheet and of the debug-draw menu.
    snapshot_search: search_field.Search = .{},
    debug_search: search_field.Search = .{},
    shortcut_search: search_field.Search = .{},
    overflow_search: search_field.Search = .{},
    /// **The `/assets` sheet** (docs/ASSETS.md): every file in the project,
    /// with its kind, size, where-used count and thumbnail. Transient, like
    /// every other sheet — it opens on a command and closes on Esc.
    assets: assets_sheet_mod.AssetsSheet = .{},
    /// **The `/input` sheet**: every action, its bindings, and
    /// what each reads right now. Transient, like every other sheet.
    input: input_sheet_mod.InputSheet = .{},
    /// **The `/settings` sheet**: the editor's own preferences and the
    /// project's mix.
    settings_sheet: settings_sheet_mod.SettingsSheet = .{},
    /// "What zigame can do" (`/features`).
    features_sheet: features_sheet_mod.FeaturesSheet = .{},
    /// Words a sheet's button has for the chat box, waiting for the shell.
    words_requested: ?[]const u8 = null,
    /// The Publish sheet built the game since the shell last asked (`takeBuilt`).
    built: bool = false,
    /// Settings → Art tools asked for the chat's Set up Blender card;
    /// the shell takes it (`takeBlenderCardRequest`).
    blender_card_request: bool = false,
    /// Settings → Coding agents → "Sign in again…" asked the chat to sign
    /// the agent in again; the shell takes it (`takeSignInRequest`).
    sign_in_request: bool = false,
    /// … → "Set up" beside an agent: which one the chat brings its setup card
    /// for; the shell takes it (`takeSetUpRequest`).
    set_up_request: ?settings_sheet_mod.Provider = null,
    theme_sheet: theme_sheet_mod.ThemeSheet = .{},
    /// `/style`: every art style as a rendered swatch.
    style_sheet: style_sheet_mod.StyleSheet = .{},
    screens_sheet: screens_sheet_mod.ScreensSheet = .{},
    /// **The `/scenes` sheet**: the scene files, and which are loaded.
    scenes_sheet: scenes_sheet_mod.ScenesSheet = .{},
    /// **The `/camera` sheet**: the nine saved camera views (`Ctrl+1…9`).
    camera_sheet: camera_sheet_mod.CameraSheet = .{},
    /// `/prefabs`.
    prefabs_sheet: prefabs_sheet_mod.PrefabsSheet = .{},
    /// `/sounds`: the sound designer over `make_sound` / `make_music`.
    sound_sheet: sound_sheet_mod.SoundSheet = .{},
    /// `/graph`: a character's animation state machine, lit as it plays.
    state_graph_sheet: state_graph_sheet_mod.StateGraphSheet = .{},
    /// **The `/publish` sheet**: build a release, upload it to itch.io.
    publish_sheet: publish_sheet_mod.PublishSheet = .{},
    /// **The `/upgrade` card**: the project's upgrade, tried on a copy first.
    upgrade_card: upgrade_card_mod.UpgradeCard = .{},
    /// The drop pill and outline are showing a `/prefabs` row dragged over the
    /// picture (not a file from the desktop), so this pane clears them when
    /// the drag ends.
    prefab_drag_shown: bool = false,
    /// The editor's persisted preferences, owned by the shell and handed over
    /// by pointer each frame (the way `chat.direct_edits` is). Null in a test
    /// and before the shell wires it: the Appearance section then changes the
    /// live theme and persists nothing.
    settings_store: ?*settings_mod.Store = null,
    /// The drawer's width has been read from `settings_store` (once).
    drawer_width_loaded: bool = false,

    // ─── The drop target (docs/ASSETS.md) ──────────────────

    /// Where a file drag is hovering, in physical pixels, or null when there
    /// is none. Set by `dropHover`, which the platform backend calls once a
    /// frame with whatever SDL reported.
    drop_point: ?dvui.Point.Physical = null,
    /// **The picture minus the drawer's footprint, as of the last frame.**
    ///
    /// ⚠ `dropHover` and `dropFiles` are called from the frame LOOP, not from
    /// inside a frame — a drop is an SDL event, not a dvui one — so they may
    /// not ask dvui anything: `dvui.windowNaturalScale()` panics with
    /// "current_window was null" outside `Window.begin`/`end`, which is exactly
    /// what the gate caught the first time it ran. The rect is therefore
    /// computed while drawing and read afterwards.
    viewport_rect: ?dvui.Rect.Physical = null,
    /// Photo mode (F11; docs/RENDERING.md → "Capture"): the picture alone.
    photo_mode: bool = false,
    /// Stills `photoCapture` wrote, ever (what a test counts).
    last_photo_capture: u32 = 0,
    /// The sentence the hover pill shows (`asset_drop.hintFor`).
    drop_hint: [asset_drop.max_hint_len]u8 = @splat(0),
    drop_hint_len: usize = 0,
    /// False when the hovering files are ones the engine cannot read: the
    /// hairline stays quiet and the pill says what it does read.
    drop_ok: bool = false,

    /// The perf line and the frame count it was built at: rebuilt every
    /// `harness_cards.perf_interval_frames` simulated frames, into a field, so
    /// the status strip formats nothing and allocates nothing per frame.
    perf_text: [perf_bytes]u8 = @splat(0),
    perf_len: usize = 0,
    perf_frames: u64 = 0,
    perf_warm: bool = false,
    /// The log drawer was opened by clicking the perf line, so it carries the
    /// full per-system table above the log lines.
    show_perf_table: bool = false,
    /// A one-line note in the status strip ("Moved Crate by …", "Redo is not
    /// available yet") and when it was set.
    notice: [notice_bytes]u8 = @splat(0),
    notice_len: usize = 0,
    notice_at: f64 = -100,
    /// The `Session.runs` it was set in: a note ends with its run.
    notice_run: u32 = 0,

    // ─── The glass witness ──────────────────

    /// How many times the STILL picture has changed since the editor opened.
    /// It is the glass panels' witness while the scene is stopped or paused,
    /// so a preview nobody is touching costs next to nothing — and one that is
    /// being orbited, edited or reloaded re-blurs.
    still_revision: u64 = 0,
    /// The value `stillKey` answered last frame; a difference is what bumps
    /// `still_revision`.
    still_key: u64 = 0,

    // ─── Lanes ──────────────────────────────

    /// The main view and one per lane, once the session has lanes to serve
    /// (`session.lanes.workers`); made on the first frame that has them. While
    /// there is no lane the pane draws exactly what it drew before lanes.
    lane_views: ?*lane_views_mod.LaneViews = null,
    /// This frame, the drawer is the focused lane's (`drawLaneEdit`), not main's.
    lane_editing: bool = false,
    /// What opens a copy in its own window (`zigame run <folder>`).
    lane_launcher: ?*lane_views_mod.play.ProcessLauncher = null,
    /// Tried once: a host with no workers, or one whose views could not be made.
    lane_views_tried: bool = false,
    /// The merge sheet and its conflict page, over the lane grid
    /// (`merge_sheet.zig`).
    merge_sheet: merge_sheet_mod.MergeSheet = .{},
    /// How far the scrim under a sheet, and under the merge sheet, was open last
    /// frame: the grid is captured until it is gone.
    sheet_frost: f32 = 0,
    merge_frost: f32 = 0,
    /// The grid's frames, for its capture's witness: a lane plays while the main
    /// view is stopped.
    grid_frames: u64 = 0,

    /// Create the scene over the session; the target is created on the first frame with a size.
    pub fn init(allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, instance: wgpu.WGPUInstance, renderer: *dvui.render_backend, session: *Session) PreviewPane {
        var pane: PreviewPane = undefined;
        pane.initInPlace(allocator, device, queue, instance, renderer, session);
        return pane;
    }

    /// `init`, written straight to where the pane stays. The pane is half a
    /// megabyte, and a Debug build puts one on the stack for every function
    /// that hands it on (docs/TESTING.md → "The stack a call takes").
    pub fn initInPlace(self: *PreviewPane, allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, instance: wgpu.WGPUInstance, renderer: *dvui.render_backend, session: *Session) void {
        self.* = .{
            .allocator = allocator,
            .scene = PreviewScene.init(allocator, device, queue, instance, session),
            .renderer = renderer,
            .overlay = overlay_mod.Batch.init(allocator),
            .recordings = recordings_mod.Shelf.init(allocator),
        };
    }

    /// Unwrap the texture and release the scene, the drawer's tree, an
    /// unfinished recording and anything else owned here.
    pub fn deinit(self: *PreviewPane) void {
        self.screen_nodes.deinit(self.allocator);
        self.releaseTexture();
        self.scene.renderer.overlay_batch = null;
        self.overlay.deinit();
        self.scene.session.recorder = null;
        self.recorder.cancel();
        if (self.recording_offer) |offer| self.allocator.free(offer.path);
        self.recording_offer = null;
        self.recordings.deinit(self.scene.session);
        // The `/assets` sheet's thumbnail cache holds PNG bytes for the whole
        // session (dvui keys its texture cache on the bytes' POINTER, so the
        // cache never evicts — `asset_thumbs.zig`, rule 3).
        self.assets.deinit();
        self.input.deinit();
        self.publish_sheet.deinit();
        self.upgrade_card.deinit();
        self.settings_sheet.deinit(self.allocator);
        // The swatches' PNG bytes, kept for the pane's life (dvui keys its
        // texture cache on their pointer).
        self.style_sheet.deinit(self.allocator);
        self.merge_sheet.deinit();
        self.perf_overlay.deinit();
        self.state_graph_sheet.deinit(self.allocator);
        if (self.lane_views) |views| views.destroy(self.renderer);
        self.lane_views = null;
        if (self.lane_launcher) |launcher| launcher.destroy();
        self.lane_launcher = null;
        self.drawer.deinit(self.scene.session.allocator);
        self.scene.deinit();
        if (self.last_screenshot) |path| self.allocator.free(path);
        self.last_screenshot = null;
    }

    fn releaseTexture(self: *PreviewPane) void {
        if (self.texture) |texture| self.renderer.textureUnwrap(texture);
        self.texture = null;
    }

    /// **The game's part of a frame of the window**: the steps it owes, then
    /// `drawFrame`. To the perf monitor the two are one frame, as they are in
    /// the game's own window (docs/TESTING.md → "The perf monitor").
    pub fn advanceFrame(self: *PreviewPane, seconds: f64) u32 {
        const session = self.scene.session;
        const clock = session.perfClock();
        session.beginHostFrame();
        self.stepped_play = session.play_state == .playing;
        const began = clock.now();
        const steps = session.advance(seconds);
        self.stepped_ns = @intCast(@max(clock.now() - began, 0));
        return steps;
    }

    /// The picture of those steps, and the end of the frame, drawn or not.
    pub fn drawFrame(self: *PreviewPane, ctx: *Context) !void {
        defer self.endFrame();
        try self.renderScene(ctx);
    }

    pub fn endFrame(self: *PreviewPane) void {
        self.scene.session.endPreviewFrame(self.stepped_ns, self.stepped_play);
    }

    /// Size the target to the settled pane rect (debounced) and render the world.
    pub fn renderScene(self: *PreviewPane, ctx: *Context) !void {
        const rect = self.content_rect orelse return;
        const width: u32 = @intFromFloat(@max(1.0, @round(rect.w)));
        const height: u32 = @intFromFloat(@max(1.0, @round(rect.h)));
        if (width != self.wanted_width or height != self.wanted_height) {
            self.wanted_width = width;
            self.wanted_height = height;
            self.wanted_since = ctx.now;
        }
        // Also on the very first frames: a fresh layout needs a second pass before
        // its rects are final, and the debounce covers exactly that.
        const current = self.scene.target;
        const size_differs = current == null or current.?.width != width or current.?.height != height;
        const settled = ctx.now - self.wanted_since >= resize_debounce_seconds;
        if (size_differs and settled) {
            self.releaseTexture();
            try self.scene.recreateTarget(width, height);
            const view = self.scene.targetView() orelse return error.TextureCreate;
            self.texture = try self.renderer.textureWrap(view, width, height, .linear);
        }
        // The batch was built in the settle pass; a screen the tick put up
        // since then must not get one frame of handles over it.
        if (self.pictureBelongsToGame()) self.overlay.reset();
        self.scene.renderer.overlay_batch = &self.overlay;
        // **The render is on the perf overlay too**:
        // it runs outside the tick, so the host times it on
        // the session's clock and bills it to the next frame the tick closes.
        const session = self.scene.session;
        const clock = session.perfClock();
        const started = clock.now();
        session.pictureBegins();
        self.perf_overlay.syncView(session);
        // The GPU's time, pass by pass, while somebody is reading it.
        const picture = &self.scene.renderer;
        const timed = self.perf_overlay.open;
        if (timed) picture.frame_clock.begin(picture.allocator, picture.device, picture.queue);
        picture.work = .{ .clock = if (session.perf.enabled) clock else null };
        defer picture.work = .{};
        const rendered = self.scene.render();
        if (timed) picture.frame_clock.end();
        try rendered;
        self.noteGpuErrors();
        const stats = self.scene.renderer.frameStats();
        const elapsed = clock.now() - started;
        defer self.perf_overlay.pictureDrawn(session);
        session.noteRender(.{
            .gpu = if (timed) picture.frame_clock.latest() else null,
            .made = frame_costs.madeBy(picture),
            .work = picture.work.times,
            .ns = if (elapsed > 0) @intCast(elapsed) else 0,
            .draw_calls = stats.draw_calls,
            .triangles = stats.triangles,
            .heaviest_entity = stats.heaviest_entity,
            .heaviest_triangles = stats.heaviest_triangles,
            .texture_bytes = stats.texture_bytes,
            .mesh_bytes = stats.mesh_bytes,
            .textures = stats.textures,
            .crowd_meshes = stats.crowd.mesh,
            .crowd_lod_meshes = stats.crowd.lod,
            .crowd_cards = stats.crowd.impostor,
            .crowd_culled = stats.crowd.culled(),
            .crowd_occluded = stats.crowd.occluded,
        });
    }

    /// A GPU error since the last frame (`gpu_errors.zig`: logged, its frame
    /// dropped, the editor kept running) is a note in the status strip, once;
    /// a lost device says what to do.
    fn noteGpuErrors(self: *PreviewPane) void {
        const seen = gpu_errors.count();
        if (seen == self.seen_gpu_errors) return;
        self.seen_gpu_errors = seen;
        self.setNotice(if (gpu_errors.deviceLost())
            "The GPU device was lost: save your work and restart zigame"
        else
            "A GPU error made the preview skip a frame (the log has the message)");
    }

    /// Draw the pane into the current dvui parent.
    pub fn draw(self: *PreviewPane, ctx: *Context) void {
        // Every glTF model's measured box, from the model the picture is drawn
        // with: what a click, a box, a drop, `End` and `F` hit instead of a
        // stand-in sphere (`inspect_drawer.localBox`). One hash per model entity
        // when nothing changed — on the SETTLE pass only: the visible pass
        // handles no input and builds no overlay, and the walk over every
        // MeshRenderer was 0.42 ms of each Debug pass on run 2's 310 entities.
        if (ctx.settle_pass) {
            const assets = &self.scene.renderer.assets;
            model_bounds.sync(&self.scene.session.world, assets.boundsLookup(), assets.generation);
        }
        // Advance the drawer's slide once per real frame, from the settle
        // pass only, so this frame's settle and visible draws agree on its
        // position (`inspect_drawer.InspectDrawer.advance`).
        if (ctx.settle_pass) {
            self.now = ctx.now;
            // The commit a burst of direct edits owes, once it has gone quiet.
            if (self.pending.isDue(ctx.now)) self.flushCheckpoint();
            self.drawer.advance(ctx.dt);
            // 2D mode follows the project, not a switch: a scene whose own
            // camera is orthographic gets an orthographic editor camera, and
            // the gizmo goes planar by itself (`gizmo.Frame`).
            self.scene.syncProjection();
            self.loadSnap();
            self.syncDebugDraw();
            self.answerQuit();
            self.trackPlayState();
            self.stepRecordings(ctx.dt);
            self.trackStill();
            self.updatePerfLine();
            // The tree's double click (and its row menu's Frame) asks for an
            // entity to be framed; the camera is the preview's, so the request
            // is drained here and answered by the same path `F` uses.
            if (self.drawer.takeFocusRequest()) |entity| self.frameEntity(entity);
            // The State line's Graph button asks for the state graph; the
            // sheet is the preview's, so that request is drained here too.
            if (self.drawer.takeGraphRequest()) |entity| self.openStateGraph(entity);
            // Where the add palette drops what it spawns: the point the editor
            // camera is looking at, so a new cube lands in view instead of at
            // the origin behind the reader.
            self.drawer.setPlacement(self.scene.editor_camera.lookPoint());
            // The agent's `play_from_here` with no view starts from what the
            // person is looking at: the session is told every frame.
            self.scene.session.host_view = self.editorPose();
            self.scene.session.host_camera = switch (self.scene.active_camera) {
                .game => .game,
                .editor => .editor,
            };
            self.followPlayFromHere();
        }

        const theme = ds.tokens.current;
        var root = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = theme.surface_0 },
        });
        defer root.deinit();

        // **The tool bar is a ROW ABOVE the picture, not a panel over it**.
        // The game's picture is the game's: a glass bar centred over its top
        // edge covered whatever the game drew there, which for the top-down
        // template is its `Pickups: 0 / 3` and for the sandbox its `Sandbox`.
        // Drawn FIRST, so its chips claim their clicks before `processInput`
        // ever looks at the scene underneath. Photo mode (F11, docs/RENDERING.md
        // → "Capture") is the picture alone: no bar, no strip, no log drawer.
        if (!self.photo_mode) self.drawToolBar(ctx);

        {
            var area = dvui.overlay(@src(), .{
                .expand = .both,
                // The picture keeps the same gutter on all four sides,
                // including the gap below the toolbar.
                .padding = ds.padding(layout.snap(theme.preview_inset)),
            });
            defer area.deinit();
            // **With lanes, the main view is one cell of a grid**;
            // with none it is the whole area, drawn by the
            // same function, so nothing moves.
            if (self.activeLaneViews(ctx)) |views| {
                self.drawLaneGrid(ctx, views, area.data());
            } else {
                self.drawMainView(ctx, area.data(), null);
            }
        }

        if (!self.photo_mode) {
            self.drawStatusStrip(ctx);
            if (self.show_logs) self.drawLogDrawer();
            self.drawHelpMenu();
        }
    }

    /// **The main view**: the picture and everything over it, in the current
    /// parent (the pane's area, or the main view's cell of the lane grid).
    /// `whole` is where the sheets and the bar's menus centre when the main
    /// view is one cell of several: the whole grid, not its cell.
    fn drawMainView(self: *PreviewPane, ctx: *Context, area: *dvui.WidgetData, whole: ?dvui.Rect) void {
        const theme = ds.tokens.current;
        {
            // **The frame around the picture** (`ds.previewFrame`): a gutter, a
            // rounded corner, a vignette and a hairline over the render's own
            // edge, so a raw 3-D view stops reading as a hole cut in the app.
            // Everything downstream — the render target's size, picking, the
            // gizmo, the overlays — is measured from the PICTURE, not from the
            // pane, so `content_rect` is the frame's inner rect.
            var frame = ds.previewFrame(@src()).inset(0).draw();
            const viewport = frame.bounds;
            const rect = frame.picture.data().rectScale().r;
            self.content_rect = rect;
            // **The picture is a tab stop.** Keyboard-only, there is no
            // pointer to hover it, and without a stop of its own the shortcut
            // table (the gizmo modes, framing, Delete, F1) could never be
            // reached. Registered between the tool bar's chips and the status
            // strip's buttons, which is where Tab finds it.
            const picture_id = frame.picture.data().id;
            dvui.tabIndexSet(picture_id, null, rect);
            self.picture_focused = !keyboard_focus.inFloatingPanel() and
                if (dvui.focusedWidgetId()) |focused| focused == picture_id else false;
            // Read here, where dvui can be asked: the drop target is fed from
            // the frame LOOP and may not call `windowNaturalScale` itself.
            self.viewport_rect = self.viewportRect(rect);
            // The BAR counts as the preview too: it is the pane's own row, and
            // the keyboard follows the pointer (`owns_keys`). Hovering Play
            // must not switch the shortcuts off.
            self.trackHover(ctx, rect, self.bar_rect);
            // Before any widget draws: the two keys dvui's text widgets bind to
            // themselves (`shortcuts.early`). Everything else waits until the
            // end of the frame, where a widget that wants a key has already
            // taken it.
            if (ctx.settle_pass) self.claimEarlyKeys(ctx, area);
            // An agent's `select` (the MCP tool, the mailbox) shows this frame.
            if (ctx.settle_pass) self.syncSelection();
            // …and so does the entity a pause on error selected, with the
            // drawer open on it.
            if (ctx.settle_pass) self.trackErrorPause();
            // Reflects the selection as of the end of last frame's click
            // handling — one frame behind a click, same as everything else
            // in an immediate-mode UI whose input is processed at the end.
            self.drawer.refreshLabel(&self.scene.session.world);

            // ⚠ **One capture for every glass panel over the picture, and the
            // panels are drawn INSIDE the bracket.** An open bracket is what
            // makes dvui defer the backdrop's drawing; a panel drawn after
            // `scene.end()` is painted first and then covered by the replayed
            // background — no error, just an invisible panel (ds
            // `widgets/glass.zig`). The witness is what re-blurs: the render's
            // frame counter while the scene is playing, the scene's revision
            // when it is not, so a stopped preview costs next to nothing.
            // ⚠ The capture is GATED (`theme_dvui.backdropCapture`): the wgpu
            // render backend cannot render into a texture target correctly yet,
            // and asking it to costs the whole frame's command buffer. Without
            // a rect the scene opens no capture at all and every panel below
            // falls back to the design system's near-opaque surface.
            var scene_plan = ds.glassScene(@src()).witness(self.glassWitness());
            if (theme_dvui.backdropCapture()) scene_plan = scene_plan.rect(viewport);
            const glass = glass_capture.begin(scene_plan);
            const scene = glass.handle;

            // ⚠ **With no picture yet, the capture starts opaque.** The frame's
            // own fill is drawn before the bracket opens, so it is not in the
            // capture: while the preview says "preparing preview…" the capture
            // holds only those words and the hairline over nothing, and the
            // blur spreads them into an even light grey under the scrim and
            // every glass panel. The frame's own colour, so on the screen
            // nothing changes.
            // ⚠ **Never under the picture.** The capture taken on the frame the
            // picture arrives can come back without the picture in it; with
            // this fill under it, that capture is a flat wash and every glass
            // panel hides the scene until it is taken again
            // (`chrome_tests`: the inspect drawer blurs the picture).
            if (self.texture == null) rect.fill(.{}, .{ .color = .{ .color = theme.surface_0 } });
            if (self.texture) |texture| {
                _ = dvui.image(@src(), .{ .source = .{ .texture = texture } }, .{
                    .expand = .both,
                    .min_size_content = .{ .w = 0, .h = 0 },
                    .corners = frame.corners(),
                });
            } else {
                dvui.labelNoFmt(@src(), "preparing preview…", .{}, .{
                    .gravity_x = 0.5,
                    .gravity_y = 0.5,
                    .color_text = .{ .color = theme.text_secondary },
                    .tag = placeholder_tag,
                });
            }
            self.refreshScreenLayout();
            self.drawSelectionOutline();
            self.drawBoxSelect();
            // The vignette and the hairline belong to the picture, so the frame
            // closes inside the bracket and they are part of what gets blurred.
            frame.deinit();
            // …and the drop target's accent line goes OVER that hairline, so
            // the frame the person is already looking at is what lights up.
            self.drawDropOutline(rect);

            // The floating chrome centres on what is still VISIBLE: an open
            // drawer takes its width out of the picture first.
            const free = frame.reserve(.right, if (self.lane_editing) 0 else self.drawer.coverWidth());
            // With lanes the sheets and the bar's menus centre on the whole
            // grid: a cell can be too small to hold a sheet.
            var sheets = free;
            if (whole) |bounds| sheets.bounds = bounds;
            // With a lane's view focused the drawer is that lane's (`drawLaneEdit`).
            self.drawPanels(ctx, scene, free, sheets, if (self.lane_editing) null else viewport);
            // Last of the bracket, after every panel that samples it.
            glass.end();

            // Last: the overlay bar's buttons and the drawer's own widgets
            // (scroll area, sliders, text fields) have already drawn and, for
            // any event over themselves, called `event.handle`. Scene picking
            // and the fly camera only react to what nothing else claimed —
            // that's what stops clicking "Inspect" from also picking
            // whatever entity's bounding sphere happens to be behind it.
            self.processInput(ctx, area, rect);
            // Every direct edit the drawer made this frame — a palette add, a
            // rename, a drop, the eye, a row menu's Delete, and the `Delete` /
            // `Ctrl+D` keys `processInput` just dispatched — becomes one note,
            // one line for the agent and one checkpoint, here.
            if (ctx.settle_pass) {
                if (self.drawer.takeEdit()) |edit| self.recordDirectEditKeyed(edit.caption, edit.key);
                // A scene header in the tree made its scene the edit target:
                // live session state, so a note and no checkpoint.
                if (self.drawer.takeSceneTargetChange()) self.noteSceneTarget();
            }
            // Last of all, and only once per real frame: the geometry the
            // renderer will draw between this pass and the visible one, built
            // from the selection and the gizmo state input just changed.
            if (ctx.settle_pass) self.buildOverlay(rect);
            // …and this frame's clicks, box selects, drawer picks and keys
            // reach the session before anyone asks it.
            if (ctx.settle_pass) self.syncSelection();
        }
    }

    /// Every panel over the picture, inside the glass bracket: the bar's
    /// menus, the drawer (over `viewport`, the main picture; none while a
    /// lane's view has the pane), the perf overlay over `free`, the sheets
    /// centred on `sheets`, and the drop pill.
    fn drawPanels(
        self: *PreviewPane,
        ctx: *Context,
        scene: ds.GlassSceneHandle,
        free: ds.PreviewFrameHandle,
        sheets: ds.PreviewFrameHandle,
        viewport: ?dvui.Rect,
    ) void {
        // Every panel here comes and goes through `motion.present` (docs/
        // EDITOR.md → "Motion"): drawn faded in, and on its way out drawn
        // again, faded and inert, until it is gone.
        //
        // The one panel the bar still floats over the picture: the `⋯`
        // menu, which has to hang from the chip that opened it.
        if (motion.present("overflow", self.show_overflow, .menu)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            self.drawOverflowSheet(sheets, scene, self.scene.playState());
        }
        if (motion.present("debug_menu", self.show_debug_menu, .menu)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            self.drawDebugMenu(sheets, scene);
        }
        if (motion.present("time_menu", self.show_time_menu, .menu)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            self.drawTimeMenu(sheets, scene);
        }
        if (viewport) |picture| {
            self.keepDrawerWidth(.before);
            self.drawer.draw(ctx, self.scene.session, picture, scene);
            self.keepDrawerWidth(.after);
        }
        // The perf overlay, top-left of what is still visible: under the
        // sheets (a sheet is the answer to something just asked), over
        // the picture it measures.
        if (motion.present("perf_overlay", self.perf_overlay.open, .menu)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            switch (self.perf_overlay.draw(self.scene.session, fade.lift(free.bounds), scene)) {
                .none => {},
                .close => self.perf_overlay.open = false,
                .budget => |milliseconds| self.setFrameBudget(milliseconds),
                .select => |entity| if (self.scene.session.world.isAlive(entity)) self.drawer.state.selection.set(entity),
            }
        }
        // A finished recording's notice, and the line while one is watched:
        // under the sheets, like the overlay.
        preview_recording.drawRecordingNotice(self, free.bounds, scene);
        preview_recording.drawWatching(self, free.bounds, scene);
        // ⚠ **A sheet centres on the FREE area, not on the whole picture.**
        // Centred on the picture, F1 with the drawer open put its left half
        // under the drawer and cut the labels down that edge — the drawer
        // is a floating subwindow drawn first, so the sheet is over it and
        // there is nothing to read through (found on the live drive,
        // 2026-09-05). `previewFrame.reserve` already knows how much of the
        // picture the drawer has taken; the tool bar has centred on it
        // since the look landed, and the sheets do now too.
        //
        // Each sheet rises into place and fades in (`ds.motion.normal`), and
        // on its way out sinks and fades, inert: opening one closes the
        // others (`closeSheets`), so the two cross-fade on the same area.
        const area = sheets.bounds;
        // **A frosted scrim under whichever sheet is up**: the picture it
        // covers, blurred from the capture the glass panels already sample,
        // under a dim, fading with the sheet — and the dim alone under
        // reduced transparency, whose scene has no capture. Every frame, so
        // it fades out after the sheet has gone; it never takes the pointer.
        // It has the picture's corners, square where the drawer cuts it off.
        var corners = sheets.corners();
        if (viewport) |picture| if (area.x + area.w < picture.x + picture.w - 0.5) {
            corners.tr = .square;
            corners.br = .square;
        };
        self.sheet_frost = ds.scrim(@src()).rect(area).corners(corners).scene(scene).open(self.sheetOpen()).tag(preview_sheets.scrim_tag).draw();
        if (motion.present("shortcuts", self.show_shortcuts, .sheet)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            self.drawShortcutSheet(fade.lift(area), scene);
        }
        if (motion.present("snapshots", self.show_snapshots, .sheet)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            self.drawSnapshotSheet(fade.lift(area), scene);
        }
        if (motion.present("assets", self.assets.open, .sheet)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            self.drawAssetsSheet(fade.lift(area), scene);
        }
        if (motion.present("input", self.input.open, .sheet)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            self.drawInputSheet(fade.lift(area), scene);
        }
        if (motion.present("settings", self.settings_sheet.open, .sheet)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            self.drawSettingsSheet(fade.lift(area), scene);
        }
        if (motion.present("theme", self.theme_sheet.open, .sheet)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            switch (self.theme_sheet.draw(self.scene.session, scene, sheetRect(fade.lift(area), 480, 580))) {
                .none => {},
                .close => self.theme_sheet.open = false,
                .changed => self.recordDirectEdit("Restyled game UI"),
            }
        }
        if (motion.present("style", self.style_sheet.open, .sheet)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            // The op makes its own checkpoint: nothing to record here.
            switch (self.style_sheet.draw(self.scene.session, self.allocator, scene, fittedSheetRect(fade.lift(area), .{ .tag = style_sheet_mod.sheet_tag, .width = style_sheet_mod.sheet_width }))) {
                .none => {},
                .close => self.style_sheet.open = false,
                .changed => self.still_revision +%= 1,
            }
        }
        if (motion.present("camera", self.camera_sheet.open, .sheet)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            self.drawCameraSheet(fade.lift(area), scene);
        }
        if (motion.present("prefabs", self.prefabs_sheet.open, .sheet)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            self.drawPrefabsSheet(fade.lift(area), scene);
        }
        if (motion.present("sound", self.sound_sheet.open, .sheet)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            // The ops make their own checkpoint: nothing to record here.
            switch (self.sound_sheet.draw(self.scene.session, self.allocator, scene, fittedSheetRect(fade.lift(area), .{ .tag = sound_sheet_mod.sheet_tag, .list = sound_sheet_mod.list_tag, .width = 704 }))) {
                .none => {},
                .close => self.sound_sheet.open = false,
            }
        }
        if (motion.present("state-graph", self.state_graph_sheet.open, .sheet)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            const graph = &self.state_graph_sheet;
            const width = if (graph.hasPicture(self.scene.session)) state_graph_sheet_mod.wanted_width else state_graph_sheet_mod.note_width;
            const rect = fittedSheetRect(fade.lift(area), .{ .tag = state_graph_sheet_mod.sheet_tag, .width = width, .most = state_graph_sheet_mod.wanted_height });
            switch (graph.draw(self.scene.session, self.allocator, scene, rect)) {
                .none => {},
                .close => self.state_graph_sheet.open = false,
            }
        }
        if (motion.present("screens", self.screens_sheet.open, .sheet)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            switch (self.screens_sheet.draw(scene, fittedSheetRect(fade.lift(area), .{ .tag = screens_sheet_mod.sheet_tag, .width = 380 }))) {
                .none => {},
                .close => self.screens_sheet.open = false,
                .open => |path| self.openScreenFile(path),
            }
        }
        if (motion.present("scenes", self.scenes_sheet.open, .sheet)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            self.drawScenesSheet(fade.lift(area), scene);
        }
        if (motion.present("publish", self.publish_sheet.open, .sheet)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            self.drawPublishSheet(fade.lift(area), scene);
        }
        if (motion.present("upgrade", self.upgrade_card.open, .sheet)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            // Taking it is its own checkpoint, and reloads what it changed.
            switch (self.upgrade_card.draw(self.scene.session, scene, fittedSheetRect(fade.lift(area), .{ .tag = upgrade_card_mod.card_tag, .width = upgrade_card_mod.width, .most = upgrade_card_mod.max_height }))) {
                .none => {},
                .close => self.upgrade_card.open = false,
                .taken => self.still_revision +%= 1,
            }
        }
        if (motion.present("features", self.features_sheet.open, .sheet)) |p| {
            const fade = ds.appear(p);
            defer fade.end();
            self.drawFeaturesSheet(fade.lift(area), scene);
        }
        // The drop pill last of the panels: it is the answer to a gesture
        // in progress and must not be under anything.
        self.drawDropPill(free.bounds, scene);
        self.drawLockHint(free.bounds, scene);
        preview_copies.drawHint(self, free.bounds, scene);
    }

    // ─── Lanes ──────────────────────────────

    /// Whether the pane is the lane grid this frame (Play's copy picker shows).
    pub fn laneViewsShown(self: *const PreviewPane) bool {
        if (self.photo_mode) return false;
        const views = self.lane_views orelse return false;
        return views.active();
    }

    /// **Play while lanes exist**: the copy picked next to Play (main
    /// included) opens in a window of its own (`zigame run <folder>`), never
    /// in the preview or a worker. False without
    /// lanes: Play is the preview's, as before.
    pub fn playCopyInWindow(self: *PreviewPane) bool {
        if (!self.laneViewsShown()) return false;
        const views = self.lane_views.?;
        const session = self.scene.session;
        var name_buffer: [80]u8 = undefined;
        const name = views.pickName(&name_buffer);
        views.playPicked(session.project.root, session.trusted);
        if (views.takeNotice()) |refused| {
            self.setNotice(refused);
        } else {
            var buffer: [120]u8 = undefined;
            self.setNotice(std.fmt.bufPrint(&buffer, "Playing {s} in its own window", .{name}) catch "Playing in its own window");
        }
        return true;
    }

    /// The lane views when there are lanes to show, made on the first frame
    /// the session has workers; read once a frame on the settle pass.
    fn activeLaneViews(self: *PreviewPane, ctx: *Context) ?*lane_views_mod.LaneViews {
        if (self.photo_mode) return null;
        if (self.lane_views == null and !self.lane_views_tried) {
            if (self.scene.session.lanes.workers == null) return null;
            self.lane_views_tried = true;
            self.lane_views = self.makeLaneViews() catch |err| blk: {
                log.warn("lane views not made: {s}", .{@errorName(err)});
                break :blk null;
            };
        }
        const views = self.lane_views orelse return null;
        if (ctx.settle_pass) views.sync(self.renderer, ctx.now, self.scene.editor_camera);
        // The merge sheet's answers, drawn or not (a merge sent goes on).
        self.merge_sheet.pump(views.source);
        if (self.merge_sheet.takeNotice()) |text| self.setNotice(text);
        if (!views.active()) return null;
        if (views.takeNotice()) |text| self.setNotice(text);
        return views;
    }

    fn makeLaneViews(self: *PreviewPane) !?*lane_views_mod.LaneViews {
        const session = self.scene.session;
        const live = try lane_views_mod.source_mod.LiveSource.create(self.allocator, session) orelse return null;
        errdefer live.source().destroy();
        if (self.lane_launcher == null) self.lane_launcher = lane_views_mod.play.ProcessLauncher.create(self.allocator, session.io);
        // Where the rings go without `/dev/shm`: the project's cache folder,
        // which git ignores.
        const ring_dir = try std.fs.path.join(self.allocator, &.{ session.project.root, lane_views_mod.fallback_ring_folder });
        defer self.allocator.free(ring_dir);
        return try lane_views_mod.LaneViews.create(self.allocator, session.io, live.source(), .{
            .ring_dir = ring_dir,
            .pid = lane_views_mod.processId(),
            .launcher = if (self.lane_launcher) |launcher| launcher.launcher() else null,
        });
    }

    /// The pane's area as the main view and one view per lane. The main
    /// view's own picture is the same function as without lanes, in its cell.
    fn drawLaneGrid(self: *PreviewPane, ctx: *Context, views: *lane_views_mod.LaneViews, area: *dvui.WidgetData) void {
        // The views' keys first (`Alt+0…9`, `Ctrl+Tab`, `Ctrl+Enter`, `Esc`
        // back to the grid): before the main picture's own, which would
        // otherwise take every key while the pointer is over it.
        // Not while the merge sheet is up: its Esc is the sheet's.
        if (ctx.settle_pass and !self.merge_sheet.isOpen()) views.handleKeys(area, (self.hovered or self.looking or self.picture_focused), ctx.text_input_active);
        const whole = dvui.windowRectScale().rectFromPhysical(area.contentRectScale().r);
        // The merge sheet's Esc and pointer events, kept from the views and the main
        // picture under it until it draws over them (merge_sheet.zig).
        self.merge_sheet.takeEscape();
        const held = self.merge_sheet.holdPointer();
        const lane_edit = views.editing();
        self.lane_editing = lane_edit != null;
        defer self.lane_editing = false;
        if (lane_edit) |edit| if (ctx.settle_pass) {
            edit.gizmo.space = self.gizmo.space;
        };
        // **The grid in one capture while a sheet covers it**, for the blur
        // under the merge sheet, and under any sheet while a lane's view has
        // the pane. The main picture's own capture sits inside this one.
        const covered = self.merge_sheet.isOpen() or self.merge_frost > 0 or
            (!views.mainShown() and (self.sheetOpen() or self.sheet_frost > 0));
        self.grid_frames +%= 1;
        var grid_plan = ds.glassScene(@src()).witness(playWitness(self.grid_frames));
        if (covered and theme_dvui.backdropCapture()) grid_plan = grid_plan.rect(whole);
        const grid_glass = glass_capture.begin(grid_plan);
        defer grid_glass.end();
        const grid_scene = grid_glass.handle;
        // The pane's own colour under it, so the capture has no holes.
        if (covered) dvui.windowRectScale().rectToPhysical(whole).fill(.{}, .{ .color = .{ .color = ds.tokens.current.surface_0 } });
        var drawn = views.begin();
        var main_shown = false;
        for (drawn.shown, 0..) |view, slot| {
            const cell = drawn.cell(slot);
            if (view == 0) {
                main_shown = true;
                self.drawMainView(ctx, area, whole);
            } else {
                views.drawLane(view, ctx.settle_pass);
            }
            cell.deinit();
        }
        views.end(&drawn);
        if (lane_edit) |edit| self.drawLaneEdit(ctx, edit, views.focusedPicture());
        if (!main_shown) {
            // A lane's view has the pane: the main picture is not drawn, not
            // rendered, and takes no pointer. The sheets the bar opens still
            // show, over the whole area.
            self.content_rect = null;
            self.viewport_rect = null;
            self.hovered = false;
            self.picture_focused = false;
            const sheets = lane_views_mod.boundsHandle(whole);
            self.drawPanels(ctx, grid_scene, sheets, sheets, null);
        }
        views.drawMenus(self.scene.session.trusted);
        // The merge sheet over the whole grid (`⋯` Merge into main… or the
        // tool bar's Merge chip).
        if (views.takeMergeAsk()) |name| self.openMergeSheet(name);
        merge_sheet_mod.MergeSheet.releasePointer(&held);
        // On a scrim like every sheet, over the whole grid.
        const corners = dvui.CornerRect.round(ds.tokens.current.preview_radius);
        self.merge_frost = ds.scrim(@src()).rect(whole).corners(corners).scene(grid_scene).open(self.merge_sheet.isOpen()).tag(merge_scrim_tag).draw();
        // It fades and rises in like every sheet; it keeps its own open state
        // and draws nothing once closed, so its way out is not animated.
        const merge_phase = if (motion.present("merge", self.merge_sheet.isOpen(), .sheet)) |p| p.phase else 1;
        const merge_fade = ds.withOpacity(merge_phase);
        defer merge_fade.restore();
        var merge_area = whole;
        merge_area.y += ds.anim.Appear.offset(merge_phase);
        self.merge_sheet.draw(views.source, fittedSheetRect(merge_area, .{ .tag = merge_sheet_mod.sheet_tag, .list = merge_sheet_mod.list_tag, .width = merge_sheet_mod.sheet_width }));
    }

    /// **Open the merge sheet on lane `name`** (one sheet at a time).
    pub fn openMergeSheet(self: *PreviewPane, name: []const u8) void {
        const views = self.lane_views orelse return;
        self.closeSheets();
        self.merge_sheet.open(self.allocator, views.source, name);
        if (self.merge_sheet.takeNotice()) |text| self.setNotice(text);
    }

    /// **The focused lane's drawer**:
    /// the same drawer, over that lane's picture, on the editor's
    /// copy of its world (`lane_views_edit.zig`), with that lane's selection
    /// in it while it draws. Delete and `Ctrl+D` pressed in the view run here
    /// as the drawer's, and each caption becomes the lane's (its trail now,
    /// its `edit:` checkpoint once quiet).
    fn drawLaneEdit(self: *PreviewPane, ctx: *Context, edit: *lane_views_mod.edit_mod.LaneEdit, picture: ?dvui.Rect.Physical) void {
        std.mem.swap(context_mod.Selection, &self.drawer.state.selection, &edit.selection);
        defer std.mem.swap(context_mod.Selection, &self.drawer.state.selection, &edit.selection);
        if (ctx.settle_pass) {
            const assets = &self.scene.renderer.assets;
            model_bounds.sync(&edit.mirror.world, assets.boundsLookup(), assets.generation);
            if (edit.open_drawer) self.drawer.state.open = true;
            edit.open_drawer = false;
            switch (edit.asked) {
                .none => {},
                .delete => self.drawer.deleteSelection(edit.mirror),
                .duplicate => self.drawer.duplicateSelection(edit.mirror),
            }
            edit.asked = .none;
        }
        self.drawer.refreshLabel(&edit.mirror.world);
        if (picture) |rect| {
            const glass = glass_capture.begin(ds.glassScene(@src()).witness(self.glassWitness()));
            const scene = glass.handle;
            self.keepDrawerWidth(.before);
            self.drawer.draw(ctx, edit.mirror, dvui.windowRectScale().rectFromPhysical(rect), scene);
            self.keepDrawerWidth(.after);
            glass.end();
        }
        if (ctx.settle_pass) if (self.drawer.takeEdit()) |made| edit.noteEdit(made.caption, made.key, ctx.now);
    }

    /// Photo mode on or off (F11; docs/RENDERING.md → "Capture"): the shell
    /// hides the chat and the title bar, this pane its bar and strip, and the
    /// picture fills the window at the window's own size.
    pub fn togglePhotoMode(self: *PreviewPane) void {
        self.photo_mode = !self.photo_mode;
        self.setNotice(if (self.photo_mode) "Photo mode: " ++ shortcuts.photo_mode_key ++ " to leave, " ++ shortcuts.photo_capture_key ++ " to capture 4K" else "Photo mode off");
    }

    /// A 4K still of the picture through the `capture` op (Shift+F11), from
    /// the editor's view, into `.zigame/captures/<ms>.png`; the notice says
    /// where it went, or what refused.
    pub fn photoCapture(self: *PreviewPane) void {
        const session = self.scene.session;
        const now_ms = std.Io.Clock.now(.real, session.io).toMilliseconds();
        var path_buffer: [96]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buffer, ".zigame/captures/{d}.png", .{now_ms}) catch return;
        const result = session.ops().capture(session.allocator, .{ .out = path, .width = photo_width, .height = photo_height, .camera = .editor, .video = false }) catch |err| {
            var notice: [256]u8 = undefined;
            self.setNotice(std.fmt.bufPrint(&notice, "Capture refused: {s}", .{picture_errors.words(err)}) catch "Capture refused");
            return;
        };
        defer Session.freeCaptureResult(session.allocator, result);
        var notice: [256]u8 = undefined;
        self.setNotice(std.fmt.bufPrint(&notice, "Captured {d}x{d}: {s}", .{ photo_width, photo_height, path }) catch "Captured");
        self.last_photo_capture += 1;
    }

    /// **How many simulated frames one backdrop capture is reused for while the
    /// scene is PLAYING.**
    ///
    /// Measured on the headless wgpu device at 175 % (2450 x 1505, three
    /// panels, `chrome_tests.zig` "the glass surfaces cost less than a
    /// millisecond a frame"): the frosted LOOK with a cached capture costs
    /// **+0.34 ms** a frame over plain opaque boxes, and re-capturing every
    /// frame costs **+2.30 ms** — over the phase's 1 ms budget on its own. The
    /// capture is the expensive half (it replays the background's render
    /// commands and then runs ~2·log2(radius) resampling passes over the whole
    /// viewport), so it is amortised: every FOURTH simulated frame, which
    /// brings the playing cost back under the budget.
    ///
    /// The trade-off is that the blur behind a moving picture is up to three
    /// frames (50 ms at 60 Hz) stale. That is invisible in practice and cheap
    /// to reason about: a 24 px blur is a low-frequency wash under an 84 %
    /// opaque tint, and nothing in it carries an edge a person could time.
    /// **1 disables the throttle** (a capture every frame).
    pub const play_witness_period: u64 = 4;

    /// The witness a playing preview passes, from its frame counter.
    pub fn playWitness(frame: u64) u64 {
        return frame / play_witness_period;
    }

    /// **What re-blurs the glass.** A backdrop capture is the expensive half of
    /// a frosted panel, so it is redone only when this number changes (ds
    /// `widgets/glass.zig`).
    ///
    /// While the scene is PLAYING the picture is different every simulated
    /// frame, so the frame counter is the honest witness. While it is stopped
    /// or paused the picture only changes when somebody changes it — the
    /// camera, a checkpoint, a reload, the selection outline, the drawer
    /// sliding — and `still_revision` counts those. What it does not count (an
    /// agent's edit before its checkpoint, a texture that arrives late) is in
    /// the blur a moment later (`glass_capture.zig`: no capture gets old).
    pub fn glassWitness(self: *const PreviewPane) u64 {
        const session = self.scene.session;
        if (session.play_state == .playing) return playWitness(session.frame);
        return self.still_revision;
    }

    /// Everything about a STOPPED preview that changes what the picture looks
    /// like, folded into one number. Deliberately coarse: it is a
    /// "has anything moved" test, not a hash of the frame.
    fn stillKey(self: *const PreviewPane) u64 {
        const session = self.scene.session;
        const camera = self.scene.editor_camera;
        var hash = std.hash.Wyhash.init(0);
        hash.update(std.mem.asBytes(&camera.pos));
        hash.update(std.mem.asBytes(&camera.yaw));
        hash.update(std.mem.asBytes(&camera.pitch));
        hash.update(std.mem.asBytes(&camera.ortho_size));
        hash.update(std.mem.asBytes(&camera.mode));
        hash.update(std.mem.asBytes(&self.scene.active_camera));
        hash.update(std.mem.asBytes(&self.scene.show_hud));
        // A layer switched on or off changes the still picture too.
        hash.update(std.mem.asBytes(&session.debug_draw));
        hash.update(std.mem.asBytes(&session.debug_view));
        hash.update(std.mem.asBytes(&session.play_state));
        hash.update(std.mem.asBytes(&session.frame));
        hash.update(std.mem.asBytes(&session.reloads));
        // The game's UI restyled or reworded — a theme, a font, a string or
        // a screen changed by an op or by a hand edit reloaded from disk.
        const settings_revision = session.settingsRevision();
        hash.update(std.mem.asBytes(&settings_revision));
        hash.update(std.mem.asBytes(&session.hot_reload.strings_reloads));
        hash.update(std.mem.asBytes(&session.hot_reload.screen_reloads));
        const revision = session.historyRevision();
        hash.update(std.mem.asBytes(&revision));
        const entities = self.scene.entityCount();
        hash.update(std.mem.asBytes(&entities));
        const selected = self.drawer.state.selection.count();
        hash.update(std.mem.asBytes(&selected));
        const primary: u32 = self.drawer.state.selection.primary() orelse 0;
        hash.update(std.mem.asBytes(&primary));
        // The drawer's slide moves what is under the glass, and a drag moves
        // the world without touching anything above: both must re-capture, so
        // both are folded in — the drag by way of a counter that changes every
        // frame it is live.
        const cover = self.drawer.coverWidth();
        hash.update(std.mem.asBytes(&cover));
        const dragging: u64 = if (self.gizmo.isDragging()) @as(u64, @intFromFloat(@max(0, self.now * 1000))) else 0;
        hash.update(std.mem.asBytes(&dragging));
        // ⚠ **The picture's own target.** "Preparing preview…" until the
        // target exists, then a new one once a resize settles: nothing above
        // moves either time, and a glass panel must not keep the capture of
        // the opaque frame taken before the picture was there.
        const target_size: [2]u32 = if (self.scene.target) |target| .{ target.width, target.height } else .{ 0, 0 };
        hash.update(std.mem.asBytes(&target_size));
        return hash.final();
    }

    /// Once per real frame: bump `still_revision` when the still picture moved.
    fn trackStill(self: *PreviewPane) void {
        const key = self.stillKey();
        if (key == self.still_key) return;
        self.still_key = key;
        self.still_revision +%= 1;
    }

    /// Whether the pointer is over the pane, for the overlay bar's fade and
    /// which pane owns the keyboard. Tracked separately from — and before —
    /// the rest of `processInput`, so the fading-in overlay bar reacts the
    /// same frame the pointer arrives: it does not need to wait its turn
    /// behind the buttons it is about to draw the way clicks do.
    fn trackHover(self: *PreviewPane, ctx: *Context, rect: dvui.Rect.Physical, bar: ?dvui.Rect.Physical) void {
        for (dvui.events()) |*event| {
            if (event.evt != .mouse or event.evt.mouse.action != .position) continue;
            const mouse = event.evt.mouse;
            const over_bar = if (bar) |row| row.contains(mouse.p) else false;
            if (rect.contains(mouse.p) or over_bar or self.looking) {
                self.hovered = true;
                self.last_pointer_seconds = ctx.now;
            } else {
                // Leaving the picture is the other moment a pending checkpoint
                // is due: the next thing the pointer can reach is the chat
                // column's Undo, and it must undo the edit that was just made.
                if (self.hovered) self.flushCheckpoint();
                self.hovered = false;
            }
        }
    }

    // Pointer and keyboard input on the picture: `preview_input.zig`.
    const processInput = preview_input.processInput;
    const syncSelection = preview_input.syncSelection;
    const sameSelection = preview_input.sameSelection;
    pub const pictureBelongsToGame = preview_input.pictureBelongsToGame;
    pub const endPictureGestures = preview_input.endPictureGestures;
    pub const handleWheel = preview_input.handleWheel;
    const claimEarlyKeys = preview_input.claimEarlyKeys;
    pub const handleKeys = preview_input.handleKeys;
    pub const escapeStack = preview_input.escapeStack;
    pub const handleEscape = preview_input.handleEscape;
    const pointerMovedOnto = preview_input.pointerMovedOnto;
    pub const viewportRect = preview_input.viewportRect;
    pub const handleClick = preview_input.handleClick;
    pub const pickEntityAt = preview_input.pickEntityAt;
    pub const feedScriptInput = preview_input.feedScriptInput;
    const consumeKeyEvents = preview_input.consumeKeyEvents;
    const chordHeld = preview_input.chordHeld;
    const keyDown = preview_input.keyDown;
    const keyAxis = preview_input.keyAxis;
    pub const boxSelect = preview_input.boxSelect;
    const drawBoxSelect = preview_input.drawBoxSelect;
    pub const runShortcut = preview_input.runShortcut;

    // The gizmo, the screen-edit handles and the overlay: `preview_gizmo.zig`.
    const refreshScreenLayout = preview_gizmo.refreshScreenLayout;
    pub const beginScreenEdit = preview_gizmo.beginScreenEdit;
    pub const applyScreenDrag = preview_gizmo.applyScreenDrag;
    pub const writeScreenBox = preview_gizmo.writeScreenBox;
    pub const drawScreenHandles = preview_gizmo.drawScreenHandles;
    const drawSelectionOutline = preview_gizmo.drawSelectionOutline;
    pub const gizmoView = preview_gizmo.gizmoView;
    pub const gizmoFrame = preview_gizmo.gizmoFrame;
    pub const selectionCentroid = preview_gizmo.selectionCentroid;
    pub const selectionPivot = preview_gizmo.selectionPivot;
    const loadSnap = preview_gizmo.loadSnap;
    pub const captureDragStart = preview_gizmo.captureDragStart;
    pub const dragSelectionValid = preview_gizmo.dragSelectionValid;
    pub const applyGizmoDrag = preview_gizmo.applyGizmoDrag;
    pub const finishGizmoDrag = preview_gizmo.finishGizmoDrag;
    pub const cancelGizmoDrag = preview_gizmo.cancelGizmoDrag;
    pub const writeTransform = preview_gizmo.writeTransform;
    const buildOverlay = preview_gizmo.buildOverlay;
    pub const buildDebugDraw = preview_gizmo.buildDebugDraw;
    const syncDebugDraw = preview_gizmo.syncDebugDraw;

    /// The screenshot button: `ops.screenshot` at the preview's size with the
    /// active camera, into `.zigame/screenshots/<timestamp>.png` (the op logs the path).
    pub fn takeScreenshot(self: *PreviewPane) void {
        const session = self.scene.session;
        const target = self.scene.target orelse return;
        const path = session.defaultScreenshotPath(session.allocator) catch |err| {
            log.err("screenshot path: {s}", .{@errorName(err)});
            return;
        };
        defer session.allocator.free(path);
        // What the person sees, without a wait for light that is still on its way.
        var lacks_light = false;
        session.ops().screenshot(.{
            .path = path,
            .width = target.width,
            .height = target.height,
            .camera = if (self.scene.active_camera == .game) .game else .editor,
            .lacks_light = &lacks_light,
        }) catch |err| {
            log.err("screenshot failed: {s}", .{@errorName(err)});
            return;
        };
        const copy = self.allocator.dupe(u8, path) catch return;
        if (self.last_screenshot) |old| self.allocator.free(old);
        self.last_screenshot = copy;
        self.screenshot_seq += 1;
    }

    // ─── Direct manipulation ────────────────────────────────────────────────

    /// One checkpoint with a human caption, the same call the chat pane's turn
    /// boundary makes — but with `kind = .direct_edit`, so the subject says
    /// `edit: ` and the history model lists a gizmo drag as a person's edit
    /// rather than as an agent turn (docs/HISTORY.md → "Subject prefixes";
    /// `Session.commitDirection` accepts both, so `Ctrl+Z` still undoes it).
    /// A failure is a log line and a note, never a lost edit: the world
    /// already has the change.
    ///
    /// Its picture is the Session's (`ops/checkpoint_pictures.zig`), as every
    /// checkpoint's is.
    // ─── Dropping a file on the picture (docs/ASSETS.md) ────────────────────

    // Files dropped on the picture: `preview_drop.zig`.
    pub const dropHover = preview_drop.dropHover;
    pub const dropHintText = preview_drop.dropHintText;
    pub const dropFiles = preview_drop.dropFiles;
    pub const noteImport = preview_drop.noteImport;
    pub const dropTargetEntity = preview_drop.dropTargetEntity;
    pub const dropTargetName = preview_drop.dropTargetName;
    pub const dropWorldPoint = preview_drop.dropWorldPoint;
    const planeCross = preview_drop.planeCross;
    const drawDropOutline = preview_drop.drawDropOutline;
    const drawDropPill = preview_drop.drawDropPill;
    const drawLockHint = preview_input.drawLockHint;

    // The sheets the preview opens: `preview_sheets.zig`.
    pub const openAssets = preview_sheets.openAssets;
    pub const closeSheets = preview_sheets.closeSheets;
    pub const toggleShortcuts = preview_sheets.toggleShortcuts;
    pub const toggleSnapshots = preview_sheets.toggleSnapshots;
    pub const sheetOpen = preview_sheets.sheetOpen;
    pub const openedSheet = preview_sheets.openedSheet;
    pub const openSheet = preview_sheets.openSheet;
    pub const putAway = preview_sheets.putAway;
    pub const bringBack = preview_sheets.bringBack;
    pub const openInput = preview_sheets.openInput;
    pub const openSettings = preview_sheets.openSettings;
    pub const openPermissions = preview_sheets.openPermissions;
    pub const openSettingsAt = preview_sheets.openSettingsAt;
    pub const toggleSettings = preview_sheets.toggleSettings;
    pub const openTheme = preview_sheets.openTheme;
    pub const openStyle = preview_sheets.openStyle;
    pub const openCamera = preview_sheets.openCamera;
    pub const openPrefabs = preview_sheets.openPrefabs;
    pub const openSounds = preview_sheets.openSounds;
    pub const openStateGraph = preview_sheets.openStateGraph;
    const drawPrefabsSheet = preview_sheets.drawPrefabsSheet;
    pub const prefabSubject = preview_sheets.prefabSubject;
    pub const showPrefabDrag = preview_sheets.showPrefabDrag;
    pub const placePrefab = preview_sheets.placePrefab;
    pub const makePrefabFromSelection = preview_sheets.makePrefabFromSelection;
    pub const openScreens = preview_sheets.openScreens;
    pub const openScenes = preview_sheets.openScenes;
    pub const openPublish = preview_sheets.openPublish;
    pub const openUpgrade = preview_sheets.openUpgrade;
    pub const openFeatures = preview_sheets.openFeatures;
    pub const openNews = preview_sheets.openNews;
    pub const drawFeaturesSheet = preview_sheets.drawFeaturesSheet;
    const drawPublishSheet = preview_sheets.drawPublishSheet;
    const drawScenesSheet = preview_sheets.drawScenesSheet;
    const noteSceneTarget = preview_sheets.noteSceneTarget;
    pub const afterSceneChange = preview_sheets.afterSceneChange;
    pub const openSceneFile = preview_sheets.openSceneFile;
    pub const saveOpenScenes = preview_sheets.saveOpenScenes;
    const openScreenFile = preview_sheets.openScreenFile;
    const drawCameraSheet = preview_sheets.drawCameraSheet;
    const drawAssetsSheet = preview_sheets.drawAssetsSheet;
    const drawInputSheet = preview_sheets.drawInputSheet;
    const drawSettingsSheet = preview_sheets.drawSettingsSheet;
    pub const takeBlenderCardRequest = preview_sheets.takeBlenderCardRequest;
    pub const takeSignInRequest = preview_sheets.takeSignInRequest;
    pub const takeSetUpRequest = preview_sheets.takeSetUpRequest;
    pub const selectUsersOf = preview_sheets.selectUsersOf;
    const drawShortcutSheet = preview_sheets.drawShortcutSheet;

    // The editing commands: `preview_commands.zig`.
    pub const recordDirectEdit = preview_commands.recordDirectEdit;
    pub const recordDirectEditKeyed = preview_commands.recordDirectEditKeyed;
    pub const recordHistoryAction = preview_commands.recordHistoryAction;
    pub const flushCheckpoint = preview_commands.flushCheckpoint;
    pub const commitLastEdit = preview_commands.commitLastEdit;
    pub const checkpoint = preview_commands.checkpoint;
    pub const recallBookmark = preview_commands.recallBookmark;
    pub const saveBookmark = preview_commands.saveBookmark;
    pub const toggleLogs = preview_commands.toggleLogs;
    pub const setGizmoMode = preview_commands.setGizmoMode;
    pub const frameSelection = preview_commands.frameSelection;
    pub const frameBounds = preview_commands.frameBounds;
    pub const hiddenWidth = preview_commands.hiddenWidth;
    const frameEntity = preview_commands.frameEntity;
    pub const frameScene = preview_commands.frameScene;
    pub const Bounds = preview_commands.Bounds;
    pub const boundsOf = preview_commands.boundsOf;
    pub const selectAllPickable = preview_commands.selectAllPickable;
    pub const deleteSelection = preview_commands.deleteSelection;
    pub const duplicateSelection = preview_commands.duplicateSelection;
    pub const dropSelection = preview_commands.dropSelection;
    pub const saveScene = preview_commands.saveScene;
    pub const undo = preview_commands.undo;
    pub const redo = preview_commands.redo;

    // ─── Box select ─────────────────────────────────────────────────────────

    // ─── Shortcuts (editor/shortcuts.zig owns the table) ────────────────────

    // ─── Camera views (`/camera`, `Ctrl+1…9`) ───────────────────────────────

    // Play, time controls, recordings and snapshots: `preview_play.zig`.
    pub const togglePlay = preview_play.togglePlay;
    const answerQuit = preview_play.answerQuit;
    pub const stopPlay = preview_play.stopPlay;
    pub const stepFrame = preview_play.stepFrame;
    pub const setSpeed = preview_play.setSpeed;
    pub const togglePauseOnError = preview_play.togglePauseOnError;
    pub const editorPose = preview_play.editorPose;
    pub const playFromHere = preview_play.playFromHere;
    pub const followPlayFromHere = preview_play.followPlayFromHere;
    pub const restartFromCheckpoint = preview_play.restartFromCheckpoint;
    const trackErrorPause = preview_play.trackErrorPause;
    pub const toggleRecord = preview_play.toggleRecord;
    pub const stopRecording = preview_play.stopRecording;
    pub const takeRecordingOffer = preview_play.takeRecordingOffer;
    pub const isRecording = preview_play.isRecording;
    pub const takeSnapshot = preview_play.takeSnapshot;
    pub const openSnapshotField = preview_play.openSnapshotField;
    pub const commitSnapshotField = preview_play.commitSnapshotField;
    pub const refreshSnapshotList = preview_play.refreshSnapshotList;
    pub const loadSnapshotNamed = preview_play.loadSnapshotNamed;
    pub const trackPlayState = preview_play.trackPlayState;
    // Record's red control, its notice and Watch: `preview_recording.zig`.
    const stepRecordings = preview_recording.stepRecordings;
    pub const watchRecording = preview_recording.watchRecording;
    pub const notePlayChange = preview_recording.notePlayChange;
    pub const drawRecordingChip = preview_recording.drawRecordingChip;
    pub const drawSnapshotField = preview_play.drawSnapshotField;
    const drawSnapshotSheet = preview_play.drawSnapshotSheet;
    const drawTimeMenu = preview_play.drawTimeMenu;
    pub const timeRow = preview_play.timeRow;

    // ─── Time controls ────────────────────
    //
    // Every one of these is an op call — `step`, `set_time_controls`,
    // `play_from_here`, `restart_from_checkpoint` — the same doors the agent's
    // tools use; what the preview adds is where the person's eyes go next.

    // ─── Recording, snapshots and the perf line ─────────────────────────────
    // docs/TESTING.md "In the editor".

    // The status strip, perf table and log drawer: `preview_status.zig`.
    const setFrameBudget = preview_status.setFrameBudget;
    const updatePerfLine = preview_status.updatePerfLine;
    pub const setNotice = preview_status.setNotice;
    pub const shownNotice = preview_status.shownNotice;
    const drawStatusStrip = preview_status.drawStatusStrip;
    const drawHelpMenu = preview_status.drawHelpMenu;
    pub const netSummary = preview_status.netSummary;
    pub const nowPlaying = preview_status.nowPlaying;
    pub const drawPerfTable = preview_status.drawPerfTable;
    const drawLogDrawer = preview_status.drawLogDrawer;

    // ─── Play-mode edits ────────────────────────────────────────────────────

    /// **Whether the next key is the preview's**, whatever else is up: the game
    /// plays and the person turned to it last, an action waits for the key it is
    /// to have, a drag that Esc cancels is under way, or a menu of its bars is
    /// open.
    pub fn keepsKeys(self: *const PreviewPane, ctx: *const Context) bool {
        return preview_input.gameHasKeys(self, ctx) or self.input.isListening() or
            self.gizmo.isDragging() or self.screen_drag != null or
            self.show_time_menu or self.show_overflow or self.show_debug_menu or self.show_help_menu or
            (if (self.lane_views) |views| views.menuOpen() else false);
    }

    /// What the tour was asked for since the last call (`Tour.follow`).
    pub fn takeTourRequest(self: *PreviewPane) ?tour_steps.Request {
        defer self.tour_requested = null;
        return self.tour_requested;
    }

    /// Words for the chat box since the last call: a feature's sentence to try.
    pub fn takeWordsRequest(self: *PreviewPane) ?[]const u8 {
        defer self.words_requested = null;
        return self.words_requested;
    }

    /// Whether the game was built on the Publish sheet since the last call.
    pub fn takeBuilt(self: *PreviewPane) bool {
        defer self.built = false;
        return self.built;
    }

    /// The pending "you changed N things while playing" offer, taken once.
    pub fn takeKeepOffer(self: *PreviewPane) ?u32 {
        const offer = self.keep_offer orelse return null;
        self.keep_offer = null;
        return offer;
    }

    /// **The drawer's width is the person's, and it outlives the session**:
    /// read from the editor's
    /// settings the first time they are handed over (`.before` the drawer
    /// draws) and written back when a drag of its edge ends (`.after`).
    fn keepDrawerWidth(self: *PreviewPane, when: enum { before, after }) void {
        const store = self.settings_store orelse return;
        switch (when) {
            .before => if (!self.drawer_width_loaded) {
                self.drawer_width_loaded = true;
                self.drawer.chosen_width = store.current.drawer_width;
            },
            .after => if (self.drawer.takeWidthChange()) |change| {
                store.current.drawer_width = change.width;
                store.save();
            },
        }
    }

    // The overlay tool bar: `preview_toolbar.zig`.
    const drawDebugMenu = preview_toolbar.drawDebugMenu;
    const drawToolBar = preview_toolbar.drawToolBar;
    pub const sceneTitle = preview_toolbar.sceneTitle;
    pub const selectionPillText = preview_toolbar.selectionPillText;
    pub const drawTool = preview_toolbar.drawTool;
    pub const drawGizmoChip = preview_toolbar.drawGizmoChip;
    pub const chip = preview_toolbar.chip;
    pub const chipEnabled = preview_toolbar.chipEnabled;
    const drawOverflowSheet = preview_toolbar.drawOverflowSheet;
    pub const toolbarPlan = preview_toolbar.toolbarPlan;
    const drawDivider = preview_toolbar.drawDivider;
};

// ─── The drag, as free functions over a `Session` ────────────────────────────
// Everything one frame of a gizmo drag does, with no pane, no dvui window and
// no GPU device behind it: `PreviewPane` calls these, and `preview_pane_tests`
// drives them against a real `Session` to assert the world delta of a crate
// dragged by a known number of pixels. `processInput` itself cannot run
// headless (it needs a live `dvui` window, a `WidgetData` and a wgpu device for
// the preview target), so this is the layer immediately below it — the same
// calls, in the same order.

/// Which lanes of `Transform` a drag writes: only the ones it changed, so the
/// partial update says what happened rather than restating the object.
/// Direct edits made but not yet committed.
///
/// **A checkpoint is not free.** `ops.checkpoint` writes the scene and runs
/// three git processes: 131 ms at its fastest and 193 ms on average, measured
/// by the ops layer's own benchmark. Doing that on the frame that made the edit
/// means a person adding five cubes from the palette waits a second, in five
/// visible stalls, for something they never asked for — so the edit lands now
/// and the commit follows, once nothing new has arrived for
/// `checkpoint_quiet_seconds`.
///
/// A burst becomes ONE checkpoint, and how it is worded says what happened:
///
///  - one edit — its own caption ("Hid Cube_3");
///  - the **same** caption N times ("Duplicated Cube_4" pressed five times) —
///    `Duplicated Cube_4 ×5`, because "Duplicated 2 entities" describes an
///    action nobody performed and names nothing a person can recognise;
///  - the same verb over different subjects — "Added 3 entities";
///  - anything else — "3 edits", because inventing a sentence that covers a
///    rename and a delete would be a lie on the row that says it.
///
/// **A repeated edit of ONE field is not a burst at all.** A slider dragged for
/// a second writes a `set_component` every frame, and each of them arrives here
/// with the same `key` (`inspect_drawer.fieldEditKey`): the caption is replaced
/// with the newest value and the count does not move, so the checkpoint reads
/// "Set Ball Rigidbody.mass to 3.2" rather than "60 edits".
///
/// Pure: no session, no clock of its own — the pane hands it `now`. That is
/// what makes the coalescing rule testable without a frame.
pub const PendingCheckpoint = struct {
    /// Longest caption kept, the same cap a `DirectEdits` row has.
    pub const caption_bytes: usize = context_mod.DirectEdits.caption_bytes;

    caption: [caption_bytes]u8 = @splat(0),
    caption_len: usize = 0,
    /// The first word of the first caption ("Added", "Deleted"), and whether
    /// every caption since has started with it.
    verb_len: usize = 0,
    same_verb: bool = true,
    /// Every caption in the burst has been byte-identical.
    same_caption: bool = true,
    /// The burst holds at least one FIELD edit. Those captions are about a
    /// field ("Set Ball Rigidbody.mass to 3.2"), so counting them as entities
    /// ("Set 2 entities") would describe something that did not happen.
    any_field: bool = false,
    /// The identity of the last edit added, or 0 when it had none.
    key: u64 = 0,
    /// How many edits are waiting.
    count: u32 = 0,
    /// `Context.now` of the newest edit in the burst.
    last: f64 = 0,

    /// True while a commit is owed — what the status strip's "saving…" reads.
    pub fn isPending(self: *const PendingCheckpoint) bool {
        return self.count > 0;
    }

    /// Add one edit to the burst. `key` is non-zero for an edit that can repeat
    /// (one field of one component); a repeat replaces rather than counts.
    pub fn add(self: *PendingCheckpoint, caption: []const u8, key: u64, now: f64) void {
        if (caption.len == 0) return;
        self.last = now;
        // The same field again: keep the newest wording, keep the count.
        if (self.count > 0 and key != 0 and key == self.key) {
            self.replaceCaption(caption);
            return;
        }
        self.key = key;
        self.count += 1;
        if (key != 0) self.any_field = true;
        if (self.count == 1) {
            self.replaceCaption(caption);
            self.verb_len = firstWordLen(caption);
            self.same_verb = true;
            self.same_caption = true;
            return;
        }
        if (!std.mem.eql(u8, caption, self.caption[0..self.caption_len])) self.same_caption = false;
        if (firstWordLen(caption) != self.verb_len or
            !std.mem.eql(u8, caption[0..firstWordLen(caption)], self.caption[0..self.verb_len]))
        {
            self.same_verb = false;
        }
    }

    fn replaceCaption(self: *PendingCheckpoint, caption: []const u8) void {
        const length = @min(caption.len, caption_bytes);
        @memcpy(self.caption[0..length], caption[0..length]);
        self.caption_len = length;
    }

    /// True once the burst has been quiet long enough to commit.
    pub fn isDue(self: *const PendingCheckpoint, now: f64) bool {
        return self.count > 0 and now - self.last >= checkpoint_quiet_seconds;
    }

    /// The caption for the whole burst, and reset. Null when nothing is owed.
    /// `buffer` holds the answer when it had to be written.
    pub fn take(self: *PendingCheckpoint, buffer: []u8) ?[]const u8 {
        if (self.count == 0) return null;
        defer self.* = .{};
        if (self.count == 1) {
            const length = @min(self.caption_len, buffer.len);
            @memcpy(buffer[0..length], self.caption[0..length]);
            return buffer[0..length];
        }
        // The same words N times: say so, and keep the words.
        if (self.same_caption and self.caption_len > 0) {
            return std.fmt.bufPrint(buffer, "{s} ×{d}", .{ self.caption[0..self.caption_len], self.count }) catch
                self.caption[0..self.caption_len];
        }
        if (self.same_verb and self.verb_len > 0 and !self.any_field) {
            return std.fmt.bufPrint(buffer, "{s} {d} entities", .{ self.caption[0..self.verb_len], self.count }) catch
                self.caption[0..self.caption_len];
        }
        return std.fmt.bufPrint(buffer, "{d} edits", .{self.count}) catch "Several edits";
    }

    /// Characters up to the first space — the verb a caption opens with.
    fn firstWordLen(caption: []const u8) usize {
        return std.mem.indexOfScalar(u8, caption, ' ') orelse caption.len;
    }
};

// ─── What `Home` frames, and from where ─────────────────────────────────────

/// **What the scene is, as a box.** The union of every drawable entity's pick
/// volume, turned back into the sphere `frameBounds` wants — and the ground is
/// left out whenever there is anything else to look at.
///
/// Why not `boundsOf` (the centroid, then the farthest surface): a bounding
/// sphere of a set of spheres is loose to begin with, and the sandbox's floor
/// is a 10 m `plane` carrying a 7.07 m sphere centred on the origin. Three
/// crates within a metre of each other came out as an 8 m object with its
/// centre under the floor, so `Home` put the camera 19 m away and looking at
/// mostly nothing. A ground plane is a backdrop; it is framed only when it is
/// all there is.
/// **Does this entity name this asset?** Every string field of every component
/// it carries, compared with the project-relative path.
///
/// Generic on purpose (the rule `assets/usage.zig` follows for the where-used
/// count): a component whose file lives in a field nobody here has heard of is
/// still found, because the question is asked of the METADATA rather than of a
/// list of field names.
pub fn entityNamesAsset(session: *const Session, entity: api.Entity, path: []const u8) bool {
    for (session.registry.allMetas()) |*meta| {
        const ptr = session.world.getComponentByMeta(entity, meta) orelse continue;
        for (meta.fields) |*descriptor| {
            if (descriptor.field_type != .string) continue;
            if (std.mem.eql(u8, field_access.readString(ptr, descriptor), path)) return true;
        }
    }
    return false;
}

pub fn sceneBounds(world: *const world_mod.World) ?PreviewPane.Bounds {
    var low = math.vec3(0, 0, 0);
    var high = math.vec3(0, 0, 0);
    var found = false;
    // Two passes rather than one: the ground is the fallback, so it may only
    // widen the box when nothing else did.
    for ([2]bool{ false, true }) |include_ground| {
        var iterator = world.entityIterator();
        while (iterator.next()) |entity| {
            const sphere = inspect_drawer.entitySphere(world, entity) orelse continue;
            if (sphere.ground != include_ground) continue;
            const radius = math.splat3(sphere.radius);
            if (!found) {
                low = sphere.center - radius;
                high = sphere.center + radius;
                found = true;
                continue;
            }
            low = @min(low, sphere.center - radius);
            high = @max(high, sphere.center + radius);
        }
        if (found) break;
    }
    if (!found) return null;
    const center = (low + high) * math.splat3(0.5);
    return .{ .center = center, .radius = @max(math.length3(high - center)[0], 0.25) };
}

/// Radians below which the camera counts as looking along the ground.
const level_pitch: f32 = math.toRadians(4.0);
/// What `Home` tips a level camera to, so the scene is seen from above rather
/// than edge-on. Shallow enough to keep the horizon in frame.
const framing_pitch: f32 = math.toRadians(-30.0);

/// The pitch `Home` frames from: **whatever the camera was already doing**,
/// unless that is level with the ground, where the whole scene projects onto
/// one stripe across the middle of the picture and nothing about it can be
/// read. A deliberate angle — looking up at a tower, straight down on a
/// top-down map — is never overridden.
pub fn framingPitch(pitch: f32) f32 {
    if (@abs(pitch) >= level_pitch) return pitch;
    return framing_pitch;
}

/// **How much room the `F1` sheet gives a description**, in logical pixels:
/// the sheet minus its padding, the chord column, the gap between them and the
/// scroll bar dvui draws OVER the content. Exposed so a test can measure the
/// real font against it rather than a screenshot being the only witness that
/// the right column reads "Add to or remove from the selectio…".
pub fn shortcutDescriptionWidth() f32 {
    const theme = ds.tokens.current;
    return shortcut_sheet_width - 2 * theme.space_lg - shortcut_key_width - theme.space_md - shortcut_scrollbar_width;
}

/// The same for the chord column.
pub fn shortcutKeyWidth() f32 {
    return shortcut_key_width;
}

/// "Undid: Set Cube_2 Transform.position.x to 2.5" — what the strip says and
/// what the agent's context ring remembers after a history op. The verb is the
/// person's ("Undid", "Redid"); the rest is the caption the checkpoint was
/// made with, so the answer to "what did I just do" is in the same words the
/// edit was.
pub fn historyActionCaption(buffer: []u8, verb: []const u8, what: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}: {s}", .{ verb, what }) catch verb;
}

/// **One direct edit becomes one checkpoint**: save the scene, commit it as
/// `edit: <caption>`, and take the thumbnail the strip shows.
///
/// A free function rather than a method because history has nothing to do with
/// a render target: a test can drive the whole chain a person's edit takes —
/// caption, `PendingCheckpoint`, commit — on a machine with no GPU, which is
/// where the proof that a field edit is a checkpoint belongs
/// (`field_edit_tests.zig`).
pub fn commitDirectEdit(session: *Session, allocator: std.mem.Allocator, caption: []const u8) void {
    const result = session.ops().checkpoint(allocator, .{
        .summary = caption,
        .kind = .direct_edit,
    }) catch |err| {
        log.err("checkpoint: {s}", .{@errorName(err)});
        return;
    };
    defer Session.freeCheckpointResult(allocator, result);
}

pub const Lanes = struct { position: bool = false, rotation: bool = false, scale: bool = false };

pub fn lanesFor(delta: gizmo_mod.Delta) Lanes {
    return switch (delta) {
        .translate => .{ .position = true },
        // A rotation about the selection's centroid moves every member of a
        // set, and turns each of them.
        .rotate => .{ .position = true, .rotation = true },
        .scale => .{ .position = true, .scale = true },
    };
}

/// Apply `delta` to every captured start transform and write the results.
/// `entities` and `starts` are parallel; `frame` is the gizmo frame captured at
/// the press (its origin is the pivot, its basis the axes).
pub fn applyDragToWorld(
    session: *Session,
    entities: []const api.Entity,
    starts: []const Transform,
    frame: gizmo_mod.Frame,
    delta: gizmo_mod.Delta,
    play_log: ?*context_mod.PlayEditLog,
) void {
    const lanes = lanesFor(delta);
    for (entities, starts) |entity, start| {
        // The whole drag is world space — the snapshot, the pivot and the
        // basis — and the scene file stores LOCALS, so the result goes back
        // through `localOf` before it is written. An unparented entity gets
        // its own value back untouched, byte for byte.
        const next = gizmo_mod.applyDelta(start, frame.origin, frame.basis, delta);
        const local = world_matrices.localOf(&session.world, entity, next);
        writeTransformTo(session, entity, local, lanes, play_log);
    }
}

/// Write a `Transform` through `ops.setComponent` as a partial update, built by
/// the engine's own serializer from the component's registered descriptors —
/// the drawer's rule, so a drag can never invent a format the agent's tools do
/// not already speak. While the scene is playing the same write is recorded for
/// the Keep card.
pub fn writeTransformTo(
    session: *Session,
    entity: api.Entity,
    value: Transform,
    lanes: Lanes,
    play_log: ?*context_mod.PlayEditLog,
) void {
    var buffer: [transform_json_bytes]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    var stringify: serialization.Stringify = .{ .writer = &writer };
    const bytes: [*]const u8 = @ptrCast(std.mem.asBytes(&value).ptr);
    stringify.beginObject() catch return;
    for (components.transform_meta.fields, 0..) |*descriptor, index| {
        const wanted = switch (index) {
            0 => lanes.position,
            1 => lanes.rotation,
            2 => lanes.scale,
            else => false,
        };
        if (!wanted) continue;
        stringify.objectField(descriptor.name) catch return;
        serialization.writeField(&stringify, descriptor, bytes) catch return;
    }
    stringify.endObject() catch return;
    const json = writer.buffered();
    session.ops().setComponent(.{
        .entity = entity,
        .component = components.transform_meta.name,
        .fields_json = json,
    }) catch |err| {
        log.err("transform: {s}", .{@errorName(err)});
        return;
    };
    if (session.play_state != .stopped) {
        if (play_log) |live| live.record(entity, components.transform_meta.name, json);
    }
}

test {
    _ = follow_scroll;
    _ = pointer_lock;
    _ = frame_readout;
    // The inspect drawer's four corners, read from a rendered frame. Named
    // here, where a filtered run finds it (`inspect_drawer.zig` is reached
    // lazily).
    _ = @import("drawer_corners_tests.zig");
    _ = @import("lane_views.zig");
    // The state graph sheet, its layout and its doors.
    _ = @import("state_graph_sheet.zig");
    _ = @import("merge_sheet.zig");
    _ = screen_edit;
    _ = @import("screen_editor_tests.zig");
    _ = @import("save_slots_editor_tests.zig");
    _ = @import("play_keys_tests.zig");
    _ = @import("popover_over_preview_tests.zig");
    _ = @import("play_camera_tests.zig");
    _ = @import("play_quit_tests.zig");
    _ = @import("status_strip_tests.zig");
    _ = @import("net_pill_tests.zig");
    _ = @import("game_screen_picture_tests.zig");
    _ = @import("selection_sync_tests.zig");
    _ = @import("preview_pane_tests.zig");
    // An agent's HDRI sky set while the preview draws (no GPU error).
    _ = @import("hdri_live_tests.zig");
    // Time controls through the pane harness.
    _ = @import("time_controls_tests.zig");
    // Snapshot and Load snapshot, clicked.
    _ = @import("snapshot_buttons_tests.zig");
    // Record and Stop, and what the person sees of the recording.
    _ = @import("record_flow_tests.zig");
    // Named here too: a filtered build finds a test file from a root alone.
    _ = @import("recordings_tests.zig");
    _ = @import("video_maker_tests.zig");
    // Checkpoints made with the agent's tool, and the picture each leaves.
    _ = @import("checkpoint_pictures_ui_tests.zig");
    // Reached only through this pane, so named here or their tests never run
    // (a plain `@import` does not pull in a file's test block).
    _ = @import("harness_cards.zig");
    _ = @import("recorder.zig");
    // The `/scenes` sheet and the tree grouped by scene.
    _ = @import("scenes_sheet.zig");
    // The `/publish` sheet.
    _ = @import("publish_sheet.zig");
    // The `/style` sheet: every art style as a swatch.
    _ = @import("style_sheet.zig");
    // The debug-draw menu and its pane-harness tests.
    _ = @import("debug_menu.zig");
    _ = @import("debug_draw_tests.zig");
}
