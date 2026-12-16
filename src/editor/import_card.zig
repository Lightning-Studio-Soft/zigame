//! **Which asset an entity shows, and which import settings it has** — the
//! pure half of the drawer's "Import settings" card (docs/ASSETS.md → "Import
//! settings").
//!
//! The card exists because a sidecar is per FILE and the inspector is per
//! ENTITY: a person who dropped `crate.png` and wants it crisp has the entity
//! selected, not the file. So the drawer asks this file "what asset is this
//! entity showing", reads `assets/<file>.import.json` for it, and draws the
//! keys that kind has.
//!
//! Everything here is a lookup over components and strings — no ops, no
//! project, no dvui — so "which asset, which fields, which caption" is
//! testable without a frame.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const import_settings = @import("../assets/import_settings.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;

/// What kind of file the card is showing settings for. A sidecar's keys are
/// per kind, so this is what decides the rows.
pub const Kind = enum { texture, model, sound, font };

/// The asset one entity shows, and where it came from.
pub const Asset = struct {
    /// Project-relative path, forward slashes: `assets/textures/crate.png`.
    path: []const u8,
    kind: Kind,
    /// The component the path was read out of, for the card's subtitle
    /// ("from MeshRenderer").
    component: []const u8,

    /// The file's own name, which is what a caption says.
    pub fn name(self: Asset) []const u8 {
        return baseName(self.path);
    }
};

/// **The asset an entity shows**, or null when it shows none.
///
/// The order is the order a person would name them: the mesh a model came in
/// as, the texture on the material, the sprite's picture, the sound's clip.
/// One card, because a sidecar edit is about ONE file and a panel with three
/// "Import settings" cards on it would be a puzzle, not a panel — the most
/// specific asset the entity carries wins.
///
/// A font is deliberately absent from the components: `Label.font` is a
/// project font NAME, not a path (docs/ASSETS.md → "Fonts"), so it is resolved
/// by the caller, which has the project. `fontAsset` is that half.
pub fn assetOf(world: *const World, entity: Entity) ?Asset {
    if (world.getComponent(entity, components.MeshRenderer)) |renderer| {
        const mesh = renderer.getMesh();
        if (isAssetPath(mesh)) return .{ .path = mesh, .kind = .model, .component = "MeshRenderer" };
    }
    if (world.getComponent(entity, components.MaterialComponent)) |material| {
        const texture = material.getBaseColorTexture();
        if (isAssetPath(texture)) return .{ .path = texture, .kind = .texture, .component = "Material" };
    }
    // A `MeshRenderer.material` that names a texture rather than a material
    // file is what an imported picture becomes in a 3-D scene (the plane the
    // importer spawns), so it is an asset the card must reach.
    if (world.getComponent(entity, components.MeshRenderer)) |renderer| {
        const material = renderer.getMaterial();
        if (isAssetPath(material) and !std.mem.endsWith(u8, material, ".json")) {
            return .{ .path = material, .kind = .texture, .component = "MeshRenderer" };
        }
    }
    if (world.getComponent(entity, components.Sprite)) |sprite| {
        const texture = sprite.getTexture();
        if (isAssetPath(texture)) return .{ .path = texture, .kind = .texture, .component = "Sprite" };
    }
    if (world.getComponent(entity, components.AudioSource)) |source| {
        const clip = source.getClip();
        if (isAssetPath(clip)) return .{ .path = clip, .kind = .sound, .component = "AudioSource" };
    }
    return null;
}

/// The font file a `Label` names, given the project's font table. Separate
/// from `assetOf` because a font is named, not pathed: the caller looks the
/// name up and hands the path back here so the card can be built the same way.
pub fn fontAsset(path: []const u8) ?Asset {
    if (!isAssetPath(path)) return null;
    return .{ .path = path, .kind = .font, .component = "Label" };
}

/// A component field that names a file under `assets/`, rather than a built-in
/// mesh (`cube`), a colour, or nothing at all.
fn isAssetPath(value: []const u8) bool {
    if (value.len == 0) return false;
    return std.mem.startsWith(u8, value, "assets/");
}

/// One editable key of a sidecar. The card draws these in order; the union is
/// what makes "which widget" a table rather than a switch in a draw call.
pub const Field = enum {
    color_space,
    filter,
    mipmaps,
    compress,
    sprite_columns,
    sprite_rows,
    scale,
    up_axis,
    merge,
    detail_levels,
    loop_start,
    loop_end,
    normalize,

    /// The label the row is drawn with.
    pub fn label(self: Field) []const u8 {
        return switch (self) {
            .color_space => "Colour Space",
            .filter => "Filter",
            .mipmaps => "Mipmaps",
            .compress => "Compress",
            .sprite_columns => "Sheet Columns",
            .sprite_rows => "Sheet Rows",
            .scale => "Scale",
            .up_axis => "Up Axis",
            .merge => "Merge Meshes",
            .detail_levels => "Detail Levels",
            .loop_start => "Loop Start",
            .loop_end => "Loop End",
            .normalize => "Normalise",
        };
    }

    /// What the tooltip says — the same sentences docs/ASSETS.md uses, because
    /// a person reading the panel should not have to read the doc.
    pub fn tooltip(self: Field) []const u8 {
        return switch (self) {
            .color_space => "auto lets the slot decide: colour maps sRGB, data maps linear.",
            .filter => "How every material use of this file is sampled. nearest keeps pixel art crisp.",
            .mipmaps => "Build the mip chain on load. Off for pixel art and sheets, where a mip is bleed.",
            .compress => "A quarter of the graphics memory where a material wears the picture, unless it would look worse. Off keeps every texel.",
            .sprite_columns => "Cells across. 0 with 0 rows means the whole image is one picture.",
            .sprite_rows => "Cells down.",
            .scale => "Uniform scale on load: the picture, the bounds a drop stands on and a mesh collider all follow it.",
            .up_axis => "z for a Z-up file (Blender, CAD): turned a quarter about X so it stands up.",
            .merge => "Bake every node into one mesh: one draw call. A #Node selector then names nothing.",
            .detail_levels => "Fewer triangles as the camera moves away, never so few that a pixel shows it. Off draws all of them at any distance.",
            .loop_start => "Seconds a looping clip restarts from once it reaches the loop end.",
            .loop_end => "Seconds a looping clip jumps back at; 0 is the end of the file.",
            .normalize => "Bring the clip's peak to full scale: one gain, worked out when it first loads.",
        };
    }
};

/// Rows for a texture, in the order the card draws them.
pub const texture_fields = [_]Field{ .color_space, .filter, .mipmaps, .compress, .sprite_columns, .sprite_rows };
pub const model_fields = [_]Field{ .scale, .up_axis, .merge, .detail_levels, .compress };
pub const sound_fields = [_]Field{ .loop_start, .loop_end, .normalize };

/// The keys a kind has. A font has none — the format defines nothing for one —
/// so the card is not drawn at all for a `Label`.
pub fn fieldsFor(kind: Kind) []const Field {
    return switch (kind) {
        .texture => &texture_fields,
        .model => &model_fields,
        .sound => &sound_fields,
        .font => &.{},
    };
}

/// The grid the card shows for a texture: an explicit one, `auto` (which the
/// card shows as 0×0 with the button armed), or none.
pub fn gridOf(settings: import_settings.Settings) import_settings.SpriteSheet.Grid {
    return switch (settings.sprite_sheet) {
        .grid => |grid| grid,
        .none, .auto => .{ .columns = 0, .rows = 0 },
    };
}

/// The sheet a grid describes: 0 on either axis is "not a sheet", which is how
/// a person clears one by typing 0.
pub fn sheetFor(columns: u32, rows: u32) import_settings.SpriteSheet {
    if (columns == 0 or rows == 0) return .none;
    return .{ .grid = .{ .columns = columns, .rows = rows } };
}

/// Longest caption `captionFor` writes.
pub const max_caption_len: usize = 96;

/// **The checkpoint caption for one sidecar edit**: `Set crate.png filter to
/// nearest`. The same shape every other direct edit uses (docs/HISTORY.md →
/// "Subject prefixes"), with the FILE named rather than the entity, because
/// the file is what changed.
pub fn captionFor(buffer: []u8, asset: []const u8, field: Field, value: []const u8) []const u8 {
    std.debug.assert(buffer.len >= max_caption_len);
    const name = baseName(asset);
    return std.fmt.bufPrint(buffer, "Set {s} {s} to {s}", .{ name, lowerLabel(field), value }) catch
        "Set an import setting";
}

/// The last segment of a project path. Always POSIX: an `assets/` path is
/// forward-slashed whatever the host is (docs/PROJECT_FORMAT.md), and
/// `std.fs.path.basename` on Windows would also split on a backslash that is
/// legitimately part of nothing here.
fn baseName(path: []const u8) []const u8 {
    return std.fs.path.basenamePosix(path);
}

/// The label as it reads inside a sentence ("filter", "sheet columns").
fn lowerLabel(field: Field) []const u8 {
    return switch (field) {
        .color_space => "colour space",
        .filter => "filter",
        .mipmaps => "mipmaps",
        .compress => "compression",
        .sprite_columns => "sheet columns",
        .sprite_rows => "sheet rows",
        .scale => "scale",
        .up_axis => "up axis",
        .merge => "merge",
        .detail_levels => "detail levels",
        .loop_start => "loop start",
        .loop_end => "loop end",
        .normalize => "normalise",
    };
}

/// **The tag one row's value widget carries**, for tests and for
/// `zigame ui dump`. One per key, so a scenario can aim at a row by name rather
/// than by sweeping the panel for a click that changes something.
pub fn rowTag(comptime field: Field) []const u8 {
    return "import-" ++ @tagName(field);
}

/// **One identity per (asset, field)**, so a number typed twice into the same
/// row coalesces into one checkpoint the way every other field edit does
/// (`inspect_drawer.fieldEditKey`).
/// The asset's path is hashed rather than the entity's id: two
/// entities showing the same file edit the same sidecar, and that is one edit.
pub fn editKey(asset: []const u8, field: Field) u64 {
    var hash = std.hash.Wyhash.init(0x9e3779b9);
    hash.update(asset);
    hash.update(std.mem.asBytes(&@backingInt(field)));
    return hash.final();
}

test {
    _ = @import("import_card_tests.zig");
}
