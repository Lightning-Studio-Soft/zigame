//! The inspect drawer's Import settings card (docs/ASSETS.md): the selected
//! model's or picture's sidecar drawn as rows under its component cards, the
//! sprite sheet's Auto-detect, and every change committed through the import op.
//! Methods of `InspectDrawer`, re-declared there.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const import_card = @import("import_card.zig");
const import_settings = @import("../assets/import_settings.zig");
const picture = @import("../image/picture.zig");
const theme_dvui = @import("theme_dvui.zig");
const api = @import("../ops/api.zig");
const Session = @import("../ops/ops.zig").Session;
const Entity = api.Entity;
const log = @import("../util/log.zig").scoped(.inspect);

const inspect_drawer = @import("inspect_drawer.zig");
const drawer_fields = @import("drawer_fields.zig");
const drawer_widgets = @import("drawer_widgets.zig");
const row_height = inspect_drawer.row_height;
const control_height = inspect_drawer.control_height;
const InspectDrawer = inspect_drawer.InspectDrawer;
const value_margin = drawer_fields.value_margin;
const writeNumberText = drawer_fields.writeNumberText;
const fieldTooltip = drawer_widgets.fieldTooltip;
const taggedValueWrap = drawer_widgets.taggedValueWrap;
const valueWrap = drawer_widgets.valueWrap;
const fieldDropdown = drawer_widgets.fieldDropdown;

/// **Where the Import settings card's field keys start.** A drawer key is
/// `component index * 256 + field index` (`drawComponent`), and the sidecar's
/// rows are not components at all — so they take a range no component can
/// reach, and `numberField`'s one editing buffer keeps working for both.
const sidecar_key_base: usize = 1_000_000;
/// The Auto-detect button's key, past every field's.
const sidecar_detect_key: usize = sidecar_key_base + 64;
/// Largest picture the Auto-detect button will decode. A 4096 x 4096 PNG is
/// about 10 MB; past this the button says so rather than spending a second in
/// a click handler.
const max_texture_probe_bytes: usize = 32 * 1024 * 1024;

// ─── The Import settings card (docs/ASSETS.md) ──────────────────────────

/// **How the file this entity shows is read.** One card, under the
/// components, when the entity carries an asset-bearing component: a
/// `MeshRenderer` with a model, a `Material` or `Sprite` with a picture, an
/// `AudioSource` with a clip.
///
/// Everything it edits lives in `assets/<file>.import.json`, which is
/// **sparse**: only what differs from a default is written, and setting the
/// last difference back deletes the file (`assets/import_settings.zig`).
/// So a card that is left alone leaves the project byte-identical.
///
/// Every committed field takes the same three steps as any other field
/// edit: write, reload, note. The note goes through `noteEditKeyed`, so it
/// becomes one `edit:` checkpoint with the same coalescing a retyped number
/// gets, captioned "Set crate.png filter to nearest".
pub fn drawImportSettings(self: *InspectDrawer, session: *Session, entity: Entity, column: f32) void {
    const asset = import_card.assetOf(&session.world, entity) orelse return;
    const fields = import_card.fieldsFor(asset.kind);
    if (fields.len == 0) return;
    const theme = ds.tokens.current;

    // Read the sidecar every frame: it is a small file, it is cached by the
    // OS, and reading it is what keeps the card honest when the agent or a
    // text editor changes it under the panel.
    const settings = import_settings.read(session.allocator, &session.project, asset.path);

    var card = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.surface_2 },
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.paddingXY(theme.space_sm, theme.space_sm),
    });
    defer card.deinit();
    // The panel's first card, and its last one on an entity with no
    // components at all (`PanelMeasure`).
    self.noteCard(card.data().rectScale().r);

    {
        var head = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
            .expand = .horizontal,
            .min_size_content = .{ .w = 0, .h = row_height },
        });
        defer head.deinit();
        dvui.labelNoFmt(@src(), "Import settings", .{}, .{
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = theme_dvui.onGlass(.primary) },
            .gravity_y = 0.5,
        });
        ds.spacer(@src());
        // The FILE, not the entity: the card edits a file, and two entities
        // showing the same picture edit the same one.
        dvui.labelNoFmt(@src(), asset.name(), .{ .ellipsize = true }, .{
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = theme_dvui.onGlass(.muted) },
            .gravity_y = 0.5,
        });
    }

    var rows = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .expand = .horizontal });
    defer rows.deinit();
    for (fields, 0..) |field, index| {
        self.drawSidecarField(session, asset, settings, field, sidecar_key_base + index, column);
    }
    if (asset.kind == .texture) self.drawSheetDetect(session, asset, settings, column);
}

/// One row of the card: the label column every other row shares, then the
/// widget the key's type asks for.
pub fn drawSidecarField(
    self: *InspectDrawer,
    session: *Session,
    asset: import_card.Asset,
    settings: import_settings.Settings,
    field: import_card.Field,
    key: usize,
    column: f32,
) void {
    const theme = ds.tokens.current;
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
        .id_extra = key,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = row_height },
    });
    defer row.deinit();

    var label_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = key,
        .min_size_content = .{ .w = column, .h = row_height },
        .max_size_content = .{ .w = column, .h = dvui.max_float_safe },
        .gravity_y = 0.5,
    });
    const label_rect = label_box.data().rectScale().r;
    // Every key is live: the loader, the physics and the mixer act on all
    // of them (docs/ASSETS.md → "Import settings"), so every row is drawn
    // like every other property.
    dvui.labelNoFmt(@src(), field.label(), .{}, .{
        .id_extra = key,
        .font = ds.font(theme.font_size_md),
        .color_text = .{ .color = theme_dvui.onGlass(.muted) },
        .gravity_y = 0.5,
    });
    label_box.deinit();
    fieldTooltip(@src(), key, label_rect, field.tooltip());

    var next = settings;
    var changed = false;
    var value_buffer: [32]u8 = @splat(0);
    var value_text: []const u8 = "";

    switch (field) {
        .color_space => {
            var choice: usize = @backingInt(settings.color_space);
            if (self.sidecarDropdown(key, &choice, &.{ "auto", "srgb", "linear" })) {
                next.color_space = @fromBackingInt(@intCast(choice));
                changed = true;
                value_text = @tagName(next.color_space);
            }
        },
        .filter => {
            var choice: usize = @backingInt(settings.filter);
            if (self.sidecarDropdown(key, &choice, &.{ "linear", "nearest" })) {
                next.filter = @fromBackingInt(@intCast(choice));
                changed = true;
                value_text = @tagName(next.filter);
            }
        },
        .up_axis => {
            var choice: usize = @backingInt(settings.up_axis);
            if (self.sidecarDropdown(key, &choice, &.{ "y", "z" })) {
                next.up_axis = @fromBackingInt(@intCast(choice));
                changed = true;
                value_text = @tagName(next.up_axis);
            }
        },
        .mipmaps, .compress, .merge, .detail_levels, .normalize => {
            var value = switch (field) {
                .mipmaps => settings.mipmaps,
                .compress => settings.compress,
                .merge => settings.merge,
                .detail_levels => settings.detail_levels,
                else => settings.normalize,
            };
            var wrap = taggedValueWrap(@src(), key, field);
            const toggled = ds.checkbox(@src(), &value).size(.sm).idExtra(key).draw();
            wrap.deinit();
            if (toggled) {
                switch (field) {
                    .mipmaps => next.mipmaps = value,
                    .compress => next.compress = value,
                    .merge => next.merge = value,
                    .detail_levels => next.detail_levels = value,
                    else => next.normalize = value,
                }
                changed = true;
                value_text = if (value) "on" else "off";
            }
        },
        .sprite_columns, .sprite_rows => {
            const grid = import_card.gridOf(settings);
            const stored: f32 = @floatFromInt(if (field == .sprite_columns) grid.columns else grid.rows);
            if (self.numberField(key, stored, .{ .low = 0, .high = 256 })) |typed| {
                const whole: u32 = @intFromFloat(@max(0, @round(typed)));
                const columns = if (field == .sprite_columns) whole else grid.columns;
                const rows_count = if (field == .sprite_rows) whole else grid.rows;
                next.sprite_sheet = import_card.sheetFor(columns, rows_count);
                changed = true;
                value_text = std.fmt.bufPrint(&value_buffer, "{d}", .{whole}) catch "";
            }
        },
        .scale, .loop_start, .loop_end => {
            const stored = switch (field) {
                .scale => settings.scale,
                .loop_start => settings.loop_start,
                else => settings.loop_end,
            };
            if (self.numberField(key, stored, .{ .low = 0 })) |typed| {
                switch (field) {
                    .scale => next.scale = typed,
                    .loop_start => next.loop_start = typed,
                    else => next.loop_end = typed,
                }
                changed = true;
                value_text = writeNumberText(&value_buffer, typed);
            }
        },
    }
    if (changed) self.commitSidecar(session, asset, next, field, value_text);
}

/// A dropdown in the same cell the property grid's enums get: the widget's
/// own height is the FONT's and cannot be put on the pixel grid, so the
/// cell around it stops the fraction there (see `drawEnum`).
pub fn sidecarDropdown(self: *InspectDrawer, key: usize, choice: *usize, entries: []const []const u8) bool {
    _ = self;
    const theme = ds.tokens.current;
    var cell = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .id_extra = key,
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = control_height },
        .max_size_content = .{ .w = dvui.max_float_safe, .h = control_height },
        .margin = .{ .x = layout.snap(value_margin), .w = layout.snap(value_margin) },
        .gravity_y = 0.5,
    });
    _ = theme;
    const changed = fieldDropdown(@src(), key, choice, entries, "", true);
    cell.deinit();
    return changed;
}

/// **Auto-detect**, under the two sheet lanes: run the same gutter
/// detection the importer runs (`import_settings.detectGrid`) and write
/// what it finds. A picture that is not a sheet says so rather than
/// guessing — a wrong grid is worse than none, because every frame then
/// draws a slice of two cells.
pub fn drawSheetDetect(
    self: *InspectDrawer,
    session: *Session,
    asset: import_card.Asset,
    settings: import_settings.Settings,
    column: f32,
) void {
    const theme = ds.tokens.current;
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_2xs }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = row_height },
    });
    defer row.deinit();
    var spacer_box = dvui.box(@src(), .{ .dir = .horizontal }, .{
        .min_size_content = .{ .w = column, .h = row_height },
        .max_size_content = .{ .w = column, .h = dvui.max_float_safe },
        .gravity_y = 0.5,
    });
    spacer_box.deinit();
    var wrap = valueWrap(@src(), sidecar_detect_key, .horizontal);
    defer wrap.deinit();
    if (!ds.button(@src(), "Auto-detect the grid")
        .variant(.ghost)
        .size(.sm)
        .expand(.horizontal)
        .gravityX(0)
        .draw()) return;

    const bytes = session.project.readFile(session.allocator, asset.path, max_texture_probe_bytes) catch {
        self.noteEdit("{s} could not be read", .{asset.name()});
        return;
    };
    defer session.allocator.free(bytes);
    var image = picture.decode(session.allocator, bytes) catch |err| {
        self.noteEdit("{s}: {s}", .{ asset.name(), picture.explain(bytes, err) });
        return;
    };
    defer image.deinit(session.allocator);

    var next = settings;
    var value_buffer: [32]u8 = undefined;
    if (import_settings.detectGrid(&image)) |grid| {
        next.sprite_sheet = .{ .grid = grid };
        // A mip of a sheet blends neighbouring cells into each other, which
        // is the one artefact nobody ever wants — the importer turns them
        // off when it detects a sheet, and so does this.
        next.mipmaps = false;
        const text = std.fmt.bufPrint(&value_buffer, "{d}x{d}", .{ grid.columns, grid.rows }) catch "a grid";
        self.commitSidecar(session, asset, next, .sprite_columns, text);
        return;
    }
    self.noteEdit("{s} has no grid to detect", .{asset.name()});
}

/// Write the sidecar, drop what the engine derived from the file, and note
/// the edit — the three steps every sidecar change takes.
///
/// The write is `import_settings.write`, which encodes **only what differs**
/// and DELETES the file when nothing does, so a person who puts a value
/// back leaves no trace behind.
pub fn commitSidecar(
    self: *InspectDrawer,
    session: *Session,
    asset: import_card.Asset,
    settings: import_settings.Settings,
    field: import_card.Field,
    value: []const u8,
) void {
    import_settings.write(session.allocator, &session.project, asset.path, settings) catch |err| {
        log.err("import settings for {s}: {s}", .{ asset.path, @errorName(err) });
        self.noteEdit("{s}'s import settings could not be written", .{asset.name()});
        return;
    };
    // The renderer's cached texture or mesh was built with the OLD settings,
    // so it has to be dropped or the picture does not change until the next
    // hot reload (`Session.onAssetChanged` is the same door the file
    // watcher uses).
    session.onAssetChanged(asset.path, .modified);
    var caption_buffer: [import_card.max_caption_len]u8 = undefined;
    const caption = import_card.captionFor(&caption_buffer, asset.path, field, value);
    self.noteEditKeyed(caption, import_card.editKey(asset.path, field));
}
