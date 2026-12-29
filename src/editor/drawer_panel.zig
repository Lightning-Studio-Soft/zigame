//! The inspect drawer's property panel, drawn: the selected entity's name row and
//! its component cards (laid out only near the viewport, `panel_cards.zig`), the
//! prefab card, the note for a partly shared set, the panel's page keys, one
//! component's card, the Environment presets, and the foot — the add-component
//! dropdown and the Delete button. Methods of `InspectDrawer`, re-declared there.

const std = @import("std");
const search_field = @import("search_field.zig");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const import_card = @import("import_card.zig");
const panel_cards = @import("panel_cards.zig");
const transcript_window = @import("transcript_window.zig");
const theme_dvui = @import("theme_dvui.zig");
/// Only for `noteTextWidth`: what a field shows and how wide that is, so the
/// layout lint can say "this box is narrower than its value" (`ui_lint.clipped`).
const ui_dump = @import("ui_dump.zig");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const serialization = @import("../scene/serialization.zig");
const context_mod = @import("context.zig");
const reactions_editor = @import("reactions_editor.zig");
const drawer_variations = @import("drawer_variations.zig");
const environment_card = @import("environment_card.zig");
const drawer_states = @import("drawer_states.zig");
const preview_copies = @import("preview_copies.zig");
const Context = context_mod.Context;
const World = world_mod.World;
const Entity = api.Entity;
const FieldDescriptor = component_meta.FieldDescriptor;
const ComponentMeta = component_meta.ComponentMeta;
const log = @import("../util/log.zig").scoped(.inspect);
const prefab_card = @import("prefab_card.zig");
const prefab_mod = @import("../scene/prefab.zig");
const package_behaviours = @import("../packages/behaviours.zig");

const inspect_drawer = @import("inspect_drawer.zig");
const drawer_field_rows = @import("drawer_field_rows.zig");
const drawer_fields = @import("drawer_fields.zig");
const drawer_multi = @import("drawer_multi.zig");
const drawer_sections = @import("drawer_sections.zig");
const drawer_rules = @import("drawer_rules.zig");
const drawer_widgets = @import("drawer_widgets.zig");
const row_height = inspect_drawer.row_height;
const control_height = inspect_drawer.control_height;
const panel_floor = inspect_drawer.panel_floor;
const panel_card_max = inspect_drawer.panel_card_max;
const add_limit = inspect_drawer.add_limit;
const max_listed_behaviours = inspect_drawer.max_listed_behaviours;
const behaviour_path_capacity = inspect_drawer.behaviour_path_capacity;
const scripts_group_title = inspect_drawer.scripts_group_title;
const category_order = inspect_drawer.category_order;
const add_component_tag = inspect_drawer.add_component_tag;
const InspectDrawer = inspect_drawer.InspectDrawer;
const partial_note_tag = inspect_drawer.partial_note_tag;
const remove_component_tags = inspect_drawer.remove_component_tags;
const edgeOpts = drawer_field_rows.edgeOpts;
const count_text_max = drawer_fields.count_text_max;
const subjectText = drawer_fields.subjectText;
const sharedBy = drawer_multi.sharedBy;
const carriedBy = drawer_multi.carriedBy;
const recordPlayEdit = drawer_rules.recordPlayEdit;
const recordPlayRemoval = drawer_rules.recordPlayRemoval;
const deleteArmed = drawer_rules.deleteArmed;
const deleteCaption = drawer_rules.deleteCaption;
const chip_height = drawer_widgets.chip_height;
const valueWrap = drawer_widgets.valueWrap;
const fieldDropdownRich = drawer_widgets.fieldDropdownRich;
const isPrefabLink = drawer_widgets.isPrefabLink;
const textField = drawer_widgets.textField;
const setBuffer = drawer_widgets.setBuffer;
const trimmed = drawer_widgets.trimmed;

/// Name, id, the components, "Add component" and "Delete entity".
pub fn drawEntity(self: *InspectDrawer, ctx: *Context, session: *Session, entity: Entity) void {
    const theme = ds.tokens.current;
    {
        // The selected entity's own line is a BLOCK of the drawer, not one
        // more row beside the "Inspect" bar: the two have nothing to line
        // up with each other, and as siblings the lint rightly asked them
        // to (`ui_lint.column` compares every stacked row in a container).
        var block = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        defer block.deinit();
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{
            .expand = .horizontal,
            .padding = ds.paddingXY(layout.snap(theme.space_md), layout.snap(theme.space_sm)),
            .min_size_content = .{ .w = 0, .h = control_height },
        });
        defer row.deinit();
        self.chrome.name_row = row.data().rectScale().r;
        self.drawNameField(session, entity);
        var id_buffer: [16]u8 = undefined;
        const id_text = std.fmt.bufPrint(&id_buffer, "#{d}", .{entity}) catch "#?";
        dvui.labelNoFmt(@src(), id_text, .{}, .{
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = theme_dvui.onGlass(.muted) },
            .gravity_y = 0.5,
        });
        // Multi-select: the NAME is the primary's (a name is the one thing
        // each entity keeps for itself) and the cards below edit the whole
        // set, so how big the set is is said here (a gizmo drag moves them all too).
        if (self.state.selection.count() > 1) {
            // ⚠ **Its height is SET, not left to the font**: a label's
            // line box is a fraction of a pixel, so a chip padded around it
            // and centred in the 28 px row put its top edge 0.3 of a
            // physical pixel off the grid at 175 % (`ui_lint.snapped`,
            // `drawer_multi_tests.zig`). The padding is snapped DOWN and
            // the content takes the rest — `textFieldEx`'s arithmetic.
            const chip_font = ds.font(theme.font_size_md);
            const chip_line = chip_font.textHeight();
            const chip_pad_y = layout.snapDown(@max(0, (chip_height - chip_line) / 2));
            const chip_content_h = @max(chip_line, chip_height - 2 * chip_pad_y);
            var chip = dvui.box(@src(), .{}, .{
                .gravity_y = 0.5,
                .padding = ds.paddingXY(theme.space_sm, chip_pad_y),
                .min_size_content = .{ .w = 0, .h = chip_content_h },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = chip_content_h },
                .background = true,
                // The design system's own tonal pair: a surface that is
                // MIXED towards the accent, and the text mixed the other
                // way. Text sits ON this one, so it is a background and
                // stays tonal rather than becoming a solid accent chip
                // (dvui-ds `d800c43`, "Two tiers, and the rule that picks
                // one").
                .color_fill = .{ .color = theme.accentSoft() },
                .corners = dvui.CornerRect.round(theme.radius_sm),
            });
            var more_buffer: [24]u8 = undefined;
            const more_text = std.fmt.bufPrint(&more_buffer, "+{d} more", .{self.state.selection.count() - 1}) catch "+more";
            dvui.labelNoFmt(@src(), more_text, .{}, .{
                .font = chip_font,
                .color_text = .{ .color = theme.accentOnSoft() },
                .padding = .{},
                .gravity_y = 0.5,
            });
            chip.deinit();
        }
    }

    {
        // ⚠ **A scroll area's MINIMUM size is its whole content height**
        // (dvui), so a tall stack of component cards claims every pixel of
        // the panel and the footer under it — the add-component dropdown
        // and Delete entity — is squeezed to nothing, or, when there is a
        // little room left, drawn on top of itself. Seen live at 175 %
        // maximised with three cards on the Cube (2026-09-05): the two
        // controls overlapped in a 40 px strip at the drawer's bottom edge.
        // This viewport box caps what the column sees, the same pair
        // `chat_pane.drawMessages` uses for the transcript over the
        // composer.
        var viewport = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .max_size_content = .{ .w = dvui.max_float_safe, .h = panel_floor },
        });
        defer viewport.deinit();
        // **Before the scroll area exists**, so the four keys are claimed
        // ahead of dvui's own container (`ScrollAreaWidget.init` runs
        // `processEvents` for it) and there is one answer to `PageDown`
        // rather than two. What it decides is applied to the live
        // `ScrollInfo` below.
        const scroll_to = self.panelKeyScroll(ctx, viewport.data());
        var scroll = ds.scrollArea(@src()).expand(.both).draw();
        defer scroll.deinit();
        if (scroll_to) |wanted| scroll.sa.si.scrollToOffset(.vertical, wanted);
        // Measured while it draws, never recomputed afterwards: a scroll
        // extent is a relation between the container's content rect, its
        // virtual size and the footer below it, and a rect a test derives
        // for itself is a rect that can agree with a broken layout
        // (`PanelMeasure`).
        self.panel = .{
            .drawn = true,
            .viewport = if (scroll.sa.scroll) |*container|
                container.data().contentRectScale().r
            else
                .{},
            .content_height = scroll.sa.si.virtual_size.h,
            .viewport_height = scroll.sa.si.viewport.h,
            .offset = scroll.sa.si.viewport.y,
            .max_offset = scroll.sa.si.scrollMax(.vertical),
            .thumb = if (scroll.sa.vbar_grab) |grab| grab.rect else null,
        };
        // The cards refill this as they draw, below.
        self.panel_card_top_len = 0;
        // ⚠ **The bottom padding is part of the SCROLL EXTENT.** The
        // scrolled content ends exactly where the footer begins, so with
        // nothing under the last card the end of the scroll put its
        // rounded bottom corners on the footer's hairline — measured at
        // 175 %, the last card's border rect ended 0.00 px above the
        // footer's top edge, which is what "the last card stays behind the
        // footer" reads as. It is the panel's own inset, not a new number,
        // and it counts into the content's min size (and so into
        // `ScrollInfo.virtual_size`) by itself, which is why the extent
        // and the viewport still agree afterwards. No padding on TOP: the
        // name row above already ends in one.
        var stack = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{
            .expand = .horizontal,
            .padding = ds.paddingEach(0, theme.space_md, theme.space_md, theme.space_md),
        });
        defer stack.deinit();
        // **One label column for the WHOLE panel**, Unity-style, measured
        // over every component the entity has rather than per card. Per
        // card, "Position / Rotation / Scale" and "Cast Shadow / Receive
        // Shadow" produced two different left edges and the panel read as
        // two tables stacked; one column makes every name in the inspector
        // start at the same x and every value line up down the panel (owner
        // review, 2026-09-05).
        // **Several selected: the cards edit the SET**.
        // Only a component every one of them carries
        // is a card; a field that differs across them is drawn mixed; a
        // commit writes to all of them. One selected is the old drawer
        // exactly — the same cards, the same pixels.
        const set = self.cardSet(entity);
        const several = set.len > 1;
        const column = self.panelColumnWidth(session, set);
        // **First, above the components**: how the FILE this entity shows is
        // read (docs/ASSETS.md → "Import settings"). It is not a component
        // and it is not per entity, so it is not in the loop below — and it
        // goes FIRST because it is what a person who just dropped an asset
        // came to the panel for, and because the panel's last card is the
        // one that falls below the fold on a short drawer. It is about ONE
        // file, so it is the primary's alone and not drawn for a set.
        // **Above even that: the prefab this entity came from** — what it
        // overrides, Apply and Revert. Also
        // the primary's alone: an instance is one thing, not a set.
        self.refreshPrefabInfo(session, if (several) null else entity);
        // The cards, laid out only near what the panel shows
        // (`drawCards`).
        self.drawCards(session, entity, set, column, stack);
        if (several) self.drawPartialNote(session, set);
    }

    // Snapped, like every other edge in the drawer: an unsnapped 1 px rule
    // at 175 % is 1.75 physical pixels, and the footer's own top edge — and
    // the viewport above it, which takes what is left — inherits the
    // quarter.
    var footer_options = edgeOpts(.{ .y = layout.snap(theme.border_width) }, theme.surface_1, theme.border_subtle);
    footer_options.padding = ds.paddingXY(layout.snap(theme.space_md), layout.snap(theme.space_sm));
    // The panel's bottom corners are this bar's: rounded like the glass, the
    // way the header rounds the top two (`inspect_drawer.panelTop`).
    footer_options.corners = inspect_drawer.panelBottom(theme.preview_radius);
    // Its OWN height, stated: two controls and the gap between them. The
    // viewport above caps the scroll area, and this is the floor that makes
    // the cap mean something — a footer that asks for nothing is given
    // nothing, whatever is above it.
    footer_options.min_size_content = .{ .w = 0, .h = 2 * control_height + theme.space_sm };
    var footer = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, footer_options);
    defer footer.deinit();
    self.panel.footer = footer.data().rectScale().r;
    self.drawAddComponent(session, entity);
    self.drawDelete(ctx, session, entity);
}

/// **The panel's cards, laying out only the ones near what it shows**
/// (`panel_cards.zig`).
/// In order: the prefab card, the import card, one card per
/// component the cards edit.
///
/// Each card sits in a row of its own in `stack`, whose height dvui
/// measured on the pass before (`minSizeGet`); a card out of the band keeps
/// that height while it is not drawn, and a run of such cards is one spacer
/// exactly as tall as they were, so the scroll extent, the bar and every
/// drawn card's place are what drawing them all gives. The cards a spacer
/// stands for are still noted where they would be (`noteCard`), so
/// `PanelMeasure` and the page keys' card tops do not change either.
pub fn drawCards(
    self: *InspectDrawer,
    session: *Session,
    entity: Entity,
    set: []const Entity,
    column: f32,
    stack: *dvui.BoxWidget,
) void {
    var cards_buffer: [panel_card_limit]panel_cards.Card = undefined;
    const listed = self.panelCards(session, entity, set, &cards_buffer);
    const cards = listed orelse &[_]panel_cards.Card{};
    self.panel_cards_total = cards.len;
    self.panel_cards_drawn = 0;
    const metas = session.registry.allMetas();
    const theme = ds.tokens.current;
    const content = stack.data().contentRectScale();
    const pixel_scale = if (content.s > 0) content.s else 1;
    const windowed = listed != null and !self.draw_all_cards and self.card_heights.sync(
        session.allocator,
        panel_cards.keyCount(metas.len),
        .{ .entity = entity, .selected = set.len, .width = content.r.w / pixel_scale },
    );
    if (!windowed) {
        if (listed == null) {
            // More cards than the walk keeps track of: drawn whole.
            self.drawEveryCard(session, entity, set, column);
            return;
        }
        for (cards) |card| self.drawCard(session, entity, card, column, 0);
        self.panel_cards_drawn = cards.len;
        return;
    }
    // What every card's row measured on the pass before; a card that was
    // not drawn keeps what it measured when it last was.
    const stack_id = stack.data().id;
    var heights: [panel_card_limit]f32 = undefined;
    for (cards, 0..) |card, index| {
        const key = card.key();
        if (dvui.minSizeGet(stack_id.extendId(cardRowSrc(), key))) |size| self.card_heights.note(key, size.h);
        heights[index] = self.card_heights.get(key);
    }
    var walker: transcript_window.Walker = .{
        .heights = heights[0..cards.len],
        .top = content.r.y,
        .gap = theme.space_sm,
        .scale = pixel_scale,
        .band = .aroundBy(self.panel.viewport.y, self.panel.viewport.h, panel_cards.bandMargin(pixel_scale)),
    };
    const rows: CardRows = .{ .cards = cards, .focused = self.focused_card };
    var focused_now: ?usize = null;
    while (true) {
        const start = walker.cursor orelse walker.top;
        const step = walker.next(rows) orelse break;
        switch (step) {
            .draw => |index| {
                const key = cards[index].key();
                const before = dvui.lastFocusedIdInFrame();
                self.drawCard(session, entity, cards[index], column, heights[index]);
                if (dvui.lastFocusedIdInFrameSince(before) != null) focused_now = key;
                self.panel_cards_drawn += 1;
            },
            .spacer => |run| {
                var spacer = dvui.box(@src(), .{}, .{
                    .id_extra = cards[run.first].key(),
                    .expand = .horizontal,
                    .min_size_content = .{ .w = 0, .h = run.height },
                });
                spacer.deinit();
                var places = panel_cards.SpacerCards.init(heights[0..cards.len], run.first, run.count, start, theme.space_sm, pixel_scale);
                while (places.next()) |place| {
                    self.noteCard(.{ .x = content.r.x, .y = place.y, .w = content.r.w, .h = place.h });
                }
            },
        }
    }
    self.focused_card = focused_now;
}

/// The most cards the walk keeps track of; an entity with more (no real
/// one has) is drawn whole, as before.
const panel_card_limit: usize = 64;

/// This frame's cards in the order they are drawn, or null when there are
/// more than `panel_card_limit`.
pub fn panelCards(
    self: *const InspectDrawer,
    session: *Session,
    entity: Entity,
    set: []const Entity,
    buffer: *[panel_card_limit]panel_cards.Card,
) ?[]const panel_cards.Card {
    var count: usize = 0;
    if (self.prefab_info != null) {
        buffer[count] = .prefab;
        count += 1;
    }
    // The import card is about ONE file, so it is the primary's alone.
    if (set.len <= 1 and hasImportCard(session, entity)) {
        buffer[count] = .import;
        count += 1;
    }
    for (session.registry.allMetas(), 0..) |*meta, index| {
        if (!sharedBy(&session.world, meta, set)) continue;
        // The link to a prefab is the card above, never a card of its own.
        if (isPrefabLink(meta)) continue;
        if (count == buffer.len) return null;
        buffer[count] = .{ .component = index };
        count += 1;
    }
    return buffer[0..count];
}

/// Every card, the way the panel drew them before it kept a list.
pub fn drawEveryCard(self: *InspectDrawer, session: *Session, entity: Entity, set: []const Entity, column: f32) void {
    if (self.prefab_info) |*info| self.drawPrefabCard(session, entity, info);
    if (set.len <= 1) self.drawImportSettings(session, entity, column);
    for (session.registry.allMetas(), 0..) |*meta, index| {
        if (!sharedBy(&session.world, meta, set)) continue;
        if (isPrefabLink(meta)) continue;
        self.drawComponent(session, entity, meta, index, column);
    }
}

/// One card, in its row. `remembered` is the height it last measured: what
/// its row is laid out at on a pass when dvui has forgotten the row (the
/// card was a spacer on the pass before), so the cards after it sit where
/// the spacer said they would.
pub fn drawCard(self: *InspectDrawer, session: *Session, entity: Entity, card: panel_cards.Card, column: f32, remembered: f32) void {
    const src = cardRowSrc();
    const key = card.key();
    const forgotten = dvui.minSizeGet(dvui.parentGet().data().id.extendId(src, key)) == null;
    var row = dvui.box(src, .{ .dir = .vertical }, .{
        .id_extra = key,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = if (forgotten) remembered else 0 },
    });
    defer row.deinit();
    switch (card) {
        .prefab => if (self.prefab_info) |*info| self.drawPrefabCard(session, entity, info),
        .import => self.drawImportSettings(session, entity, column),
        .component => |index| {
            const metas = session.registry.allMetas();
            if (index < metas.len) self.drawComponent(session, entity, &metas[index], index, column);
        },
    }
}

/// Where a card's row is made: one location, so `drawCards` can name the
/// id dvui gives the row it is about to draw.
pub fn cardRowSrc() std.builtin.SourceLocation {
    return @src();
}

/// Which cards may go undrawn while out of sight: all but the one holding
/// the keyboard.
const CardRows = struct {
    cards: []const panel_cards.Card,
    focused: ?usize,

    pub fn canSkip(self: CardRows, index: usize) bool {
        const focused = self.focused orelse return true;
        return self.cards[index].key() != focused;
    }
};

/// The entity shows a file with import settings: the import card is drawn.
pub fn hasImportCard(session: *Session, entity: Entity) bool {
    const asset = import_card.assetOf(&session.world, entity) orelse return false;
    return import_card.fieldsFor(asset.kind).len > 0;
}

/// **Measure the primary entity against its prefab**, for this frame's
/// card and field marks; null (and nothing measured) when it is not part
/// of an instance. The cheap test comes first: most entities are not.
pub fn refreshPrefabInfo(self: *InspectDrawer, session: *Session, entity: ?Entity) void {
    self.prefab_marks_drawn = 0;
    self.prefab_info = null;
    const target = entity orelse return;
    const root = prefab_mod.instanceRoot(&session.world, target) orelse return;
    if (self.prefab_arena == null) self.prefab_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const arena = &self.prefab_arena.?;
    _ = arena.reset(.retain_capacity);
    self.prefab_info = prefab_mod.describe(arena.allocator(), &session.prefabs, &session.world, target) catch |err| blk: {
        log.warn("prefab card: {s}", .{@errorName(err)});
        break :blk null;
    };
    self.prefab_is_root = root == target;
}

/// **The prefab card**, and what its buttons do: each one op and one
/// direct edit, captioned in the words the card used.
pub fn drawPrefabCard(self: *InspectDrawer, session: *Session, entity: Entity, info: *const prefab_mod.Info) void {
    // Another entity's overrides are another list.
    if (self.prefab_searched != entity) {
        self.prefab_searched = entity;
        self.prefab_search = .{ .opening = false };
    }
    if (self.prefab_search.focused and self.prefab_search.text().len > 0 and search_field.takeEscape()) _ = self.prefab_search.clear();
    const drawn = prefab_card.draw(info, self.prefab_is_root, session.play_state != .stopped, &self.prefab_search);
    self.noteCard(drawn.rect);
    const root_name = session.world.getName(info.root) orelse "the instance";
    switch (drawn.action) {
        .none => {},
        .apply => {
            const applied = session.ops().applyPrefab(session.allocator, .{ .entity = entity }) catch |err| {
                log.err("apply to prefab: {s}", .{@errorName(err)});
                return;
            };
            defer Session.freeAppliedPrefab(session.allocator, applied);
            self.noteEdit("Applied {s} to {s}", .{ root_name, applied.path });
        },
        .revert_all => {
            session.ops().revertOverrides(.{ .entity = info.root }) catch |err| {
                log.err("revert instance: {s}", .{@errorName(err)});
                return;
            };
            self.noteEdit("Reverted {s} to its prefab", .{root_name});
        },
        .revert => |index| {
            const mark = info.marks[index];
            const request: api.RevertOverridesRequest = switch (mark.kind) {
                .changed => .{ .entity = entity, .component = mark.component, .field = mark.field },
                .added, .removed => .{ .entity = entity, .component = mark.component },
                .renamed => .{ .entity = entity, .field = "name" },
            };
            session.ops().revertOverrides(request) catch |err| {
                log.err("revert override: {s}", .{@errorName(err)});
                return;
            };
            var text_buffer: [96]u8 = undefined;
            self.noteEdit("Reverted {s}'s {s}", .{ session.world.getName(entity) orelse "the entity", prefab_card.markText(&text_buffer, mark) });
        },
    }
}

/// Whether this field of the primary entity is a prefab override the grid
/// marks (the card's own rule, `prefab_card.fieldMarked`).
pub fn fieldIsOverride(self: *const InspectDrawer, meta: *const ComponentMeta, descriptor: *const FieldDescriptor) bool {
    if (self.edit_set.len > 1) return false;
    const info = self.prefab_info orelse return false;
    return prefab_card.fieldMarked(&info, self.prefab_is_root, meta.name, descriptor.name);
}

/// **The entities the cards edit**: the whole selection while several are
/// selected, otherwise just `primary`. Remembered in `edit_set` for the
/// commits the cards make this frame.
pub fn cardSet(self: *InspectDrawer, primary: Entity) []const Entity {
    if (self.state.selection.count() > 1) {
        self.edit_set = self.state.selection.slice();
    } else {
        self.single_set[0] = primary;
        self.edit_set = self.single_set[0..1];
    }
    return self.edit_set;
}

/// Most component names the partial line lists before it counts the rest.
const partial_names_max: usize = 3;

/// **The components only SOME of the selected entities carry**, named in
/// one line under the cards ("Not on all 3: RigidBody, Spinner") rather
/// than drawn as cards: a card edits every entity it is shown for, and
/// these are not on every one. Narrow the selection to edit them. Nothing
/// is drawn when the set shares everything it has.
pub fn drawPartialNote(self: *InspectDrawer, session: *Session, set: []const Entity) void {
    _ = self;
    var buffer: [160]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    var named: usize = 0;
    var more: usize = 0;
    for (session.registry.allMetas()) |*meta| {
        if (isPrefabLink(meta)) continue;
        const carriers = carriedBy(&session.world, meta, set);
        if (carriers == 0 or carriers == set.len) continue;
        if (named == partial_names_max) {
            more += 1;
            continue;
        }
        if (named == 0) {
            writer.print("Not on all {d}: ", .{set.len}) catch return;
        } else {
            writer.writeAll(", ") catch return;
        }
        writer.writeAll(meta.name) catch return;
        named += 1;
    }
    if (named == 0) return;
    if (more > 0) writer.print(" +{d}", .{more}) catch return;
    const text = writer.buffered();
    const theme = ds.tokens.current;
    var note = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .expand = .horizontal,
        .tag = partial_note_tag,
    });
    defer note.deinit();
    // The dump carries what the line says, so a test reads the names.
    ui_dump.noteText(note.data().id.asU64(), text);
    dvui.labelNoFmt(@src(), text, .{ .ellipsize = true }, .{
        .expand = .horizontal,
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.muted) },
    });
}

/// **One card just drew.** Remembers it as the panel's last card (the cards
/// draw in order, so the last writer wins) and where it starts in the
/// panel's own SCROLLED coordinates, which is what `PageUp`/`PageDown` land
/// on. `rect` is the card's border rect, in physical pixels.
///
/// The conversion is the panel's own measurement, not a guess: a physical y
/// minus the viewport's own physical y is how far down the view the card
/// is, and adding the scroll offset makes it an offset into the content.
pub fn noteCard(self: *InspectDrawer, rect: dvui.Rect.Physical) void {
    self.panel.last_card = rect;
    if (self.panel_card_top_len == panel_card_max) return;
    const pixel_scale = dvui.windowNaturalScale();
    if (pixel_scale <= 0) return;
    const top = (rect.y - self.panel.viewport.y) / pixel_scale + self.panel.offset;
    self.panel_card_tops[self.panel_card_top_len] = top;
    self.panel_card_top_len += 1;
}

/// **`Home`, `End`, `PageUp` and `PageDown` in the property panel**, or
/// null when none of them was pressed for it. The answer is an offset for
/// `ScrollInfo.scrollToOffset`, which clamps it to this frame's extent.
///
/// Two reasons this is here rather than left to dvui. Its scroll container
/// binds the arrows and the page keys but **not** `Home`/`End` at all, and
/// it only ever sees a key once something inside it has taken the keyboard
/// — a bare pointer over the panel is not enough. So the panel answers for
/// the four keys itself, on the same rule the preview uses for its own:
/// the pointer is over it and no text field is being typed in.
///
/// Called BEFORE the scroll area is built, so the event is claimed ahead of
/// dvui's own handler and `PageDown` has one meaning rather than two. It
/// therefore reads the PREVIOUS frame's measurement, which is the frame the
/// person was looking at when they pressed the key.
pub fn panelKeyScroll(self: *InspectDrawer, ctx: *Context, area: *dvui.WidgetData) ?f32 {
    if (ctx.text_input_active) return null;
    const measured = self.panel;
    if (!measured.drawn or measured.viewport.h <= 0) return null;
    if (!measured.viewport.contains(dvui.currentWindow().mouse_pt)) return null;
    var wanted: ?f32 = null;
    for (dvui.events()) |*event| {
        if (event.evt != .key or event.handled) continue;
        const key = event.evt.key;
        if (key.action == .up) continue;
        if (key.mod.control() or key.mod.command() or key.mod.shift() or key.mod.alt()) continue;
        wanted = switch (key.code) {
            .home => 0,
            // Past the end on purpose: `scrollToOffset` clamps to THIS
            // frame's extent, so `End` lands on the last card even when the
            // content grew since the frame that was measured.
            .end => dvui.max_float_safe,
            .page_up => self.panelPage(.up),
            .page_down => self.panelPage(.down),
            else => continue,
        };
        event.handle(@src(), area);
    }
    return wanted;
}

/// Where a page key lands: **the top edge of a card**, so the new view
/// never starts halfway through one. Down takes the last card that starts
/// within a page of here, up the first that starts within a page back —
/// neither skips content, and a card taller than the whole viewport falls
/// back to a plain page rather than refusing to move.
pub fn panelPage(self: *const InspectDrawer, direction: enum { up, down }) f32 {
    const measured = self.panel;
    const page = @max(measured.viewport_height, control_height);
    const tops = self.panel_card_tops[0..self.panel_card_top_len];
    // Half a pixel: a card top that is where we already are is not a move.
    const slop: f32 = 0.5;
    switch (direction) {
        .down => {
            const limit = measured.offset + page;
            var best = measured.offset;
            for (tops) |top| {
                if (top <= limit + slop and top > best + slop) best = top;
            }
            return if (best > measured.offset + slop) best else limit;
        },
        .up => {
            const limit = measured.offset - page;
            var best: f32 = measured.offset;
            for (tops) |top| {
                if (top >= limit - slop and top < best - slop) best = top;
            }
            return if (best < measured.offset - slop) best else limit;
        },
    }
}

/// The name field. Commits through `ops.rename`, like every other edit
/// here — never `World.setName` (see the file header).
pub fn drawNameField(self: *InspectDrawer, session: *Session, entity: Entity) void {
    const stored = session.world.getName(entity) orelse "";
    if (self.name_entity != entity) {
        self.name_entity = entity;
        self.name_editing = false;
    }
    if (!self.name_editing) setBuffer(&self.name_buffer, stored);
    const result = textField(@src(), 1, &self.name_buffer, "Name");
    const typed = trimmed(&self.name_buffer);
    const should_commit = result.enter_pressed or (self.name_editing and !result.focused);
    self.name_editing = result.focused;
    if (should_commit and typed.len > 0 and !std.mem.eql(u8, typed, stored)) {
        // Same verb as the tree row's field: one `ops.rename`, one caption.
        self.renameTo(session, entity, typed);
        self.refreshLabel(&session.world);
    }
}

pub fn drawComponent(self: *InspectDrawer, session: *Session, entity: Entity, meta: *const ComponentMeta, index: usize, column: f32) void {
    const theme = ds.tokens.current;
    var card = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = index,
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.surface_2 },
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.paddingXY(theme.space_sm, theme.space_sm),
    });
    defer card.deinit();
    // This card's place in the panel, for the tag on its `×` (past
    // `panel_card_max` cards, no tag: a tag must be unique in a frame).
    const card_slot = self.panel_card_top_len;
    // The cards are drawn in order, so the last one to write this is the
    // last card in the panel — the one a short drawer hides behind the
    // footer (`PanelMeasure`).
    self.noteCard(card.data().rectScale().r);

    {
        var head = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
            .id_extra = index,
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = row_height },
        });
        defer head.deinit();
        dvui.labelNoFmt(@src(), meta.name, .{}, .{
            .id_extra = index,
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.primary) },
            .gravity_y = 0.5,
        });
        ds.spacer(@src());
        // Tagged by the card's place, so a test presses the real button;
        // the box is the button's own size and centred where it was.
        var remove_wrap = dvui.box(@src(), .{ .dir = .horizontal }, .{
            .id_extra = index,
            .gravity_y = 0.5,
            .tag = if (card_slot < remove_component_tags.len) remove_component_tags[card_slot] else null,
        });
        const remove_pressed = ds.iconButton(@src(), "remove_component", ds.icons.x).variant(.ghost).size(.sm).idExtra(index).draw();
        const remove_rect = remove_wrap.data().borderRectScale().r;
        remove_wrap.deinit();
        var remove_tip: [96]u8 = undefined;
        ds.tooltip(@src(), remove_rect).text(std.fmt.bufPrint(&remove_tip, "Remove {s}", .{meta.name}) catch "Remove").draw();
        if (remove_pressed) {
            self.removeFromSet(session, entity, meta);
            return;
        }
    }

    // ⚠ **The field rows live in their own box, under the header row.**
    // The card's label column is a property of the FIELDS, and the header
    // is not one of them — with the header a sibling of the rows, "every
    // row's value starts at the same x" had to be true of the header's
    // spacer as well, which it never can be (`ui_lint.column`). One box for
    // the rows makes the grid a statement about the grid.
    var fields = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = index,
        .expand = .horizontal,
    });
    var fields_open = true;
    defer if (fields_open) fields.deinit();
    // The Environment's time-of-day presets lead its card: the one click
    // most people want before any of the eighteen numbers under it.
    if (self.edit_set.len <= 1) self.drawEnvironmentPresets(session, meta, index, column);
    var section_start: usize = 0;
    while (section_start < meta.fields.len) {
        const section_end = drawer_sections.runEnd(meta.fields, section_start);
        defer section_start = section_end;
        // Fields that share a section are under its heading, and drawn while
        // it is open.
        if (meta.fields[section_start].section.len > 0 and
            !drawer_sections.drawHeading(self, session, entity, meta, meta.fields[section_start..section_end], index * 256 + section_start)) continue;
        for (meta.fields[section_start..section_end], section_start..) |*descriptor, field_index| {
            // Re-read the component for every field: a commit on the previous
            // field may have moved the store's bytes.
            const ptr = session.world.getComponentByMeta(entity, meta) orelse return;
            const key = index * 256 + field_index;
            self.drawField(session, entity, meta, descriptor, ptr, key, column);
        }
    }
    // Where an animation state machine is: one read-only line, one entity's;
    // its Graph button asks the preview for the state graph sheet.
    if (self.edit_set.len <= 1 and drawer_states.drawMachineState(session, entity, meta, index, column, self.rowWidth())) self.graph_request = entity;
    if (self.edit_set.len <= 1) preview_copies.drawRow(self, session, entity, meta, index, column);
    // A script's OWN fields and a reactions table belong to one entity:
    // two scripts declare different fields, and a row table is that
    // entity's list, not a value the set can share. Both are edited one
    // entity at a time.
    const several = self.edit_set.len > 1;
    if (!several) self.drawScriptFields(session, entity, meta, index, column);
    // The row table is not a field row and does not share the field box:
    // its own rows are indented under a heading and its buttons are on the
    // heading's line, neither of which belongs to the label column.
    fields.deinit();
    fields_open = false;
    if (several) return;
    // The row table LAST, under the plain fields, because it is the tallest
    // thing on the card and because "when this happens, do that" reads
    // after "what this is".
    for (meta.rows) |*table| {
        if (std.mem.eql(u8, table.name, reactions_editor.reactions.table_name)) {
            self.drawReactions(session, entity, meta, table, index, column);
        } else if (meta.type_id == components.typeId(components.Spawner) and std.mem.eql(u8, table.name, drawer_variations.table_name)) {
            // What each copy gets its own value of (docs/EDITOR.md -> "Spawners").
            self.drawVariations(session, entity, meta, table, index, column);
        }
    }
}

/// **The card's `×`**: take `meta` off every entity the cards edit — the
/// primary alone, or the whole selection while several are selected. One
/// caption either way, so it is one checkpoint.
pub fn removeFromSet(self: *InspectDrawer, session: *Session, primary: Entity, meta: *const ComponentMeta) void {
    const set = if (self.edit_set.len > 0) self.edit_set else &[_]Entity{primary};
    var removed: usize = 0;
    var last: Entity = primary;
    for (set) |target| {
        session.ops().removeComponent(target, meta.name) catch |err| {
            log.err("remove {s} from {d}: {s}", .{ meta.name, target, @errorName(err) });
            continue;
        };
        // Recorded like every other play-mode change, so Stop's Keep card
        // can take the component off the edit-mode scene too rather than
        // silently putting it back.
        recordPlayRemoval(&session.play_changes, session.play_state, target, meta.name);
        removed += 1;
        last = target;
    }
    if (removed == 0) return;
    var subject_buffer: [world_mod.Name.max_len + count_text_max]u8 = undefined;
    const subject = subjectText(&subject_buffer, session.world.getName(last) orelse "an entity", removed);
    self.noteEdit("Removed {s} from {s}", .{ meta.name, subject });
}

/// **The Environment card's Noon / Sunset / Night row**
/// (`editor/environment_card.zig`): one row in the card's own grid — the
/// label in the label column, three buttons sharing the value column —
/// and a click is the `set_environment` op with one caption.
pub fn drawEnvironmentPresets(self: *InspectDrawer, session: *Session, meta: *const ComponentMeta, index: usize, column: f32) void {
    if (!std.mem.eql(u8, meta.name, components.environment_mod.meta.name)) return;
    const theme = ds.tokens.current;
    const key = index * 256 + 255;
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
        .id_extra = key,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = row_height },
    });
    defer row.deinit();
    // An empty label cell, like the import card's Auto-detect row: the
    // three words are their own label, and a caption in a column measured
    // for "Sky" and "Fog" would be cut (the lint says so).
    var label_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = key,
        .min_size_content = .{ .w = column, .h = row_height },
        .max_size_content = .{ .w = column, .h = dvui.max_float_safe },
        .gravity_y = 0.5,
    });
    label_box.deinit();
    var wrap = valueWrap(@src(), key, .horizontal);
    defer wrap.deinit();
    var buttons = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{ .id_extra = key, .expand = .horizontal, .gravity_y = 0.5 });
    defer buttons.deinit();
    for (environment_card.order, environment_card.tags, 0..) |preset, tag, slot| {
        // Tagged by preset, so a test presses the real button.
        var tagged = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = slot, .expand = .horizontal, .tag = tag });
        const pressed = ds.button(@src(), environment_card.buttonLabel(preset))
            .variant(.outlined)
            .size(.sm)
            .expand(.horizontal)
            .idExtra(slot)
            .draw();
        tagged.deinit();
        if (!pressed) continue;
        if (!environment_card.apply(session, preset)) continue;
        var caption_buffer: [48]u8 = undefined;
        self.noteEdit("{s}", .{environment_card.caption(&caption_buffer, preset)});
    }
}

/// Fill the entity picker with "none" plus every entity, and report how many
/// entries are usable. Names point into the world and are read this frame
/// only; nothing is allocated. Public for the test that pins the cap.
pub fn fillEntityChoices(self: *InspectDrawer, world: *const World) usize {
    self.entity_names[0] = "(none)";
    self.entity_ids[0] = serialization.null_entity;
    var count: usize = 1;
    var iterator = world.entityIterator();
    while (iterator.next()) |candidate| {
        if (count >= self.entity_names.len) break;
        self.entity_names[count] = world.getName(candidate) orelse "(unnamed)";
        self.entity_ids[count] = candidate;
        count += 1;
    }
    return count;
}

/// **Fill the Add-component picker, grouped by the registry's own
/// categories.** Returns how many entries were written.
///
/// The groups are the components' `ComponentMeta.category`, in
/// `category_order`, so nothing here decides what a component IS — a
/// component that changes category moves in the picker with no edit in the
/// editor. Each entry's tooltip is that component's `description`, which is
/// the same sentence the generated table in docs/PROJECT_FORMAT.md and the
/// agent's schema carry.
/// A heading with nothing under it is never written.
///
/// With several selected, a component is offered while ANY of them lacks
/// it, and picking it adds it to exactly those (`drawAddComponent`).
pub fn fillAddChoices(self: *InspectDrawer, session: *Session, set: []const Entity) usize {
    var count: usize = 0;
    var seen_first = false;
    @memset(&self.add_behaviours, null);
    @memset(&self.add_also, "");
    for (category_order) |category| {
        var wrote_heading = false;
        for (session.registry.allMetas()) |*meta| {
            if (!std.mem.eql(u8, meta.category, category.key)) continue;
            if (sharedBy(&session.world, meta, set)) continue;
            if (count + 2 > self.add_names.len) break;
            if (!wrote_heading) {
                // The FIRST entry may not be a heading: the dropdown shows
                // `entries[choice]` as its own label, and `choice` starts at
                // 0. Entry 0 is the invitation instead.
                if (!seen_first) {
                    self.add_names[count] = "Add component";
                    self.add_tooltips[count] = "";
                    self.add_headings[count] = false;
                    self.add_metas[count] = null;
                    count += 1;
                    seen_first = true;
                }
                self.add_names[count] = category.title;
                self.add_tooltips[count] = "";
                self.add_headings[count] = true;
                self.add_metas[count] = null;
                count += 1;
                wrote_heading = true;
            }
            self.add_names[count] = meta.name;
            self.add_tooltips[count] = meta.description;
            self.add_also[count] = meta.also;
            self.add_headings[count] = false;
            self.add_metas[count] = meta;
            count += 1;
        }
    }
    return self.fillBehaviourChoices(session, set, count);
}

/// **The Scripts group**: every behaviour a `Script` can name — the
/// project's own first, then each package's, which is what "the drawer
/// lists package behaviours beside the project's" means. Picking one adds
/// a `Script` with that path. Offered while a `Script` could be added.
pub fn fillBehaviourChoices(self: *InspectDrawer, session: *Session, set: []const Entity, first: usize) usize {
    var count = first;
    const script_meta = session.registry.getMetaByName(components.script_meta.name) orelse return count;
    if (sharedBy(&session.world, script_meta, set)) return count;
    self.refreshBehaviours(session);
    if (self.behaviour_count == 0) return count;
    if (count + 1 + self.behaviour_count > add_limit) return count;
    if (count == 0) {
        self.add_names[count] = "Add component";
        self.add_tooltips[count] = "";
        self.add_headings[count] = false;
        self.add_metas[count] = null;
        count += 1;
    }
    self.add_names[count] = scripts_group_title;
    self.add_tooltips[count] = "";
    self.add_headings[count] = true;
    self.add_metas[count] = null;
    count += 1;
    for (0..self.behaviour_count) |index| {
        self.add_names[count] = self.behaviour_labels[index][0..self.behaviour_label_lens[index]];
        self.add_tooltips[count] = self.behaviour_paths[index][0..self.behaviour_path_lens[index]];
        self.add_headings[count] = false;
        self.add_metas[count] = script_meta;
        self.add_behaviours[count] = self.behaviour_paths[index][0..self.behaviour_path_lens[index]];
        count += 1;
    }
    return count;
}

/// Re-read the behaviours when the session says they may have changed.
pub fn refreshBehaviours(self: *InspectDrawer, session: *Session) void {
    if (self.behaviours_seen) |seen| {
        if (seen == session.behaviours_revision) return;
    }
    self.behaviours_seen = session.behaviours_revision;
    self.behaviour_count = 0;
    var listed = package_behaviours.list(session.allocator, session.io, session.project.root) catch return;
    defer listed.deinit();
    for (listed.items) |behaviour| {
        if (self.behaviour_count == max_listed_behaviours) break;
        if (behaviour.path.len >= behaviour_path_capacity) continue;
        const index = self.behaviour_count;
        @memcpy(self.behaviour_paths[index][0..behaviour.path.len], behaviour.path);
        self.behaviour_path_lens[index] = @intCast(behaviour.path.len);
        const label = if (behaviour.package.len == 0)
            std.fmt.bufPrint(&self.behaviour_labels[index], "{s}.lua", .{behaviour.name})
        else
            std.fmt.bufPrint(&self.behaviour_labels[index], "{s}.lua \u{00B7} {s}", .{ behaviour.name, behaviour.package });
        const text = label catch self.behaviour_labels[index][0..0];
        self.behaviour_label_lens[index] = @intCast(text.len);
        self.behaviour_count += 1;
    }
}

/// Room for `behaviourFields`: a path of the most bytes listed, every byte
/// escaped as `\u00XX`.
pub const behaviour_fields_capacity = behaviour_path_capacity * 6 + 16;

/// The `Script` fields that name behaviour file `path`, `{"path":<path>}`,
/// the path JSON-quoted: a file name is the project's (or a package's), and a
/// quote or a backslash in it is not JSON between bare quotes.
pub fn behaviourFields(buffer: *[behaviour_fields_capacity]u8, path: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{{\"path\":{f}}}", .{std.json.fmt(path, .{})}) catch "{}";
}

/// `fillAddChoices` for a test: what the picker WOULD offer, without a
/// frame. The picker itself is drawn, and a scenario has to know the
/// entries to pick one by name.
pub fn fillAddChoicesForTest(self: *InspectDrawer, session: *Session, entity: Entity) usize {
    return self.fillAddChoices(session, &.{entity});
}

pub fn drawAddComponent(self: *InspectDrawer, session: *Session, entity: Entity) void {
    // The entities the cards edit: several selected add to every one that
    // lacks the pick.
    const set = if (self.edit_set.len > 0) self.edit_set else &[_]Entity{entity};
    const count = self.fillAddChoices(session, set);
    if (count == 0) return;
    if (self.add_choice >= count) self.add_choice = 0;
    var choice = self.add_choice;
    // The same cell the property grid's enums get, for the same two reasons:
    // the dropdown's height is the FONT's and lands off the pixel grid at
    // 175 %, and its `gravity_y = 0.5` centres it over whatever room the
    // parent gives it — in the footer's vertical box that put it ON TOP of
    // the Delete button below (seen live 2026-09-05, and the reason the
    // footer states its own height).
    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .min_size_content = .{ .w = 0, .h = control_height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = control_height },
    });
    const picked = fieldDropdownRich(
        @src(),
        0,
        &choice,
        self.add_names[0..count],
        "Add component",
        true,
        add_component_tag,
        .{
            .tooltips = self.add_tooltips[0..count],
            .headings = self.add_headings[0..count],
            .also = self.add_also[0..count],
            .invitation = true,
            .placeholder = "Search components",
            .noun = "component",
        },
    );
    cell.deinit();
    self.add_choice = choice;
    if (!picked or choice >= count) return;
    // An empty object adds the component with its registered defaults — and
    // replays as one, so adding a component while playing is keepable.
    const meta = self.add_metas[choice] orelse {
        // Entry 0 is the invitation, not a component.
        self.add_choice = 0;
        return;
    };
    const added = meta.name;
    // A behaviour entry adds a `Script` naming its file.
    var fields_buffer: [behaviour_fields_capacity]u8 = undefined;
    const behaviour = self.add_behaviours[choice];
    const fields_json: []const u8 = if (behaviour) |path| behaviourFields(&fields_buffer, path) else "{}";
    const shown = behaviour orelse added;
    self.add_choice = 0;
    var count_added: usize = 0;
    var last: Entity = entity;
    for (set) |target| {
        // One that already has it keeps what it has: an empty update on a
        // present component changes nothing, and saying "added" would lie.
        if (session.world.hasComponentByMeta(target, meta)) continue;
        session.ops().setComponent(.{
            .entity = target,
            .component = added,
            .fields_json = fields_json,
        }) catch |err| {
            log.err("add {s} to {d}: {s}", .{ shown, target, @errorName(err) });
            continue;
        };
        recordPlayEdit(&session.play_changes, session.play_state, target, added, fields_json);
        count_added += 1;
        last = target;
    }
    if (count_added == 0) return;
    var subject_buffer: [world_mod.Name.max_len + count_text_max]u8 = undefined;
    const subject = subjectText(&subject_buffer, session.world.getName(last) orelse "an entity", count_added);
    self.noteEdit("Added {s} to {s}", .{ shown, subject });
}

/// Delete, armed: the first click turns the button red for
/// `delete_arm_seconds`, the second one destroys. It works on the **whole
/// selection** (and each entity's descendants), and says how many.
pub fn drawDelete(self: *InspectDrawer, ctx: *Context, session: *Session, entity: Entity) void {
    _ = entity;
    const count = self.state.selection.count();
    if (count == 0) return;
    const armed = deleteArmed(ctx.now, self.delete_armed_at);
    var caption_buffer: [40]u8 = undefined;
    const caption = deleteCaption(&caption_buffer, count, armed);
    const clicked = ds.button(@src(), caption)
        .variant(if (armed) .danger else .outlined)
        .size(.sm)
        .expand(.horizontal)
        .icon("delete_entity", ds.icons.trash_2)
        .iconFirst()
        .draw();
    if (!clicked) return;
    if (!armed) {
        self.delete_armed_at = ctx.now;
        return;
    }
    self.runDelete(session);
}
