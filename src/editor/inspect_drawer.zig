//! The inspect drawer: the one
//! piece of chrome besides the two panes, hidden until asked for. It slides over
//! the preview's right edge and shows the selected entity's components, every
//! field generated from the Component Registry's `FieldDescriptor`s — the same
//! metadata the serializer, the JSON Schema and the MCP tools read, so a new
//! component is editable here the day it is registered, with no UI code.
//!
//! The parts, by file:
//!
//! 1. **Picking** (pure, `drawer_picking.zig`): a ray through a preview pixel,
//!    tested against one bounding sphere per entity. `pick` is the selection
//!    rule — the nearest non-ground hit wins, ground planes only when nothing
//!    else is hit — and `projectSphere` turns the winner back into the screen
//!    box the preview outlines. No GPU state is involved: the camera matrices
//!    come from `preview_scene.PreviewScene.cameraMatrices`.
//! 2. **The field → widget mapping** (pure, `drawer_fields.zig`): `widgetFor` is
//!    the whole table, and it is exhaustive over `FieldType`, so an unmapped type
//!    is a compile error. Several entities selected is `drawer_multi.zig`.
//! 2b. **The add palette and the row rules** (pure, `drawer_rules.zig`): what the
//!    `+` button offers and the JSON each entry spawns; what a plain / Shift /
//!    Ctrl click on a tree row does to the selection; which of a dragged set may
//!    legally land under a row; what the Delete button says and when it is
//!    armed. All unit-tested without a frame. The measured geometry (panel and
//!    drawer measures, lane widths, the tree's window) is `drawer_layout.zig`.
//! 3. **`InspectDrawer`**: the drawn state machine — its state here, its
//!    drawing in `drawer_tree.zig` (the scene tree), `drawer_panel.zig` (the
//!    property panel), `drawer_field_rows.zig` (one field's row and its commit),
//!    `drawer_reactions.zig` (the Reactions rows), `drawer_variations.zig` (a
//!    Spawner's Variations rows), `drawer_import.zig` (the
//!    Import settings card) and `drawer_widgets.zig` (the small widgets),
//!    each method re-declared on the struct. Every edit goes out through
//!    `ops.setComponent` as a partial JSON update built by the engine's own
//!    serializer (`scene/serialization.zig`), so the drawer cannot invent a
//!    format the agent's tools do not speak, and hot reload, play/stop and the
//!    checkpoint semantics stay the engine's.
//!
//! Renaming goes the same way: `ops.rename` (the `rename` MCP tool, `zigame
//! scene <dir> rename <id> <name>`), so a click, a CLI call and the agent all
//! land in the one place — and so do the tree's own verbs: the eye is
//! `ops.setComponent` on `MeshRenderer.visible`, `+` is `ops.spawn`, `Ctrl+D` is
//! `ops.duplicate`, a drop is `ops.reparent`, Delete is `ops.destroy` per entity
//! of the subtree. The only thing the drawer keeps to itself is the **lock**,
//! which is a view rule (not pickable), not scene data.
//!
//! The tree's model — rows, order, depth, the filter, expand/collapse and the
//! lock set — is `scene_tree.zig`, and the hierarchy maths behind reparenting
//! and duplicating is `../scene/hierarchy.zig`. Both are pure and tested; the
//! drawer's files are layout and events over them.
//! **Text on the glass.** The drawer is a `ds.glass` panel over the picture, and
//! the design system's rule for a frosted surface is that every text style
//! moves up one rung: the quiet end of the ladder is tuned to disappear against
//! an opaque dark surface, and over a bright blur it does exactly that. The
//! rule is `ds.onGlass`, reached here as `theme_dvui.onGlass(style)` — so it is
//! APPLIED at every call site rather than remembered as "use text_muted where
//! you meant text_ghost". Nothing in the drawer's files names a `theme.text_*`
//! colour.
const std = @import("std");
const shortcuts = @import("shortcuts.zig");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const euler = @import("../math/euler.zig");
const layout = @import("layout.zig");
const import_card = @import("import_card.zig");
const panel_cards = @import("panel_cards.zig");
const transcript_window = @import("transcript_window.zig");
const import_settings = @import("../assets/import_settings.zig");
const png = @import("../image/png.zig");
const theme_dvui = @import("theme_dvui.zig");
const motion = @import("motion.zig");
const keyboard_focus = @import("keyboard_focus.zig");
const scene_set = @import("../scene/scene_set.zig");
/// Only for `noteTextWidth`: what a field shows and how wide that is, so the
/// layout lint can say "this box is narrower than its value" (`ui_lint.clipped`).
const ui_dump = @import("ui_dump.zig");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const field_access = @import("../ecs/field_access.zig");
const serialization = @import("../scene/serialization.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const Transform = @import("../math/transform.zig").Transform;
const gizmo = @import("gizmo.zig");
const scene_tree = @import("scene_tree.zig");
const tag_chip = @import("tag_chip.zig");
const tag_colors = @import("../project/tag_colors.zig");
const entity_filter = @import("../scene/entity_filter.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const model_bounds = @import("../assets/model_bounds.zig");
const context_mod = @import("context.zig");
const reactions_editor = @import("reactions_editor.zig");
const environment_card = @import("environment_card.zig");
const validate = @import("../project/validate.zig");
const Context = context_mod.Context;
const Selection = context_mod.Selection;

const World = world_mod.World;
const Entity = api.Entity;
const Vec = math.Vec;
const Mat = math.Mat;
const FieldDescriptor = component_meta.FieldDescriptor;
const FieldType = component_meta.FieldType;
const ComponentMeta = component_meta.ComponentMeta;
const SceneTree = scene_tree.SceneTree;
const log = @import("../util/log.zig").scoped(.inspect);
const prefab_card = @import("prefab_card.zig");
const prefab_mod = @import("../scene/prefab.zig");
const package_behaviours = @import("../packages/behaviours.zig");
const drawer_picking = @import("drawer_picking.zig");
const drawer_fields = @import("drawer_fields.zig");
const drawer_multi = @import("drawer_multi.zig");
const drawer_rules = @import("drawer_rules.zig");
const drawer_sections = @import("drawer_sections.zig");
const drawer_layout = @import("drawer_layout.zig");
const drawer_tree = @import("drawer_tree.zig");
const drawer_panel = @import("drawer_panel.zig");
const drawer_import = @import("drawer_import.zig");
const drawer_reactions = @import("drawer_reactions.zig");
const drawer_variations = @import("drawer_variations.zig");
const drawer_field_rows = @import("drawer_field_rows.zig");
const drawer_widgets = @import("drawer_widgets.zig");

/// Drawer width in logical pixels (a drawer, never a dock):
/// what it is drawn at over any picture wide enough to spare it, and the widest
/// it grows to on its own. A narrower picture gets a narrower drawer
/// (`widthFor`), and a person can drag its edge (`chosen_width`).
pub const width: f32 = 360;
/// **The narrowest the drawer is ever drawn**, in logical pixels: the width at
/// which every built-in component's card still fits its measured label column
/// beside its lanes (`drawer_width_tests.zig` holds it to that). Narrower, the
/// grid would elide a name or clip a lane, which is worse than covering more
/// of the picture.
pub const min_width: f32 = 320;
/// **The widest a person may drag it to**, in logical pixels.
pub const max_width: f32 = 560;
/// **The share of the picture the drawer takes on its own**, before `min_width`
/// and `width` clamp it: two fifths. It keeps the full 360 over the 958 px
/// picture every fixture and the lint baseline are measured in, and hands a
/// smaller window's picture back.
pub const picture_share: f32 = 0.4;
/// **The most of the picture a dragged drawer may cover.** A person can make
/// it wide; they cannot make it swallow the picture it inspects.
pub const max_picture_share: f32 = 0.75;
/// **How wide the drawer's grabbable left edge is**, in logical pixels: over
/// its border and padding, where no row reaches (`dragEdge`).
pub const edge_grip: f32 = 6;
/// A drag let go within this many logical pixels of the picture's own share
/// hands the width back to it (`chosen_width` = null), so a person can undo a
/// drag by dragging back.
pub const edge_snap: f32 = 4;

/// **How wide the drawer is over a picture `picture_w` logical pixels wide**:
/// the person's own width when they dragged one (`chosen`), otherwise the
/// picture's share — never under `min_width`, never over `width` on its own,
/// and a dragged width never over `max_width` or `max_picture_share` of the
/// picture. Snapped to a physical pixel. Pure, so the rule is a unit test.
pub fn widthFor(picture_w: f32, chosen: ?f32, scale: f32) f32 {
    if (!std.math.isFinite(picture_w) or picture_w <= 0) return width;
    const wanted = if (chosen) |dragged|
        (if (std.math.isFinite(dragged)) dragged else width)
    else
        @min(width, picture_w * picture_share);
    const ceiling = @max(min_width, @min(max_width, picture_w * max_picture_share));
    return layout.snapAt(std.math.clamp(wanted, min_width, ceiling), scale);
}
/// Slide in/out duration in seconds: the design system's `normal` (200 ms),
/// like every panel (docs/EDITOR.md → "Motion").
pub const slide_seconds: f32 = @as(f32, @floatFromInt(ds.motion.normal)) / 1_000_000;
/// **The most rows the scene tree ever shows**, so the list never ends on a
/// half one and a tall window does not give the tree a screenful it has no use
/// for.
pub const tree_rows_max: f32 = 8;
/// **The fewest it asks for.** A list that cannot show three rows cannot show
/// a row, its parent and its sibling, which is the smallest thing a tree is
/// FOR — so this wins over the fraction below. It does NOT win over the
/// footer: in a drawer too short for both, the tree gives rows back down to
/// `tree_rows_least` (ruled 2026-09-24, `treeListHeight`).
pub const tree_rows_min: f32 = 3;
/// **The fewest it ever shows**: one row — the selected entity's own, with
/// the list scrolling to it. Only a drawer too short for three rows AND the
/// panel's guarantee gets this few (1280 x 720 at 175 %, where the tool bar's
/// row leaves the drawer 320 px tall, gets two).
pub const tree_rows_least: f32 = 1;
/// **The most of the drawer's height the tree's whole block may take.**
///
/// The tree used to be a FIXED block of eight rows (282 logical px with its
/// filter field, paddings and frame), which is fine in a tall window and
/// swallows a short one: at the editor's default 1280 x 720 window on a 175 %
/// display the drawer is 411 logical px, the header takes 45, and the 282 left
/// 84 for a name row of 52, a property panel and an 81 px footer — so the
/// inspector showed a tree and NO property panel at all (measured 2026-09-05).
/// The tree is one of two things in the drawer and it may have two fifths of
/// it; the panel is guaranteed the rest (`treeListHeight`).
pub const tree_block_fraction: f32 = 0.4;
/// The tallest the tree's list is ever drawn: `tree_rows_max` whole rows.
pub const tree_height: f32 = tree_rows_max * row_height;
/// **One tree row, in logical pixels.** Fixed on purpose: a uniform row height
/// is what lets the list be windowed by arithmetic (`visibleRowWindow`) instead
/// of by measuring five thousand widgets that are not on screen.
///
/// It is **28**, the design system's `sm` control height, and that is the whole
/// reason: a row of 22 squeezed the eye, the lock and the `⋯` into 28 × 22
/// buttons whose 11 px icon had 5 px of content rect to draw in — clipped
/// glyphs, and a click target four pixels under the 24 px floor
/// (`ui_lint.min_hit_target`). A row is as tall as the controls in it.
pub const row_height: f32 = 28;
/// Logical pixels one level of nesting indents a row by.
pub const indent_step: f32 = 12;
/// Rows drawn above and below the viewport, so a fast scroll never shows a gap.
pub const row_overscan: usize = 3;
/// Width reserved for a row's eye / lock / menu buttons — the same 28 as their
/// height, so the button that is there and the space where one is not line up.
pub const row_button_width: f32 = 28;
/// A second click within this many seconds (and `double_click_slop` pixels)
/// counts as a double click, which opens the drawer.
pub const double_click_seconds: f64 = 0.4;
pub const double_click_slop: f32 = 6;
/// A left press that travels further than this is a drag, not a click.
pub const click_slop: f32 = 5;
/// How long "Delete entity" stays armed after the first click.
pub const delete_arm_seconds: f64 = 4;

// ─── 1. Picking ─────────────────────────────────────────────────────────────
// In `drawer_picking.zig`; re-declared here.
pub const Ray = drawer_picking.Ray;
pub const Sphere = drawer_picking.Sphere;
pub const rayThroughPixel = drawer_picking.rayThroughPixel;
pub const raySphere = drawer_picking.raySphere;
pub const unknown_mesh_radius = drawer_picking.unknown_mesh_radius;
pub const meshRadius = drawer_picking.meshRadius;
pub const isGroundMesh = drawer_picking.isGroundMesh;
pub const entitySphere = drawer_picking.entitySphere;
pub const max_drop = drawer_picking.max_drop;
pub const meshExtent = drawer_picking.meshExtent;
pub const localBox = drawer_picking.localBox;
pub const entityBounds = drawer_picking.entityBounds;
pub const rayHit = drawer_picking.rayHit;
pub const Drop = drawer_picking.Drop;
pub const dropToSurface = drawer_picking.dropToSurface;
pub const pick = drawer_picking.pick;
pub const projectSphere = drawer_picking.projectSphere;
pub const projectEntity = drawer_picking.projectEntity;

// ─── 2. Field → widget mapping ──────────────────────────────────────────────
// In `drawer_fields.zig`; re-declared here.
pub const Widget = drawer_fields.Widget;
pub const hasRange = drawer_fields.hasRange;
pub const widgetFor = drawer_fields.widgetFor;
pub const fieldLabel = drawer_fields.fieldLabel;
pub const value_margin = drawer_fields.value_margin;
pub const measureColumn = drawer_fields.measureColumn;
pub const columnWidthFor = drawer_fields.columnWidthFor;
pub const columnWidthIn = drawer_fields.columnWidthIn;
pub const RowLayout = drawer_fields.RowLayout;
pub const rowLayout = drawer_fields.rowLayout;
pub const labelWanted = drawer_fields.labelWanted;
pub const isQuaternionField = drawer_fields.isQuaternionField;
pub const laneCount = drawer_fields.laneCount;
pub const number_text_max = drawer_fields.number_text_max;
pub const writeExactNumberText = drawer_fields.writeExactNumberText;
pub const widestNumberText = drawer_fields.widestNumberText;
pub const writeNumberText = drawer_fields.writeNumberText;
pub const number_display_max = drawer_fields.number_display_max;
pub const writeIntText = drawer_fields.writeIntText;
pub const widestIntText = drawer_fields.widestIntText;
pub const parseNumberText = drawer_fields.parseNumberText;
pub const parseIntText = drawer_fields.parseIntText;
pub const committedNumber = drawer_fields.committedNumber;
pub const committedInt = drawer_fields.committedInt;
pub const count_text_max = drawer_fields.count_text_max;
pub const countText = drawer_fields.countText;
pub const subjectText = drawer_fields.subjectText;

/// **The height of one control**, and so of one row of the property grid and
/// one row of the scene tree: the design system's `sm` size. Everything in a
/// row is either this tall or centred in it.
pub const control_height: f32 = 28;

/// **The smallest the property panel's viewport claims to need.**
///
/// A scroll area's MINIMUM size is its whole content height (dvui), so the
/// panel is drawn inside a box that caps what it reports to the drawer's
/// column at this. It is a FLOOR, not a height: the box is `.expand`ed, so it
/// still takes everything the header, the tree, the name row and the footer
/// leave — the cap only stops the cards from claiming the footer's rows too
/// (`drawEntity`, and the ⚠ there).
pub const panel_floor: f32 = 25;

/// How many cards one entity's panel remembers the top edge of, for
/// `PageUp`/`PageDown` (`panelPage`). Every registered component plus the
/// Import-settings card, with room to spare; past it the page keys fall back to
/// a plain viewport-sized page, which is what they would have done anyway.
pub const panel_card_max: usize = 32;

// ─── 2a. Several selected: the set the cards edit ───────────────────────────
// In `drawer_multi.zig`; re-declared here.
const Mixed = drawer_multi.Mixed;
pub const sharedBy = drawer_multi.sharedBy;
pub const carriedBy = drawer_multi.carriedBy;
pub const mixedLanes = drawer_multi.mixedLanes;
pub const copyField = drawer_multi.copyField;
pub const setShownLane = drawer_multi.setShownLane;
pub const committedMixedNumber = drawer_multi.committedMixedNumber;
pub const committedMixedInt = drawer_multi.committedMixedInt;
pub const setSubjectText = drawer_multi.setSubjectText;
pub const fieldEditKeySet = drawer_multi.fieldEditKeySet;

// ─── 2b. The add palette ────────────────────────────────────────────────────
// In `drawer_rules.zig`; re-declared here.
pub const PaletteKind = drawer_rules.PaletteKind;
pub const PaletteEntry = drawer_rules.PaletteEntry;
const search_field = @import("search_field.zig");
pub const palette = drawer_rules.palette;
/// The search over it, and its clear button.
pub const palette_search_tag = "palette.search";
pub const palette_search_clear_tag = "palette.search.clear";
pub const palette_json_bytes = drawer_rules.palette_json_bytes;
pub const spawnJson = drawer_rules.spawnJson;
pub const applyRowClick = drawer_rules.applyRowClick;
pub const visibleJson = drawer_rules.visibleJson;
pub const recordPlayEdit = drawer_rules.recordPlayEdit;
pub const recordPlayRemoval = drawer_rules.recordPlayRemoval;
pub const deleteArmed = drawer_rules.deleteArmed;
pub const deleteCaption = drawer_rules.deleteCaption;
pub const rowMenuTarget = drawer_rules.rowMenuTarget;
pub const followTarget = drawer_rules.followTarget;
pub const followSettled = drawer_rules.followSettled;
pub const dropTargetRow = drawer_rules.dropTargetRow;
pub const paletteDestination = drawer_rules.paletteDestination;
pub const palette_under_tag = drawer_rules.palette_under_tag;
pub const palette_at_root_tag = drawer_rules.palette_at_root_tag;
pub const paletteRowPhrases = drawer_rules.paletteRowPhrases;
pub const reparentTargets = drawer_rules.reparentTargets;

// ─── 3. The drawer ──────────────────────────────────────────────────────────

/// The largest component the registry can hold, so one field edit can be staged
/// on the stack. Computed from the built-ins; a bigger component is refused
/// (logged) rather than smashing the buffer.
pub const max_component_bytes = blk: {
    var largest: usize = 64;
    for (components.builtin_metas) |meta| largest = @max(largest, meta.size);
    break :blk largest;
};

/// Longest string a `.string` field can hold, over the built-ins.
pub const max_string_bytes = blk: {
    @setEvalBranchQuota(20_000);
    var largest: usize = 32;
    for (components.builtin_metas) |meta| {
        for (meta.fields) |descriptor| {
            if (descriptor.field_type == .string) largest = @max(largest, descriptor.capacity);
        }
    }
    break :blk largest;
};

/// Every string field of every built-in at once: an entity carrying all of them
/// still gets an editor per field, with no allocation.
const text_slot_count = blk: {
    // Every field of every built-in: past the default 1000 branches.
    @setEvalBranchQuota(20_000);
    var count: usize = 0;
    for (components.builtin_metas) |meta| {
        for (meta.fields) |descriptor| {
            if (descriptor.field_type == .string) count += 1;
        }
    }
    // Plus the two the name and the search field use, plus one per text column
    // of every reaction row a card can show at once (`event`, `target`,
    // `value` × `reactions.capacity`).
    break :blk count + 2 + 3 * components.reactions.capacity;
};

/// Entities offered in an entity-reference picker. Sized so that "pick the
/// entity this field points at" is not silently limited by the drawer: 64 cut
/// the list off in any real scene, with no sign that it had (the sandbox
/// template alone is a handful, but a level is thousands). The dropdown's
/// open menu is a `ScrollAreaWidget`, so a long list scrolls rather than
/// overflowing the window; the cost is `entity_pick_limit * (16 + 4)` bytes of
/// scratch inside the drawer, which lives in the heap-allocated
/// `ProjectRuntime`, not on a frame's stack.
pub const entity_pick_limit = 4096;
/// Components offered by "Add component".
/// Entries the Add-component picker holds: every component the entity does not
/// have, plus one group heading per category and the invitation at the top,
/// then the Scripts group — the project's behaviours and every package's
/// (`fillAddChoices`).
pub const add_limit = 160 + 1 + max_listed_behaviours;

/// **Behaviours the Add-component list offers**, the project's own
/// `scripts/*.lua` and every package's (`packages/behaviours.zig`).
pub const max_listed_behaviours = 48;
/// A behaviour's path is a `Script.path`: at most 127 bytes.
pub const behaviour_path_capacity = 128;
/// "coin.lua · coins", cut to fit.
const behaviour_label_capacity = 96;
/// The Add-component group the behaviours are listed under.
pub const scripts_group_title = "Scripts";

/// **The order the Add-component picker's groups come in, and what each is
/// called.** The KEY is the component's own `ComponentMeta.category`, so
/// nothing here decides what a component is — this table only decides where the
/// group sits and how its heading reads. A category with no entry here is
/// simply not offered, which is the loud failure: a new category shows up
/// missing rather than in an arbitrary place.
pub const category_order = [_]struct { key: []const u8, title: []const u8 }{
    .{ .key = "Transform", .title = "Transform" },
    .{ .key = "Rendering", .title = "Rendering" },
    .{ .key = "Physics", .title = "Physics" },
    .{ .key = "Behaviour", .title = "Behaviours" },
    .{ .key = "Game", .title = "Game" },
    .{ .key = "Network", .title = "Network" },
    .{ .key = "Audio", .title = "Audio" },
    .{ .key = "Animation", .title = "Animation" },
    .{ .key = "Effects", .title = "Effects" },
    .{ .key = "UI", .title = "UI" },
    .{ .key = "Scripting", .title = "Scripting" },
    .{ .key = "General", .title = "General" },
};

/// The dvui tag the Add-component picker carries, so a scenario can open it
/// with a real mouse.
pub const add_component_tag = "add-component";
/// The header's + (the add palette) and close buttons (dvui tags).
pub const header_add_tag = "inspect.add";
pub const header_close_tag = "inspect.close";

/// The filter row's "Select N" button and the row menu's two select items
/// (dvui tags, for a test's real mouse).
pub const select_matches_tag = "tree.select_matches";
/// The tree's filter field.
pub const tree_filter_tag = "tree.filter";
/// The clear button inside that field.
pub const tree_filter_clear_tag = "tree.filter.clear";
/// The alert on the tree row of the entity whose script failed first (docs/);
/// one row carries it per frame.
pub const tree_script_error_tag = "tree.script-error";
pub const select_tagged_tag = "tree.menu.select_tagged";
pub const select_layer_tag = "tree.menu.select_layer";

/// How many rows' chips a frame remembers (`InspectDrawer.chipRect`): more
/// than the tree ever draws at once.
const chip_rect_max = 64;

/// One chip drawn this frame, and whose row it is on.
pub const ChipRect = struct { entity: Entity, rect: dvui.Rect.Physical };

/// How many rows matched the filter themselves (not the dimmed path to one).
pub fn matchedRows(rows: []const scene_tree.Row) usize {
    var count: usize = 0;
    for (rows) |row| {
        if (row.matched) count += 1;
    }
    return count;
}

/// `options` with a dvui tag.
pub fn withTag(options: dvui.Options, tag: []const u8) dvui.Options {
    var tagged = options;
    tagged.tag = tag;
    return tagged;
}
/// Room for `{"field": <value>}` of the longest string field, escaped.
pub const json_buffer_bytes = max_string_bytes * 6 + 128;

/// One string field's editor: a buffer that survives between frames, because a
/// text entry cannot be re-seeded from the world while the user is typing in it.
pub const TextSlot = struct {
    /// Which field owns the slot (component name hash, field name hash), or 0.
    key: u64 = 0,
    /// Frame counter when the slot was last used, for eviction.
    used: u64 = 0,
    /// True while the entry has keyboard focus: the buffer is the user's, not
    /// the world's, and a change is committed when focus leaves.
    editing: bool = false,
    buffer: [max_string_bytes]u8 = @splat(0),

    pub fn text(self: *const TextSlot) []const u8 {
        const end = std.mem.indexOfScalar(u8, &self.buffer, 0) orelse self.buffer.len;
        return self.buffer[0..end];
    }

    pub fn set(self: *TextSlot, value: []const u8) void {
        @memset(&self.buffer, 0);
        const count = @min(value.len, self.buffer.len - 1);
        @memcpy(self.buffer[0..count], value[0..count]);
    }
};

/// What the drawer is showing, independent of any drawing: the piece the tests
/// drive. `open` and the selection are deliberately independent — a selection
/// with the drawer closed is the normal case (the outline and the chat's
/// context block still see it).
///
/// The set itself lives in `context.Selection`,
/// shared with the preview's gizmo and the chat pane's turn context; the drawer
/// edits the **primary** and shows a "+N more" chip for the rest.
pub const State = struct {
    open: bool = false,
    selection: Selection = .{},

    /// The entity whose components the drawer edits, or null.
    pub fn selected(self: *const State) ?Entity {
        return self.selection.primary();
    }

    /// Click on an entity (or on nothing, which clears): replaces the set.
    pub fn select(self: *State, entity: ?Entity) void {
        self.selection.set(entity);
    }

    /// Shift-click: add to the set and make it the primary.
    pub fn addSelected(self: *State, entity: Entity) void {
        self.selection.add(entity);
    }

    /// Ctrl-click: drop it when selected, add it as primary when not.
    pub fn toggleSelected(self: *State, entity: Entity) void {
        self.selection.toggle(entity);
    }

    /// Double click: select and reveal.
    pub fn selectAndOpen(self: *State, entity: Entity) void {
        self.selection.set(entity);
        self.open = true;
    }

    /// The Inspect button and the `I` key.
    pub fn toggle(self: *State) void {
        self.open = !self.open;
    }

    /// Esc: closes the drawer first, and only clears the selection once the
    /// drawer is already closed. Returns true when it consumed the key.
    pub fn escape(self: *State) bool {
        if (self.open) {
            self.open = false;
            return true;
        }
        if (!self.selection.isEmpty()) {
            self.selection.clear();
            return true;
        }
        return false;
    }

    /// Drop every selected entity that is gone (destroyed, or a scene reloaded
    /// without it). Play and Stop do not touch it: ids survive the snapshot.
    pub fn validate(self: *State, world: *const World) void {
        self.selection.validate(world);
    }
};

pub const InspectDrawer = struct {
    state: State = .{},
    /// Field labels drawn marked as prefab overrides on the last frame
    /// (`prefab_card.fieldMarked`) — what a test reads to know the grid and
    /// the card agree.
    prefab_marks_drawn: usize = 0,
    /// **The primary entity's place in a prefab instance**, refreshed every
    /// frame it is drawn (`prefab.describe`), or null when it is not in one.
    /// Lives in `prefab_arena`, which is the drawer's own scratch on the page
    /// allocator: re-measuring an instance every frame must not show up in the
    /// session's allocation count (docs/TESTING.md → "What is counted").
    prefab_info: ?prefab_mod.Info = null,
    prefab_is_root: bool = false,
    /// The search over that card's overrides, and the entity they are of.
    prefab_search: search_field.Search = .{ .opening = false },
    prefab_searched: ?Entity = null,
    prefab_arena: ?std.heap.ArenaAllocator = null,
    /// The loaded scenes' names this frame, for the tree's scene headers.
    /// Borrowed from the session's scene set, which outlives the frame.
    scene_names: [scene_set.max_loaded][]const u8 = @splat(""),
    /// A scene header was clicked: the edit target moved (the preview says
    /// so in the status strip, `takeSceneTargetChange`).
    scene_target_changed: bool = false,
    /// Slide position: 0 closed, 1 fully out.
    reveal: f32 = 0,
    /// The width the drawer was last drawn at, logical px (`widthFor`): what
    /// `coverWidth` and every field row's budget are measured from.
    drawn_width: f32 = width,
    /// The width a person dragged the drawer's edge to, or null for the
    /// picture's own share. The preview seeds it from the editor's settings
    /// and saves it back when a drag ends.
    chosen_width: ?f32 = null,
    /// A drag of the left edge in progress: where it began.
    edge_drag: ?EdgeDrag = null,
    /// A drag of the edge ended since `takeWidthChange` last asked.
    width_changed: bool = false,
    /// Frames drawn, for text-slot eviction.
    frame: u64 = 0,
    /// Entity-list filter.
    search: [48]u8 = @splat(0),
    /// The selected entity's name while it is edited, and whose it is.
    name_buffer: [world_mod.Name.max_len + 1]u8 = @splat(0),
    name_entity: ?Entity = null,
    name_editing: bool = false,
    text_slots: [text_slot_count]TextSlot = @splat(.{}),
    /// Scratch for the pickers; refilled where it is used, never allocated.
    entity_names: [entity_pick_limit][]const u8 = @splat(""),
    entity_ids: [entity_pick_limit]Entity = @splat(0),
    entity_choice: usize = 0,
    add_names: [add_limit][]const u8 = @splat(""),
    /// Parallel to `add_names`: the component's own `description`, shown as the
    /// entry's tooltip, and which entries are group headings rather than
    /// choices (`fillAddChoices`).
    add_tooltips: [add_limit][]const u8 = @splat(""),
    add_headings: [add_limit]bool = @splat(false),
    /// The words people use for each entry that the rest lacks (`ComponentMeta.also`),
    /// for the list's search.
    add_also: [add_limit][]const u8 = @splat(""),
    add_metas: [add_limit]?*const ComponentMeta = @splat(null),
    /// Parallel to `add_names`: the `Script.path` a behaviour entry adds, or
    /// null for a component entry.
    add_behaviours: [add_limit]?[]const u8 = @splat(null),
    add_choice: usize = 0,
    /// **The behaviours the list offers**: the project's scripts, then
    /// each package's, in fixed buffers so a frame allocates nothing. Re-read
    /// when `Session.behaviours_revision` moves (a package added or removed,
    /// a script created or deleted), never every frame.
    behaviour_count: usize = 0,
    behaviour_paths: [max_listed_behaviours][behaviour_path_capacity]u8 = undefined,
    behaviour_path_lens: [max_listed_behaviours]u8 = @splat(0),
    behaviour_labels: [max_listed_behaviours][behaviour_label_capacity]u8 = undefined,
    behaviour_label_lens: [max_listed_behaviours]u8 = @splat(0),
    /// The `behaviours_revision` the list was read at; null before the first read.
    behaviours_seen: ?u32 = null,
    /// The picker whose entries a reaction row's target dropdowns come from,
    /// refilled where they are drawn (`reactions_editor.Picker`).
    row_picker: reactions_editor.Picker = .{},
    row_picker_two: reactions_editor.Picker = .{},
    /// Which reaction row's controls carry a tag this frame — the FIRST row of
    /// the FIRST block drawn, because a dvui tag has to be unique within a
    /// frame and a scenario drives row 1.
    tagged_row_now: bool = false,
    tagged_block: bool = false,
    tagged_block_used: bool = false,
    /// "Delete entity" was clicked once at this time (`Context.now`).
    delete_armed_at: f64 = -1000,
    /// The scene tree model, rebuilt from the world every visible frame
    /// (`scene_tree.zig`). Unmanaged, because the drawer is a zero-initialised
    /// field of the preview pane and has no allocator of its own; `draw` passes
    /// the session's.
    tree: SceneTree = .{},
    /// The add palette is showing instead of the tree.
    palette_open: bool = false,
    palette_search: search_field.Search = .{},
    /// The tree's filter had the keyboard as it was drawn last.
    filter_focused: bool = false,
    /// The row whose name is being typed, and the buffer it is typed into.
    /// Separate from `name_buffer`, which belongs to the entity card below.
    rename_entity: ?Entity = null,
    rename_buffer: [world_mod.Name.max_len + 1]u8 = @splat(0),
    /// The rename field has not taken the keyboard yet. `F2` opens a field
    /// nobody is typing into unless someone focuses it, and then every letter
    /// runs a shortcut instead (`i` closed the drawer, `e` switched the gizmo
    /// mode — seen live 2026-09-04).
    rename_focus: bool = false,
    /// Which number field is being typed into, and the characters in it. One
    /// buffer for the whole inspector: only one field can hold the keyboard,
    /// and every other field renders straight from the world.
    number_key: ?usize = null,
    number_buffer: [number_text_max]u8 = @splat(0),
    /// Where a Shift-click range starts: the row that was clicked plainly last.
    range_anchor: ?Entity = null,
    /// A double click (or the row menu's Frame) asked the camera to frame this
    /// entity. Drained by the preview through `takeFocusRequest`.
    focus_request: ?Entity = null,
    /// The State line's Graph button asked for the state graph of this
    /// entity. Drained by the preview through `takeGraphRequest`.
    graph_request: ?Entity = null,
    /// The `ModelScatter` a click in the picture places copies of (`preview_copies.zig`), or null.
    placing_copies: ?Entity = null,
    /// Where the palette spawns. Null is the origin; the preview writes the
    /// camera's look point here through `setPlacement`.
    placement: ?Vec = null,
    /// `Context.now` of the last click on a tree row, and on which row, so a
    /// double click in the tree frames the entity like one in the preview does.
    last_row_click_time: f64 = -1000,
    last_row_click_entity: ?Entity = null,
    /// The next frame must scroll the tree so the primary is on screen — set by
    /// a keyboard move, which can otherwise walk the selection out of view.
    follow_primary: bool = false,
    /// The primary the tree last scrolled to. Anything that changes the primary
    /// from OUTSIDE the tree — a palette add, a pick in the viewport, an undo,
    /// the agent — makes these two disagree, which is the cue to scroll
    /// (`followTarget`).
    followed_primary: ?Entity = null,
    /// The row a drag is currently over, drawn as the drop target while the
    /// pointer is down (`dropTargetRow`).
    drag_target: ?Entity = null,
    /// **Dropping between rows**. Which
    /// part of the hovered row the pointer is over (`scene_tree.dropZone`:
    /// its top or bottom quarter is the gap beside it), whether it is in the
    /// empty space under the last row, and — read a frame late like
    /// `hover_entity`, for the same reason — the insertion line the next frame
    /// paints (`scene_tree.dropLine`).
    hover_zone: scene_tree.DropZone = .on,
    hover_zone_next: scene_tree.DropZone = .on,
    hover_past_end: bool = false,
    hover_past_end_next: bool = false,
    /// Where the last row's bottom edge was drawn this frame (physical), or
    /// null when the last row is scrolled out of the window.
    last_row_bottom: ?f32 = null,
    drag_line: ?scene_tree.DropLine = null,
    /// The palette adds at the scene root rather than under the primary
    /// selection. Remembered for the session, so somebody who wants a flat
    /// scene does not have to notice the header every time (`paletteParent`).
    palette_at_root: bool = false,
    /// Where the tree was scrolled to, and whether the next draw must put it
    /// back there (the drawer just reopened). dvui forgets a scroll area's
    /// offset a frame after the widget stops drawing.
    tree_scroll_y: f32 = 0,
    restore_tree_scroll: bool = false,
    /// The row a left press started on, and where, for drag-to-reparent. A drag
    /// only counts once the pointer has travelled `click_slop`, so a click that
    /// wobbles is still a click.
    drag_source: ?Entity = null,
    drag_start: dvui.Point.Physical = .{},
    /// The row the pointer was over at the end of the last frame — the drop
    /// target, since a drag's release event belongs to the row that captured the
    /// press, not to the row underneath.
    hover_entity: ?Entity = null,
    hover_entity_next: ?Entity = null,
    /// The row the tree's right-click menu is acting on: captured when the menu
    /// opens, held while it is up, cleared when it closes (`rowMenuTarget`).
    row_menu_target: ?Entity = null,
    /// The row whose menu drew this frame, by either route (`⋯` or right-click),
    /// or null. Reset every `draw`; what a test reads to see the menu is there.
    row_menu_shown: ?Entity = null,
    /// The label the chat pane's context block shows ("Cube · 3"), owned here so
    /// the slice it keeps stays valid.
    label_buffer: [world_mod.Name.max_len + 16]u8 = @splat(0),
    label_len: usize = 0,
    /// What the drawer just changed about the scene, in the words a checkpoint
    /// uses ("Added Cube", "Parented 6 entities under Pile"). Drained once a
    /// frame by the preview pane through `takeEdit`, which owns the status
    /// note, the agent's "the human just did this" list and the checkpoint —
    /// so every direct edit is recorded in one place whether it started in the
    /// tree, in a row menu or on a key.
    edit_caption: [context_mod.DirectEdits.caption_bytes]u8 = @splat(0),
    edit_caption_len: usize = 0,
    /// What makes two of those edits the same one (`fieldEditKey`); 0 means
    /// "a separate edit", which is what every verb but a field commit is.
    edit_key: u64 = 0,
    /// **Test hook**, dvui's own: the one field whose number boxes carry a
    /// `tag` this frame, so a harness can put a real mouse in one
    /// (`pane_test_harness.moveToTag`, `field_edit_tests.zig`). Null in the
    /// editor — a dvui tag has to be unique per frame, so exactly one field
    /// may ever have one.
    tag_field: ?TaggedField = null,
    /// Whether the field being drawn right now is that one. Set by `drawField`
    /// so the widget helpers below do not each repeat the comparison.
    tagged_field_now: bool = false,
    /// **The entities the component cards edit this frame** (`cardSet`): the
    /// whole selection while several are selected, the primary alone
    /// otherwise. Set by `drawEntity` before a card draws; a field commit
    /// writes to every entity in it (`commitSet`).
    edit_set: []const Entity = &.{},
    /// Where `edit_set` points while ONE entity is selected.
    single_set: [1]Entity = .{0},
    /// Which lanes of the field being drawn differ across `edit_set`
    /// (`mixedLanes`). Set by `drawField` beside `tagged_field_now`, for the
    /// same reason.
    mixed_now: Mixed = .{},
    /// What the last `Ctrl+D` produced, and what it was told to call the
    /// thing it copied. Duplicating puts the COPIES in the selection so the
    /// next press copies those, which is what makes "duplicate five times in a
    /// row" work — and it means press two is of `Cube_4_2`, press three of
    /// `Cube_4_3`. A person pressed the key five times on one crate, so the
    /// chain keeps the first name and the burst reads `Duplicated Cube_4 x5`
    /// rather than "Duplicated 5 entities", which describes an action nobody
    /// performed. Only a single-root chain is followed; anything else starts
    /// a new subject.
    duplicate_chain: [duplicate_chain_max]Entity = @splat(0),
    duplicate_chain_len: usize = 0,
    duplicate_subject: [world_mod.Name.max_len + count_text_max]u8 = @splat(0),
    duplicate_subject_len: usize = 0,
    /// What the property panel measured on its last draw
    /// (`InspectDrawer.panelMeasure`).
    panel: PanelMeasure = .{},
    /// What the drawer's own three blocks measured on their last draw
    /// (`InspectDrawer.drawerMeasure`). Separate from `panel` because
    /// `drawEntity` REPLACES that whole struct as it draws, and these are
    /// written before it (`draw`, `drawTree`) and beside it (`drawNameRow`).
    chrome: DrawerMeasure = .{},
    /// The drawer's subwindow, as drawn last — what `keyboard_focus.inPanel`
    /// is asked about.
    panel_id: ?dvui.Id = null,
    /// **Where each row's chip was drawn this frame** (physical px), by
    /// entity — what a test's real mouse aims at (`chipRect`).
    chip_rects: [chip_rect_max]ChipRect = undefined,
    chip_rect_len: usize = 0,
    /// The filter is a `%layer` one this frame, so the chips show the layer
    /// rather than the tag.
    layer_chips_now: bool = false,
    /// **How tall the tree's list is this frame**, in logical pixels: a whole
    /// number of rows derived from the drawer's own height every frame
    /// (`treeListHeight`), never the fixed block it used to be.
    tree_list_height: f32 = tree_height,
    /// Where each card starts, in the panel's own scrolled coordinates, as of
    /// the last draw. `PageUp` / `PageDown` land on one of these, so a page
    /// never cuts a card in half at the top of the view (`panelPage`).
    panel_card_tops: [panel_card_max]f32 = @splat(0),
    panel_card_top_len: usize = 0,
    /// **What the property panel remembers of each card between passes**
    /// (`panel_cards.zig`):
    /// the height it measured, so a card out of sight is a spacer
    /// of that height instead of its widgets.
    card_heights: panel_cards.Heights = .{},
    /// Which of the cards' sections are open (`drawer_sections.zig`).
    sections: drawer_sections.Sections = .{},
    /// Lay out every card on every pass, as the panel did before it drew only
    /// what is in view. The reference a test holds the windowed layout to;
    /// also what the panel falls back to when the heights cannot be kept.
    draw_all_cards: bool = false,
    /// Cards the last pass laid out in full, of how many the panel has: what
    /// a test reads to see the window working.
    panel_cards_drawn: usize = 0,
    panel_cards_total: usize = 0,
    /// The card that held the keyboard on the last pass (`panel_cards.Card.key`):
    /// never a spacer, or a number half typed would lose its field.
    focused_card: ?usize = null,
    /// What a level's reactions are judged by (`rowContext`).
    start_scene: drawer_reactions.StartScene = .{},

    /// Release the tree's storage. Nothing calls this yet: the drawer lives in
    /// the heap-allocated `ProjectRuntime` for the life of the process, so the
    /// arrays are reclaimed by exit. It exists so the pane that owns the drawer
    /// can free them when it grows a `deinit` of its own.
    pub fn deinit(self: *InspectDrawer, allocator: std.mem.Allocator) void {
        self.tree.deinit(allocator);
        self.card_heights.deinit(allocator);
        if (self.prefab_arena) |*arena| arena.deinit();
    }

    /// **What the property panel measured on the frame it last drew**: the
    /// viewport it shows, the footer under it, the last card and the scroll
    /// extent (`PanelMeasure`). Read by `drawer_scroll_tests.zig`, and by
    /// anybody asking "does the panel reach its last card" with a number.
    ///
    /// ```zig
    /// const measured = drawer.panelMeasure();
    /// try std.testing.expect(measured.overshoot() <= 0);
    /// ```
    pub fn panelMeasure(self: *const InspectDrawer) PanelMeasure {
        return self.panel;
    }

    /// **What the drawer's own blocks measured on the frame it last drew**: the
    /// glass panel, the tree's list and the name row (`DrawerMeasure`). The
    /// question "does the property panel survive a short window" is answered
    /// with these plus `panelMeasure`, in numbers rather than in a screenshot.
    ///
    /// ```zig
    /// const measured = drawer.drawerMeasure();
    /// try std.testing.expect(measured.treeRows(scale) >= inspect_drawer.tree_rows_min);
    /// ```
    pub fn drawerMeasure(self: *const InspectDrawer) DrawerMeasure {
        return self.chrome;
    }

    /// Where each card starts in the panel's scrolled coordinates, as of the
    /// last draw — what `PageUp` / `PageDown` land on (`panelPage`), and what a
    /// test asserts a page key landed on.
    pub fn panelCardTops(self: *const InspectDrawer) []const f32 {
        return self.panel_card_tops[0..self.panel_card_top_len];
    }

    /// How far the tree list is scrolled, in logical pixels. Read by tests: a
    /// scrolled list is a different event route from an unscrolled one
    /// (`tree_row_menu_tests.zig`).
    pub fn treeScrollY(self: *const InspectDrawer) f32 {
        return self.tree_scroll_y;
    }

    /// The row the pointer was over at the end of the last frame, or null.
    pub fn hoveredRow(self: *const InspectDrawer) ?Entity {
        return self.hover_entity;
    }

    /// Where `entity`'s row drew its chip this frame (physical px), or null
    /// when the row has no chip or is not on screen.
    pub fn chipRect(self: *const InspectDrawer, entity: Entity) ?dvui.Rect.Physical {
        for (self.chip_rects[0..self.chip_rect_len]) |drawn| {
            if (drawn.entity == entity) return drawn.rect;
        }
        return null;
    }

    /// **For the preview's picker.** A locked entity is skipped by
    /// click-to-pick and by box select, so a backdrop can stay in the scene
    /// without swallowing every click. One call per candidate; a hash lookup.
    pub fn isLocked(self: *const InspectDrawer, entity: Entity) bool {
        return self.tree.isLocked(entity);
    }

    /// Write down what just changed. One caption per verb, phrased the way a
    /// person would say it, because it becomes the checkpoint's subject, the
    /// status strip's note and one of the three lines the agent is told about.
    pub fn noteEdit(self: *InspectDrawer, comptime format: []const u8, args: anytype) void {
        var writer = std.Io.Writer.fixed(&self.edit_caption);
        writer.print(format, args) catch {};
        self.edit_caption_len = writer.buffered().len;
        self.edit_key = 0;
    }

    /// The same, with an identity: a later edit carrying the SAME key replaces
    /// this one in the pending checkpoint instead of counting beside it, which
    /// is what turns a slider dragged for a second into one edit
    /// (`fieldEditKey`).
    pub fn noteEditKeyed(self: *InspectDrawer, caption: []const u8, key: u64) void {
        const length = @min(caption.len, self.edit_caption.len);
        @memcpy(self.edit_caption[0..length], caption[0..length]);
        self.edit_caption_len = length;
        self.edit_key = key;
    }

    /// **For the preview pane.** The direct edit the drawer made this frame,
    /// taken once; null when it changed nothing.
    pub fn takeEdit(self: *InspectDrawer) ?Edit {
        if (self.edit_caption_len == 0) return null;
        const edit: Edit = .{ .caption = self.edit_caption[0..self.edit_caption_len], .key = self.edit_key };
        self.edit_caption_len = 0;
        self.edit_key = 0;
        return edit;
    }

    /// **For the preview pane.** Whether a scene header click moved the edit
    /// target this frame, taken once.
    pub fn takeSceneTargetChange(self: *InspectDrawer) bool {
        defer self.scene_target_changed = false;
        return self.scene_target_changed;
    }

    /// **The characters the focused number field is holding**, or null when no
    /// field has the keyboard. What a person can read and retype — the exact
    /// value, not the rounded one the field shows at rest
    /// (`writeExactNumberText`).
    pub fn editingNumberText(self: *const InspectDrawer) ?[]const u8 {
        if (self.number_key == null) return null;
        return trimmed(&self.number_buffer);
    }

    /// **For the preview's camera.** The entity a double click (in the tree or
    /// the view) or the row menu's Frame asked to frame, taken once — the next
    /// call returns null until something asks again.
    pub fn takeFocusRequest(self: *InspectDrawer) ?Entity {
        const request = self.focus_request;
        self.focus_request = null;
        return request;
    }

    /// **For the preview's sheets.** The entity whose State line's Graph
    /// button was pressed, taken once: the preview opens the state graph on
    /// it (`openStateGraph`).
    pub fn takeGraphRequest(self: *InspectDrawer) ?Entity {
        const request = self.graph_request;
        self.graph_request = null;
        return request;
    }

    /// Ask for `entity` to be framed (the preview drains it next frame).
    pub fn requestFocus(self: *InspectDrawer, entity: Entity) void {
        self.focus_request = entity;
    }

    /// **For the preview.** Where the add palette drops what it spawns; null
    /// means the origin. Set it to the camera's look point (or the surface
    /// under the pointer) and every palette click lands there instead.
    pub fn setPlacement(self: *InspectDrawer, point: ?Vec) void {
        self.placement = point;
    }

    /// **For the shortcut handler** (`shortcuts.Action.duplicate`, `Ctrl+D`).
    /// Also the row menu's Duplicate.
    pub fn duplicateSelection(self: *InspectDrawer, session: *Session) void {
        self.runDuplicate(session);
    }

    /// **For the shortcut handler** (`shortcuts.Action.delete`, `Delete`).
    /// Deletes the selection and everything under it, with no arming — the key
    /// IS the deliberate act. The drawer's own button arms first.
    pub fn deleteSelection(self: *InspectDrawer, session: *Session) void {
        self.runDelete(session);
    }

    /// **For the shortcut handler.** Open the drawer on the add palette; the
    /// roadmap's `Ctrl+Shift+A` once `shortcuts.table` carries a row for it.
    pub fn openPalette(self: *InspectDrawer) void {
        self.state.open = true;
        self.palette_open = true;
    }

    /// Logical pixels of the preview the drawer currently covers.
    pub fn coverWidth(self: *const InspectDrawer) f32 {
        return self.drawn_width * self.slid();
    }

    /// What a field row is given at the width the drawer is drawn at.
    pub fn rowWidth(self: *const InspectDrawer) f32 {
        return fieldRowWidthAt(self.drawn_width);
    }

    /// A drag of the drawer's edge: the pointer's x (physical) and the
    /// drawer's width (logical) when it began.
    const EdgeDrag = struct { start_x: f32, start_width: f32 };

    /// What a finished drag of the edge left the width at.
    pub const WidthChange = struct {
        /// The person's width, or null: back to the picture's own share.
        width: ?f32,
    };

    /// **For the preview**, after the drawer has drawn: the width a finished
    /// drag of the edge left, once, so it can go into the editor's settings.
    /// Null when no drag has ended since the last call.
    pub fn takeWidthChange(self: *InspectDrawer) ?WidthChange {
        if (!self.width_changed) return null;
        self.width_changed = false;
        return .{ .width = self.chosen_width };
    }

    /// **The drawer's left edge is a handle.** Press within `edge_grip` of it
    /// and drag: the drawer is as wide as the pointer says (`chosen_width`),
    /// inside `widthFor`'s clamps. Run before anything in the panel draws, so
    /// no row under the edge sees the press; the mouse capture keeps the drag
    /// when the pointer leaves the band. Let go within `edge_snap` of the
    /// picture's own share and the width goes back to following it.
    fn dragEdge(self: *InspectDrawer, panel: *dvui.WidgetData, picture_w: f32) void {
        const rs = panel.borderRectScale();
        if (!(rs.s > 0)) return;
        const band: dvui.Rect.Physical = .{ .x = rs.r.x, .y = rs.r.y, .w = edge_grip * rs.s, .h = rs.r.h };
        for (dvui.events()) |*event| {
            if (event.evt != .mouse) continue;
            if (!dvui.eventMatch(event, .{ .id = panel.id, .r = band })) continue;
            const mouse = event.evt.mouse;
            switch (mouse.action) {
                .press => if (mouse.button.pointer()) {
                    event.handle(@src(), panel);
                    dvui.captureMouse(panel, event.num);
                    dvui.dragPreStart(mouse.button, mouse.p, .{ .cursor = .arrow_w_e });
                    self.edge_drag = .{ .start_x = mouse.p.x, .start_width = self.drawn_width };
                },
                .motion => if (self.edge_drag) |drag| {
                    if (!dvui.captured(panel.id)) continue;
                    event.handle(@src(), panel);
                    if (dvui.dragging(mouse.p, null) != null) {
                        // Leftward is wider: the drawer hangs from the right.
                        const wanted = drag.start_width + (drag.start_x - mouse.p.x) / rs.s;
                        self.chosen_width = std.math.clamp(wanted, min_width, max_width);
                    }
                },
                .release => if (mouse.button.pointer() and self.edge_drag != null) {
                    event.handle(@src(), panel);
                    dvui.captureMouse(null, event.num);
                    dvui.dragEnd();
                    self.edge_drag = null;
                    if (self.chosen_width) |chosen| {
                        if (@abs(chosen - widthFor(picture_w, null, rs.s)) <= edge_snap) self.chosen_width = null;
                    }
                    self.width_changed = true;
                },
                .position => dvui.cursorSet(.arrow_w_e),
                else => {},
            }
        }
    }

    /// **How far it has slid in**, 0..1, eased (`ds.motion.default`): `reveal`
    /// is the time-linear progress, this is where it is drawn. One curve both
    /// ways, so a slide turned around mid-way goes back from where it is.
    pub fn slid(self: *const InspectDrawer) f32 {
        return ds.motion.default(std.math.clamp(self.reveal, 0, 1));
    }

    /// True once anything of the drawer is on screen.
    pub fn visible(self: *const InspectDrawer) bool {
        return self.reveal > 0.001;
    }

    pub fn selected(self: *const InspectDrawer) ?Entity {
        return self.state.selected();
    }

    /// "Cube · 3" for the overlay chip and the chat pane's context block, or
    /// null with no selection. The slice lives in the drawer and is rewritten
    /// only when the selection or the name changes.
    pub fn selectionLabel(self: *const InspectDrawer) ?[]const u8 {
        if (self.state.selection.isEmpty() or self.label_len == 0) return null;
        return self.label_buffer[0..self.label_len];
    }

    /// Refresh `selectionLabel` from the world. Cheap; called once per frame.
    pub fn refreshLabel(self: *InspectDrawer, world: *const World) void {
        const entity = self.state.selected() orelse {
            self.label_len = 0;
            return;
        };
        const name = world.getName(entity) orelse "entity";
        const written = std.fmt.bufPrint(&self.label_buffer, "{s} · {d}", .{ name, entity }) catch {
            self.label_len = 0;
            return;
        };
        self.label_len = written.len;
    }

    /// Advance the slide. Called once per frame from the settle pass, so the
    /// two draws of one frame show the same position.
    /// Under reduced motion (docs/EDITOR.md → "Motion") it is where it is
    /// going on the frame it is asked to go.
    pub fn advance(self: *InspectDrawer, dt: f32) void {
        const target: f32 = if (self.state.open) 1 else 0;
        const step = if (slide_seconds > 0 and !motion.reduced()) dt / slide_seconds else 1;
        const was_hidden = !self.visible();
        if (self.reveal < target) {
            self.reveal = @min(target, self.reveal + step);
        } else if (self.reveal > target) {
            self.reveal = @max(target, self.reveal - step);
        }
        // Opening again: put the tree back where it was left. dvui keys a
        // scroll area's offset on its widget id and forgets it after a frame
        // in which the widget did not draw, so a closed drawer used to lose the
        // scroll position every time — scroll to a row, close, reopen, and you
        // were back at the top of a five-thousand-row tree.
        if (was_hidden and self.visible()) self.restore_tree_scroll = true;
    }

    /// Draw the drawer over `area` (the preview's overlay). A no-op while it is
    /// fully closed, so a closed drawer costs one comparison.
    /// Draw the drawer over the right edge of the picture.
    ///
    /// `viewport` is the framed picture in LOGICAL WINDOW coordinates (what
    /// `ds.previewFrame().bounds` answers) and `scene` the one backdrop capture
    /// the preview takes per frame: the panel is `ds.glass`, so it floats in
    /// its own subwindow over a blurred copy of the render and the picture
    /// stays visible through it.
    pub fn draw(
        self: *InspectDrawer,
        ctx: *Context,
        session: *Session,
        viewport: dvui.Rect,
        scene: ds.GlassSceneHandle,
    ) void {
        self.state.validate(&session.world);
        self.refreshLabel(&session.world);
        self.row_menu_shown = null;
        self.tagged_block_used = false;
        if (!self.visible()) return;
        self.frame +%= 1;
        // Rebuilt from the world every frame the drawer is on screen: an entity
        // the agent spawned, a scene reloaded from disk and an undo all show up
        // with no invalidation protocol at all (scene_tree.zig's header says why
        // that is affordable).
        self.tree.buildGrouped(
            session.allocator,
            &session.world,
            session.registry.allMetas(),
            trimmed(&self.search),
            self.sceneGrouping(session),
        ) catch |err| log.err("scene tree: {s}", .{@errorName(err)});

        const theme = ds.tokens.current;
        // ⚠ **Everything in the drawer is measured from this left edge**, so it
        // is the one that has to be on a physical pixel: at 175 % an unsnapped
        // 1 px border put the panel's content at 1041 logical (1821.75
        // physical) and every padding, row and icon below it inherited the
        // quarter pixel. `layout.snap` is the whole fix, applied here first —
        // and the rect is in WINDOW coordinates now, because a glass panel is
        // a `dvui.FloatingWidget` rather than a child of the preview's overlay.
        // The picture's share, or the person's own width (`widthFor`), and
        // every row below is budgeted from it (`rowWidth`).
        self.drawn_width = widthFor(viewport.w, self.chosen_width, dvui.windowNaturalScale());
        var panel = ds.glass(@src())
            .rect(.{
                .x = layout.snap(viewport.x + viewport.w - self.drawn_width * self.slid()),
                .y = layout.snap(viewport.y),
                .w = self.drawn_width,
                .h = layout.snap(viewport.h),
            })
            .scene(scene)
            .padding(0)
            .radius(theme.preview_radius)
            .tag(glass_tag)
            .draw();
        defer panel.deinit();
        focusOnPress(panel);
        self.panel_id = if (panel.floater) |floater| floater.data().id else null;
        self.dragEdge(panel.data(), viewport.w);
        // **The tree's block is sized from the drawer, every frame.** A fixed
        // eight-row block is fine in a tall window and swallows a short one
        // (`treeListHeight`); the drawer's own height is the only number that
        // decides it, and it is known here before anything below is built.
        const drawer_height = layout.snap(viewport.h);
        self.tree_list_height = treeListHeight(drawer_height, treeBlockOverhead(), panelReserve());
        self.chrome = .{ .drawn = true, .drawer = panel.data().rectScale().r };

        self.drawHeader(session);
        // Its field has the keyboard, so Esc never reaches the pane's own.
        if (self.palette_open and self.palette_search.focused and self.palette_search.escaped()) self.palette_open = false;
        if (self.palette_open) {
            self.drawPalette(session);
        } else {
            self.palette_search.reset();
            self.drawTree(ctx, session);
        }
        divider(@src());
        if (self.state.selected()) |entity| {
            self.drawEntity(ctx, session, entity);
        } else {
            dvui.labelNoFmt(@src(), "Click an entity in the preview, or pick one above.", .{}, .{
                .expand = .horizontal,
                .padding = ds.paddingXY(theme.space_md, theme.space_md),
                .font = ds.font(theme.font_size_md),
                .color_text = .{ .color = theme_dvui.onGlass(.muted) },
            });
        }
        // Last, so a number box, a dropdown or the filter field has already
        // claimed anything it wanted — the same ordering rule the preview
        // follows over its overlay.
        self.handleTreeKeys(ctx, session);
    }

    /// **Give the drawer's subwindow the keyboard when it is pressed in.**
    ///
    /// dvui sends a key to the FOCUSED subwindow's focused widget, and a
    /// `dvui.FloatingWidget` — which is what a placed `ds.glass` panel is —
    /// "doesn't focus itself (as a subwindow)". Without this the name field,
    /// every number lane and every tree-row `⋯` menu draws perfectly and can
    /// never be typed in or opened, because focus stays on the base window
    /// (dvui's own note on FloatingWidget says menus depend on focus).
    ///
    /// On a press INSIDE, never on the frame it opens: sliding the drawer out
    /// must not take the keyboard away from the chat composer. A press outside
    /// is left alone, and dvui gives the base window its focus back on any
    /// unclaimed click — the same bargain `chat_pane.focusSheet` strikes.
    fn focusOnPress(panel: ds.GlassHandle) void {
        // The same eight lines every floating panel in the editor needs, so
        // they live in one place (`theme_dvui.focusGlassOnPress`) — the
        // `/input` sheet was deaf for want of them.
        theme_dvui.focusGlassOnPress(panel);
    }

    fn drawHeader(self: *InspectDrawer, session: *Session) void {
        _ = session;
        const theme = ds.tokens.current;
        var options = edgeOpts(.{ .h = layout.snap(theme.border_width) }, theme.surface_1, theme.border_subtle);
        options.padding = ds.paddingXY(layout.snap(theme.space_md), layout.snap(theme.space_sm));
        // The panel is rounded on all four corners, and this bar paints over
        // its top two: it takes the same radius there, or the drawer reads as
        // rounded at the bottom and cut square at the top.
        options.corners = panelTop(theme.preview_radius);
        options.min_size_content = .{ .w = 0, .h = row_height };
        var bar = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, options);
        defer bar.deinit();
        ds.icon(@src(), ds.Source.namedIcon("inspect", ds.icons.sliders_horizontal)).size(.sm).gravityY(0.5).draw();
        // ⚠ A dvui label pads itself 6 px a side, so a 16.9 px line asks for a
        // 28.9 px row — nine tenths of a pixel taller than the 28 px controls
        // beside it, which leaves every button half a pixel above the centre
        // line and the whole bar off the physical grid at 175 %. The row owns
        // its height (`control_height`); a label in it owns only its text.
        dvui.labelNoFmt(@src(), "Inspect", .{}, .{
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.primary) },
            .padding = .{},
            .gravity_y = 0.5,
        });
        ds.spacer(@src());
        // Each icon button says what it does and its key, on hover.
        var tip_buffer: [48]u8 = undefined;
        var key_buffer: [16]u8 = undefined;
        {
            var wrap = dvui.box(@src(), .{}, .{ .gravity_y = 0.5 });
            const wrap_rect = wrap.data().rectScale().r;
            const clicked = ds.iconButton(@src(), "inspect_add", ds.icons.plus).variant(.ghost).size(.sm).tag(header_add_tag).draw();
            wrap.deinit();
            const key = shortcuts.chordText(&key_buffer, .add_entity);
            ds.tooltip(@src(), wrap_rect).text(std.fmt.bufPrint(&tip_buffer, "Add an entity ({s})", .{key}) catch "Add an entity").draw();
            if (clicked) self.palette_open = !self.palette_open;
        }
        {
            var wrap = dvui.box(@src(), .{}, .{ .gravity_y = 0.5 });
            const wrap_rect = wrap.data().rectScale().r;
            const clicked = ds.iconButton(@src(), "inspect_close", ds.icons.panel_right_close).variant(.ghost).size(.sm).tag(header_close_tag).draw();
            wrap.deinit();
            const key = shortcuts.chordText(&key_buffer, .toggle_drawer);
            ds.tooltip(@src(), wrap_rect).text(std.fmt.bufPrint(&tip_buffer, "Close Inspect ({s})", .{key}) catch "Close Inspect").draw();
            if (clicked) self.state.open = false;
        }
    }

    // In `drawer_tree.zig`; re-declared as methods.
    pub const drawPalette = drawer_tree.drawPalette;
    pub const drawPaletteRow = drawer_tree.drawPaletteRow;
    pub const spawnFromPalette = drawer_tree.spawnFromPalette;
    pub const paletteParent = drawer_tree.paletteParent;
    pub const drawTree = drawer_tree.drawTree;
    pub const dragUnderWay = drawer_tree.dragUnderWay;
    pub const sceneGrouping = drawer_tree.sceneGrouping;
    pub const sceneGroupOf = drawer_tree.sceneGroupOf;
    pub const drawSceneHeaderRow = drawer_tree.drawSceneHeaderRow;
    pub const drawTreeRow = drawer_tree.drawTreeRow;
    pub const drawRowChip = drawer_tree.drawRowChip;
    pub const selectTagged = drawer_tree.selectTagged;
    pub const selectOnLayer = drawer_tree.selectOnLayer;
    pub const selectMatches = drawer_tree.selectMatches;
    pub const selectSet = drawer_tree.selectSet;
    pub const colourTag = drawer_tree.colourTag;
    pub const selectFromRow = drawer_tree.selectFromRow;
    pub const notePress = drawer_tree.notePress;
    pub const finishDrag = drawer_tree.finishDrag;
    pub const placeRows = drawer_tree.placeRows;
    pub const inRowOrder = drawer_tree.inRowOrder;
    pub const reparentTo = drawer_tree.reparentTo;
    pub const drawRowMenu = drawer_tree.drawRowMenu;
    pub const drawRowMenuGroups = drawer_tree.drawRowMenuGroups;
    pub const beginRename = drawer_tree.beginRename;
    pub const drawRenameField = drawer_tree.drawRenameField;
    pub const renameTo = drawer_tree.renameTo;
    pub const handleTreeKeys = drawer_tree.handleTreeKeys;
    pub const treeHasKeys = drawer_tree.treeHasKeys;
    pub const setVisible = drawer_tree.setVisible;
    pub const runDuplicate = drawer_tree.runDuplicate;
    pub const fieldIsTagged = drawer_tree.fieldIsTagged;
    pub const duplicateChainSubject = drawer_tree.duplicateChainSubject;
    pub const rememberDuplicateChain = drawer_tree.rememberDuplicateChain;
    pub const runDelete = drawer_tree.runDelete;

    // In `drawer_panel.zig`; re-declared as methods.
    pub const drawEntity = drawer_panel.drawEntity;
    pub const drawCards = drawer_panel.drawCards;
    pub const panelCards = drawer_panel.panelCards;
    pub const drawEveryCard = drawer_panel.drawEveryCard;
    pub const drawCard = drawer_panel.drawCard;
    pub const cardRowSrc = drawer_panel.cardRowSrc;
    pub const hasImportCard = drawer_panel.hasImportCard;
    pub const refreshPrefabInfo = drawer_panel.refreshPrefabInfo;
    pub const drawPrefabCard = drawer_panel.drawPrefabCard;
    pub const fieldIsOverride = drawer_panel.fieldIsOverride;
    pub const cardSet = drawer_panel.cardSet;
    pub const drawPartialNote = drawer_panel.drawPartialNote;
    pub const noteCard = drawer_panel.noteCard;
    pub const panelKeyScroll = drawer_panel.panelKeyScroll;
    pub const panelPage = drawer_panel.panelPage;
    pub const drawNameField = drawer_panel.drawNameField;
    pub const drawComponent = drawer_panel.drawComponent;
    pub const removeFromSet = drawer_panel.removeFromSet;
    pub const drawEnvironmentPresets = drawer_panel.drawEnvironmentPresets;
    pub const fillEntityChoices = drawer_panel.fillEntityChoices;
    pub const fillAddChoices = drawer_panel.fillAddChoices;
    pub const fillBehaviourChoices = drawer_panel.fillBehaviourChoices;
    pub const refreshBehaviours = drawer_panel.refreshBehaviours;
    pub const fillAddChoicesForTest = drawer_panel.fillAddChoicesForTest;
    pub const drawAddComponent = drawer_panel.drawAddComponent;
    pub const drawDelete = drawer_panel.drawDelete;

    // ─── The Import settings card (docs/ASSETS.md) ──────────────────────────
    // In `drawer_import.zig`; re-declared as methods.
    pub const drawImportSettings = drawer_import.drawImportSettings;
    pub const drawSidecarField = drawer_import.drawSidecarField;
    pub const sidecarDropdown = drawer_import.sidecarDropdown;
    pub const drawSheetDetect = drawer_import.drawSheetDetect;
    pub const commitSidecar = drawer_import.commitSidecar;

    // ─── Reactions: two dropdowns and a value ───────────────────────────────
    // In `drawer_reactions.zig`; re-declared as methods.
    pub const drawReactions = drawer_reactions.drawReactions;
    pub const drawReactionRow = drawer_reactions.drawReactionRow;
    pub const drawReactionTarget = drawer_reactions.drawReactionTarget;
    // In `drawer_variations.zig`: a Spawner's Variations rows.
    pub const drawVariations = drawer_variations.drawVariations;
    pub const rowDropdown = drawer_reactions.rowDropdown;
    pub const rowTextField = drawer_reactions.rowTextField;
    pub const rowContext = drawer_reactions.rowContext;
    pub const fillRowEntities = drawer_reactions.fillRowEntities;
    pub const fillRowComponents = drawer_reactions.fillRowComponents;
    pub const fillRowFields = drawer_reactions.fillRowFields;
    pub const fillRowVariables = drawer_reactions.fillRowVariables;
    pub const commitRow = drawer_reactions.commitRow;
    pub const commitRowTable = drawer_reactions.commitRowTable;
    pub const writeRowTable = drawer_reactions.writeRowTable;

    // In `drawer_field_rows.zig`; re-declared as methods.
    pub const drawScriptFields = drawer_field_rows.drawScriptFields;
    pub const fieldColumnWidth = drawer_field_rows.fieldColumnWidth;
    pub const panelColumnWidth = drawer_field_rows.panelColumnWidth;
    pub const drawField = drawer_field_rows.drawField;
    pub const drawFieldLabel = drawer_field_rows.drawFieldLabel;
    pub const drawFloat = drawer_field_rows.drawFloat;
    pub const numberField = drawer_field_rows.numberField;
    pub const intField = drawer_field_rows.intField;
    pub const drawInt = drawer_field_rows.drawInt;
    pub const drawBool = drawer_field_rows.drawBool;
    pub const drawLanes = drawer_field_rows.drawLanes;
    pub const drawString = drawer_field_rows.drawString;
    pub const drawEnum = drawer_field_rows.drawEnum;
    pub const drawEntityRef = drawer_field_rows.drawEntityRef;
    pub const slotFor = drawer_field_rows.slotFor;
    pub const slotForKey = drawer_field_rows.slotForKey;
    pub const commit = drawer_field_rows.commit;
    pub const commitSet = drawer_field_rows.commitSet;
};

// In `drawer_field_rows.zig`; re-declared here.
pub const Edit = drawer_field_rows.Edit;
pub const writeFieldCaption = drawer_field_rows.writeFieldCaption;
pub const fieldEditKey = drawer_field_rows.fieldEditKey;
pub const edgeOpts = drawer_field_rows.edgeOpts;

/// Corners for a bar that paints over the TOP of the drawer's rounded panel
/// (its header): the panel's radius above, square where it meets the rows.
pub fn panelTop(radius: f32) dvui.CornerRect {
    return .{ .tl = .round(radius), .tr = .round(radius), .bl = .square, .br = .square };
}

/// …and over its BOTTOM (the property panel's footer).
pub fn panelBottom(radius: f32) dvui.CornerRect {
    return .{ .tl = .square, .tr = .square, .bl = .round(radius), .br = .round(radius) };
}

const TaggedField = drawer_field_rows.TaggedField;

// In `drawer_layout.zig`; re-declared here.
pub const PanelMeasure = drawer_layout.PanelMeasure;
pub const DrawerMeasure = drawer_layout.DrawerMeasure;
pub const laneCellsWidth = drawer_layout.laneCellsWidth;
pub const laneRowWidth = drawer_layout.laneRowWidth;
pub const laneGap = drawer_layout.laneGap;
pub const colorSwatchOuter = drawer_layout.colorSwatchOuter;
pub const laneWidths = drawer_layout.laneWidths;
pub const fieldRowWidth = drawer_layout.fieldRowWidth;
pub const fieldRowWidthAt = drawer_layout.fieldRowWidthAt;
pub const visibleRowWindow = drawer_layout.visibleRowWindow;
const treeBlockOverhead = drawer_layout.treeBlockOverhead;
const panelReserve = drawer_layout.panelReserve;
pub const treeListHeight = drawer_layout.treeListHeight;
pub const scrollToRow = drawer_layout.scrollToRow;

/// The dvui tag the drawer's glass panel carries, so a test finds the drawer
/// by NAME rather than by a coordinate a look change moves.
pub const glass_tag = "inspect-drawer-glass";

/// The dvui tag one tagged scalar field carries, and one per vector lane.
pub const scalar_field_tag = "inspector_field";
/// **What a MIXED value shows** — a number box, a vector lane, a checkbox or a
/// dropdown whose value differs across the selected entities: an em dash,
/// greyed, and written into the UI dump so a test reads it rather than a pixel.
pub const mixed_text = "\u{2014}";
/// The line under the cards naming the components only SOME of the selected
/// entities carry ("Not on all 3: Spinner"), tagged so a test finds it.
pub const partial_note_tag = "inspector_partial";
/// The remove `×` on each card's header, by the card's position in the panel,
/// so a test can press the real button. One per card, unique per frame.
pub const remove_component_tags = blk: {
    var out: [panel_card_max][:0]const u8 = undefined;
    for (0..panel_card_max) |index| out[index] = std.fmt.comptimePrint("remove_component_{d}", .{index});
    break :blk out;
};
pub const lane_field_tags = [4][]const u8{
    "inspector_field_x",
    "inspector_field_y",
    "inspector_field_z",
    "inspector_field_w",
};

/// How many copies of one duplicate press are remembered, to recognise the
/// next press as "again" (`InspectDrawer.duplicateChainSubject`). A chain is
/// only followed for a single root, so this is the depth of ONE subtree copy.
const duplicate_chain_max: usize = 32;

/// `id_extra` for the tree's one right-click menu. Outside the row indices the
/// `⋯` menus use, so the two never share a widget id.
pub const row_menu_id: usize = 0x7000;

// In `drawer_widgets.zig`; re-declared here.
const divider = drawer_widgets.divider;
pub const max_tagged_items = drawer_widgets.max_tagged_items;
pub const item_tags = drawer_widgets.item_tags;
pub const sceneHeaderTag = drawer_widgets.sceneHeaderTag;
pub const textFieldEx = drawer_widgets.textFieldEx;
const trimmed = drawer_widgets.trimmed;

/// **Every file the drawer is drawn from**, by base name: this one and the
/// files its parts live in. A ui-dump widget or a lint finding is the drawer's
/// when its `src_file` names one of them (`isOwnSource`), which is how the
/// drawer's tests ask "is this mine?".
pub const source_files = [_][]const u8{ "inspect_drawer.zig", "drawer_picking.zig", "drawer_fields.zig", "drawer_multi.zig", "drawer_rules.zig", "drawer_sections.zig", "drawer_layout.zig", "drawer_tree.zig", "drawer_panel.zig", "drawer_import.zig", "drawer_reactions.zig", "drawer_variations.zig", "drawer_field_rows.zig", "drawer_widgets.zig", "drawer_states.zig", "drawer_long_list.zig", "search_field.zig" };

/// Whether a ui-dump `src_file` (a base name, or a path) is one of the
/// drawer's own files (`source_files`).
pub fn isOwnSource(src_file: []const u8) bool {
    const name = std.fs.path.basename(src_file);
    for (source_files) |own| {
        if (std.mem.eql(u8, name, own)) return true;
    }
    return false;
}

test {
    _ = @import("inspect_drawer_tests.zig");
    // The Environment card's preset row, clicked in a real frame (and linted).
    _ = @import("environment_card.zig");
    // The AnimationStates card's read-only State line.
    _ = @import("drawer_states.zig");
    // The tree's right-click menu is an EVENT-ROUTE test: it needs a real dvui
    // frame (`pane_test_harness`), so it lives in its own file and is named
    // here, or it never runs.
    _ = @import("tree_row_menu_tests.zig");
    // A plain `const x = @import(...)` does NOT pull in that file's test block
    // (AGENTS.md -> conventions); the tree model is only reached that way, so
    // name it here or `scene_tree_tests.zig` never runs.
    _ = @import("scene_tree.zig");
    // A field edit end to end — a real mouse in a real dvui frame, then git.
    // Same reason as the row menu: it needs a frame, so it has its own file.
    _ = @import("field_edit_tests.zig");
    // The palette's destination radios, clicked and linted in a real frame.
    _ = @import("palette_row_tests.zig");
    // The property panel's scroll extent: the wheel, `End` and the scroll bar
    // all have to reach the last card. Needs a real frame too, so it is named
    // here or it never runs.
    _ = @import("drawer_scroll_tests.zig");
    // …and the same drawer in a SHORT window: the tree's block is capped so
    // the panel and the footer are always on screen (`treeListHeight`).
    _ = @import("drawer_small_window_tests.zig");
    _ = @import("drawer_width_tests.zig");
    _ = @import("drawer_grid_tests.zig");
    _ = @import("drawer_effect_tests.zig");
    // …and every number box in it, swept with `ui_lint.clipped` at all three
    // scales: a box is never narrower than its value.
    _ = @import("drawer_number_width_tests.zig");
    // Several entities selected: the shared cards, the mixed values and the
    // one checkpoint a set edit makes — a real mouse at 1.0 and 1.75.
    _ = @import("drawer_multi_tests.zig");
    // A card's sections: closed, opened by a value, the mouse and the keys.
    _ = @import("drawer_sections_tests.zig");
    // Tags and layers in the tree: the chip's colours (theme-safe, measured)
    // and the chip, the row menu and the filter's "Select N" with a real
    // mouse at 1.0 and 1.75.
    _ = @import("tag_chip.zig");
    _ = @import("tree_tags_tests.zig");
    // The Scripts group: the project's behaviours and every package's,
    // picked with a real mouse at 1.0 and 1.75.
    _ = @import("drawer_behaviours_tests.zig");
    // A 300-entity scene, a model with seven cards: the panel lays out only
    // the cards near what it shows, and the layout is the full draw's.
    _ = @import("drawer_window_tests.zig");
}
