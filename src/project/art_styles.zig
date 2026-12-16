//! **Art styles** — the look of a whole game, picked by name (docs/RENDERING.md
//! → "Art styles").
//!
//! A style is DATA, never a renderer of its own: a set of values the engine
//! already draws — `Material.model` and its toon bands, an `Outline`'s width and
//! ink, the camera's `PostProcess` stages, a `Sprite`'s filter — plus hints for
//! what the renderer cannot choose (the sky, the palette, the UI theme, which
//! assets fit). Applying one writes those values into the world, where the
//! drawer, the scene file, `check` and a diff all see them; nothing is a mode
//! the renderer remembers.
//!
//! **What a style owns.** Each component has a fixed list of fields every style
//! writes (`surface_fields`, `ink_fields`, `post_fields`); every other field is
//! left exactly as it was. Because every style writes the WHOLE list, applying
//! style A, then B, then A again leaves the world as A alone left it — the
//! replacement is clean by construction, and `art_styles_tests.zig` holds it
//! for every pair.
//!
//! **What gets what** (`surfaceRoute`, `takesInk`):
//!
//! - every `MeshRenderer` takes the style's surface, except an unlit one and
//!   one with a custom WGSL shader — those are the person's own look and
//!   are counted as `kept`. A mesh with a `Material` has the owned fields
//!   written into it; one with none gets a `Material` with `keep_base` on, so
//!   its own metal, roughness and glow (a preset's, each glTF primitive's)
//!   stay exactly as they were and only the lighting model changes. A mesh
//!   that wears a material FILE has the file restyled instead (one file,
//!   every wearer — the op writes it), so the file's maps are never shadowed
//!   by an inline component;
//! - the style's outline goes on every such mesh that stands in the world as a
//!   thing: not the `plane` primitive (the ground), not a mesh that casts no
//!   shadow (the templates' floors and backdrops), not a translucent one (the
//!   hull ignores alpha and would ring the glass);
//! - every camera takes the style's `PostProcess` (made when it has none);
//! - every `Sprite` and `Tilemap` takes the style's filter: `nearest` for pixel
//!   art, `auto` (the texture's sidecar decides) for every other style.
//!
//! **What a style removes.** Only what a style would have written: a `Material`
//! that is left equal to the one a style adds (`Material{ .keep_base = true }`)
//! once the style's fields are written — never the person's own, even a bare
//! `Material{}` (which is not a no-op on a preset: it overrides the metal), an
//! `Outline` that is exactly some style's ink (on a style without one, or on a
//! mesh that no longer takes one), and — for `none` — a camera `PostProcess`
//! left equal to `PostProcess{}`. An outline the person drew themselves (any
//! other width or colour) stays.
//!
//! Pure: no I/O. The op (`ops/art_style_ops.zig`) adds the material files, the
//! project setting, the rendering fallback and the checkpoint.
const std = @import("std");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const Allocator = std.mem.Allocator;
const Vec = math.Vec;
const Material = components.MaterialComponent;
const Outline = components.Outline;
const PostProcess = components.PostProcess;
const SpriteFilter = components.SpriteFilter;

/// The looks a person can pick by name, in the order the sheet shows them.
pub const Style = enum(u8) {
    /// Physically based: the models' own materials, ambient occlusion, a
    /// restrained bloom and vignette.
    realistic = 0,
    /// Flat-coloured low poly: soft stepped light, coloured shadows, no
    /// highlights, no lines.
    low_poly = 1,
    /// Toon with outlines: two crisp bands, a cool shadow tint, an inked hull.
    toon = 2,
    /// Cel anime: one hard terminator, lavender shadows, a rim light, a small
    /// specular dot, thin plum lines and a soft glow.
    anime = 3,
    /// Comic book: hard two-tone shading, thick black ink, halftone dots,
    /// crease lines and punchy colour.
    comic = 4,
    /// Pixel art: the 3D picture drawn in big pixels with a small palette and
    /// ordered dither; sprites sampled crisp.
    pixel = 5,
    /// Painterly: soft bands under a brushed (Kuwahara) filter, a warm grade.
    painterly = 6,
    /// Retro CRT: low resolution, few colours and dither on a curved, scanlined
    /// screen with fringing and glow.
    retro = 7,

    /// The style called `name`, or null.
    pub fn fromName(name: []const u8) ?Style {
        return std.meta.stringToEnum(Style, name);
    }
};

/// What a request picks: a style, or `none` — back to the engine's defaults.
pub const Choice = union(enum) {
    none,
    style: Style,

    /// `none` or a style's name; null for anything else.
    pub fn parse(text: []const u8) ?Choice {
        if (std.mem.eql(u8, text, none_name)) return .none;
        const style = Style.fromName(text) orelse return null;
        return .{ .style = style };
    }

    /// The name a request and the project setting use.
    pub fn name(self: Choice) []const u8 {
        return switch (self) {
            .none => none_name,
            .style => |style| @tagName(style),
        };
    }
};

/// The name that clears the style.
pub const none_name = "none";

/// Every name a request accepts, for an error message or a schema enum.
pub const choice_names = blk: {
    var names: [@typeInfo(Style).@"enum".field_names.len + 1][]const u8 = undefined;
    for (@typeInfo(Style).@"enum".field_names, 0..) |field_name, index| names[index] = field_name;
    names[names.len - 1] = none_name;
    break :blk names;
};

/// The same list as one string: `realistic, low_poly, …, none`.
pub const choice_list = blk: {
    var text: []const u8 = "";
    for (choice_names, 0..) |choice_name, index| text = text ++ (if (index == 0) "" else ", ") ++ choice_name;
    break :blk text;
};

/// What a style cannot write itself but a game in it wants: the agent's (and
/// the person's) guide to keeping to it. Words, never values the op applies.
pub const Hints = struct {
    /// The sky, the sun and the fog that suit it (`set_environment`).
    environment: []const u8,
    /// The colours: how many, how saturated.
    palette: []const u8,
    /// The game UI's theme preset that matches it (`set_theme`).
    ui_theme: []const u8,
    /// Where to find assets that fit, and how to make them in Blender.
    assets: []const u8,
};

/// One style's values. Only the fields a style owns are read from `surface`
/// and `post` (`surface_fields`, `post_fields`); the rest stay at their
/// defaults and are never copied.
pub const Look = struct {
    /// Null for `none`.
    style: ?Style,
    /// The swatch's caption.
    label: []const u8,
    /// One sentence a person reads under the swatch.
    summary: []const u8,
    /// The `Material` values every styled surface takes.
    surface: Material,
    /// The outline every outlined mesh takes; null draws none.
    ink: ?Outline,
    /// The `PostProcess` values every camera takes.
    post: PostProcess,
    /// Every `Sprite`'s and `Tilemap`'s filter.
    sprite_filter: SpriteFilter,
    hints: Hints,
};

/// The `Material` fields a style owns: the lighting model and its toon dials.
/// The PBR values (metal, roughness, emission), the maps and the alpha stay the
/// asset's.
pub const surface_fields = [_][]const u8{
    "model",     "toon_bands", "toon_thresholds", "toon_softness",      "shadow_tint",
    "rim_width", "rim_color",  "specular_size",   "specular_sharpness",
};

/// The `Outline` fields a style owns (`vertex_alpha_width` is the artist's).
pub const ink_fields = [_][]const u8{ "enabled", "width", "color" };

/// The `PostProcess` fields a style owns: the grade and the stylized stages.
/// Exposure, depth of field, motion blur, TAA, the screen-space reflections,
/// the LUT, god rays, speed lines and impact frames are the scene's (its
/// light, its camera, its moments).
pub const post_fields = [_][]const u8{
    "enabled",    "tonemap",   "bloom",         "bloom_threshold",      "vignette",
    "saturation", "contrast",  "color_tint",    "chromatic_aberration", "film_grain",
    "fxaa",       "ssao",      "edges",         "edge_color",           "edge_thickness",
    "pixelate",   "posterize", "dither",        "halftone",             "halftone_size",
    "painterly",  "crt",       "crt_curvature",
};

const plain_surface = Material{};
/// What a style adds to a mesh that had no `Material`, before its surface is
/// written: the mesh's own metal, roughness and glow kept (`keep_base`).
const added_surface = Material{ .keep_base = true };
const plain_post = PostProcess{};

/// A toon `Material` with the owned dials given and every other field at its
/// default.
fn toon(bands: u8, thresholds: Vec, softness: Vec, shadow_tint: Vec, rim_width: f32, rim_color: Vec, specular_size: f32, specular_sharpness: f32) Material {
    return .{
        .model = .toon,
        .toon_bands = bands,
        .toon_thresholds = thresholds,
        .toon_softness = softness,
        .shadow_tint = shadow_tint,
        .rim_width = rim_width,
        .rim_color = rim_color,
        .specular_size = specular_size,
        .specular_sharpness = specular_sharpness,
    };
}

fn splat4(value: f32) Vec {
    return .{ value, value, value, value };
}

/// Every style, in `Style`'s order (`look` indexes it).
pub const looks = [_]Look{
    .{
        .style = .realistic,
        .label = "Realistic",
        .summary = "Physically based: the models' own materials, soft contact shadows, a restrained glow.",
        .surface = plain_surface,
        .ink = null,
        .post = .{ .bloom = 0.12, .vignette = 0.18, .contrast = 1.05, .ssao = 0.6, .fxaa = true },
        .sprite_filter = .auto,
        .hints = .{
            .environment = "An HDRI sky (Poly Haven) with the sun turned to match it (hdri_rotation), linear fog for depth, shadow_quality high; ssao_radius sized to the scene; ssr 1 where a floor, water or metal is glossy.",
            .palette = "The materials' own colours; keep saturation natural and let the sky set the mood.",
            .ui_theme = "clean",
            .assets = "Textured PBR models: Poly Haven, Quaternius and KayKit's textured sets. In Blender keep the Principled BSDF with real roughness and normal maps; export glTF with its textures.",
        },
    },
    .{
        .style = .low_poly,
        .label = "Low poly",
        .summary = "Flat-coloured facets under soft stepped light with coloured shadows; no highlights, no lines.",
        .surface = toon(3, .{ 0.45, 0.62, 0.8, 0.96 }, splat4(0.03), .{ 0.62, 0.6, 0.8, 1 }, 0, .{ 1, 1, 1, 1 }, 0, 0.8),
        .ink = null,
        .post = .{ .bloom = 0.1, .vignette = 0.12, .saturation = 1.12, .contrast = 1.04, .ssao = 0.5, .fxaa = true },
        .sprite_filter = .auto,
        .hints = .{
            .environment = "A bright gradient sky (the noon or sunset preset) and soft fog; one warm sun.",
            .palette = "4-6 flat, saturated colours per scene; no textures beyond a colour map.",
            .ui_theme = "rounded",
            .assets = "Kenney, Quaternius and KayKit flat-colour kits (one colormap texture each). In Blender: flat shading, one colour per material or a palette texture, no roughness maps.",
        },
    },
    .{
        .style = .toon,
        .label = "Toon",
        .summary = "Two crisp bands, cool shadows, a light rim, glints on glossy things and an inked outline on every thing.",
        .surface = toon(2, .{ 0.5, 0.78, 0.88, 0.96 }, splat4(0.02), .{ 0.55, 0.5, 0.75, 1 }, 0.12, .{ 1, 0.97, 0.92, 1 }, 0.08, 0.95),
        .ink = .{ .width = 6, .color = .{ 0.03, 0.02, 0.05, 1 } },
        .post = .{ .bloom = 0.1, .saturation = 1.1, .contrast = 1.05, .fxaa = true },
        .sprite_filter = .auto,
        .hints = .{
            .environment = "The noon preset or a stylised gradient sky; a strong sun for clear bands; light fog.",
            .palette = "5-6 bright colours with one accent; dark ink lines frame them.",
            .ui_theme = "rounded",
            .assets = "Flat-colour kits with clear silhouettes (Kenney, Quaternius). In Blender: flat base colours, no textures - the bands shade it; roughness 0.8+ everywhere but eyes, gems and glass (0.3 or less: only they glint); the materials stage's COLOR_0 alpha thins the line (Outline.vertex_alpha_width).",
        },
    },
    .{
        .style = .anime,
        .label = "Cel anime",
        .summary = "One hard terminator, lavender shadows, a rim light, a highlight on glossy things, thin lines, a soft glow.",
        .surface = toon(1, .{ 0.52, 0.72, 0.88, 0.96 }, splat4(0.008), .{ 0.66, 0.56, 0.86, 1 }, 0.14, .{ 1, 0.93, 0.88, 1 }, 0.06, 0.9),
        .ink = .{ .width = 3.5, .color = .{ 0.12, 0.05, 0.1, 1 } },
        .post = .{ .bloom = 0.15, .bloom_threshold = 0.9, .saturation = 1.15, .fxaa = true },
        .sprite_filter = .auto,
        .hints = .{
            .environment = "A saturated gradient sky (sunset glow or a clear blue noon); a strong key light; little fog.",
            .palette = "Clean pastel bases with saturated accents; shadows tinted, never grey.",
            .ui_theme = "rounded",
            .assets = "Anime-shaped characters (VRoid exports glTF) with flat base colours; FaceShading with an SDF map on faces. In Blender: flat colour IDs, COLOR_0 alpha to thin lines at fingers and hair, roughness 0.3 or less only where a highlight belongs (eyes, hair sheen, gems).",
        },
    },
    .{
        .style = .comic,
        .label = "Comic",
        .summary = "Hard two-tone shading, hard glints, thick black ink, halftone dots and crease lines in punchy colour.",
        .surface = toon(1, .{ 0.5, 0.72, 0.88, 0.96 }, splat4(0.01), .{ 0.35, 0.33, 0.45, 1 }, 0, .{ 1, 1, 1, 1 }, 0.08, 1),
        .ink = .{ .width = 7, .color = .{ 0, 0, 0, 1 } },
        .post = .{ .saturation = 1.3, .contrast = 1.15, .fxaa = true, .edges = 1, .edge_thickness = 1.5, .halftone = 0.55, .halftone_size = 6 },
        .sprite_filter = .auto,
        .hints = .{
            .environment = "A flat bright sky and a single hard sun for strong shadow shapes; no fog.",
            .palette = "Primary colours (red, yellow, blue) plus black and paper white.",
            .ui_theme = "clean",
            .assets = "Bold, simple shapes with flat colours (Kenney, Quaternius); thick silhouettes read best. In Blender: flat colours, no gradients - the halftone prints the shading.",
        },
    },
    .{
        .style = .pixel,
        .label = "Pixel art",
        .summary = "The 3D world drawn in big pixels with a small palette and ordered dither; sprites stay crisp.",
        .surface = toon(2, .{ 0.5, 0.78, 0.88, 0.96 }, splat4(0), .{ 0.45, 0.42, 0.62, 1 }, 0, .{ 1, 1, 1, 1 }, 0, 0.8),
        .ink = null,
        .post = .{ .saturation = 1.25, .contrast = 1.12, .pixelate = 6, .posterize = 10, .dither = 0.35 },
        .sprite_filter = .nearest,
        .hints = .{
            .environment = "A flat gradient sky and a hard sun; short fog or none - detail is lost to the pixels anyway.",
            .palette = "A small fixed palette (8-16 colours, e.g. PICO-8 or a Lospec palette).",
            .ui_theme = "pixel",
            .assets = "Pixel sprite sheets (Kenney's pixel packs, CC0 itch.io sets) and small low-poly models with tiny textures. In Blender: textures of 32-64 px, flat colours, no fine detail.",
        },
    },
    .{
        .style = .painterly,
        .label = "Painterly",
        .summary = "Soft bands under a brushed filter and a warm grade: a picture that looks painted.",
        .surface = toon(3, .{ 0.45, 0.65, 0.84, 0.96 }, splat4(0.09), .{ 0.62, 0.55, 0.72, 1 }, 0.1, .{ 1, 0.92, 0.8, 1 }, 0, 0.8),
        .ink = null,
        .post = .{ .bloom = 0.18, .vignette = 0.25, .saturation = 1.08, .contrast = 0.96, .color_tint = .{ 1.03, 1, 0.94, 1 }, .painterly = 6 },
        .sprite_filter = .auto,
        .hints = .{
            .environment = "A warm sunset or a soft HDRI sky; gentle fog to blend the distance like a wash.",
            .palette = "Warm, harmonious colours; large shapes; no pure black.",
            .ui_theme = "rounded",
            .assets = "Hand-painted textures (or flat colours the filter brushes). In Blender: paint base colour textures with soft gradients; keep geometry simple.",
        },
    },
    .{
        .style = .retro,
        .label = "Retro CRT",
        .summary = "Low resolution, few colours and dither on a curved, scanlined screen with fringing and glow.",
        .surface = plain_surface,
        .ink = null,
        .post = .{ .bloom = 0.25, .vignette = 0.35, .saturation = 1.15, .chromatic_aberration = 0.3, .film_grain = 0.08, .pixelate = 3, .posterize = 16, .dither = 0.5, .crt = 0.55, .crt_curvature = 0.3 },
        .sprite_filter = .nearest,
        .hints = .{
            .environment = "Night, neon or a dark gradient sky: dark backgrounds make the scanlines and the glow read.",
            .palette = "Saturated neons over dark blues and purples, or an arcade palette.",
            .ui_theme = "pixel",
            .assets = "Arcade- and PS1-era low poly with small textures. In Blender: low triangle counts and 64-128 px textures.",
        },
    },
};

/// `none`: every owned field at its default, no outline, the sidecar's filter.
pub const none_look = Look{
    .style = null,
    .label = "None",
    .summary = "The engine's defaults: physically based materials and no post-processing.",
    .surface = plain_surface,
    .ink = null,
    .post = plain_post,
    .sprite_filter = .auto,
    .hints = .{ .environment = "", .palette = "", .ui_theme = "", .assets = "" },
};

comptime {
    for (looks, 0..) |entry, index| {
        if (@backingInt(entry.style.?) != index) @compileError("art_styles.looks is in Style's order");
    }
}

/// The values behind a choice.
pub fn look(choice: Choice) *const Look {
    return switch (choice) {
        .none => &none_look,
        .style => |style| &looks[@backingInt(style)],
    };
}

/// Whether two values of `T` agree on the `names` fields.
fn fieldsEqual(comptime T: type, left: *const T, right: *const T, comptime names: []const []const u8) bool {
    inline for (names) |field_name| {
        if (!std.meta.eql(@field(left.*, field_name), @field(right.*, field_name))) return false;
    }
    return true;
}

/// Copy the `names` fields from `source` into `target`; true when one changed.
fn copyFields(comptime T: type, target: *T, source: *const T, comptime names: []const []const u8) bool {
    var changed = false;
    inline for (names) |field_name| {
        if (!std.meta.eql(@field(target.*, field_name), @field(source.*, field_name))) {
            @field(target.*, field_name) = @field(source.*, field_name);
            changed = true;
        }
    }
    return changed;
}

/// Whether two components say the same thing: every field equal, a string
/// compared up to its length (the bytes past it are not part of the value).
pub fn sameValue(comptime T: type, left: *const T, right: *const T) bool {
    const names = @typeInfo(T).@"struct".field_names;
    inline for (names) |field_name| {
        const Field = @FieldType(T, field_name);
        const len_name = field_name ++ "_len";
        if (comptime std.mem.endsWith(u8, field_name, "_len") and @hasField(T, field_name[0 .. field_name.len - 4])) {
            // Compared with its buffer below.
        } else if (comptime @hasField(T, len_name) and @typeInfo(Field) == .array) {
            const left_len = @field(left.*, len_name);
            if (left_len != @field(right.*, len_name)) return false;
            if (!std.mem.eql(u8, @field(left.*, field_name)[0..left_len], @field(right.*, field_name)[0..left_len])) return false;
        } else if (!std.meta.eql(@field(left.*, field_name), @field(right.*, field_name))) {
            return false;
        }
    }
    return true;
}

/// Write `chosen`'s surface into `material`; true when a value changed.
pub fn styleMaterial(material: *Material, chosen: *const Look) bool {
    return copyFields(Material, material, &chosen.surface, &surface_fields);
}

/// Write `chosen`'s grade and stages into `post`; true when a value changed.
pub fn stylePost(post: *PostProcess, chosen: *const Look) bool {
    return copyFields(PostProcess, post, &chosen.post, &post_fields);
}

/// Whether `outline` is exactly what some style (or none) draws: an outline a
/// style put there, which a style may take away again.
pub fn isStyleInk(outline: *const Outline) bool {
    for (looks) |entry| {
        const ink = entry.ink orelse continue;
        if (sameValue(Outline, outline, &ink)) return true;
    }
    return false;
}

/// Whether the style's surface differs from `Material{}` at all — a style
/// whose surface is the default never ADDS a `Material`.
pub fn hasSurface(chosen: *const Look) bool {
    return !fieldsEqual(Material, &chosen.surface, &plain_surface, &surface_fields);
}

/// The `Material` a style adds to a mesh that has none: its surface over the
/// mesh's own metal, roughness and glow (`keep_base`).
pub fn addedSurface(chosen: *const Look) Material {
    var material = added_surface;
    _ = styleMaterial(&material, chosen);
    return material;
}

/// A material file's `Material`, read by the caller (the op reads the
/// project's files; a pure test passes none).
pub const FileLookup = struct {
    context: *anyopaque,
    get: *const fn (context: *anyopaque, path: []const u8) ?Material,

    fn material(self: FileLookup, path: []const u8) ?Material {
        return self.get(self.context, path);
    }
};

/// How an entity's surface is styled, or why it is not.
pub const SurfaceRoute = enum {
    /// No `MeshRenderer`: nothing to style.
    none,
    /// Its own `Material` (made when the style has a surface).
    inline_material,
    /// The material file its `MeshRenderer` names: the file is restyled.
    file,
    /// Unlit, or a custom shader: the person's own look, left alone.
    kept,
};

/// Where `entity`'s surface is styled (see the file comment).
pub fn surfaceRoute(world: *const World, entity: Entity, files: ?FileLookup) SurfaceRoute {
    const renderer = world.getComponent(entity, components.MeshRenderer) orelse return .none;
    if (world.getComponent(entity, Material)) |material| {
        return if (material.unlit or material.shader_len > 0) .kept else .inline_material;
    }
    const name = renderer.getMaterial();
    if (isMaterialFileName(name)) {
        if (files) |lookup| {
            if (lookup.material(name)) |material| {
                if (material.unlit or material.shader_len > 0) return .kept;
            }
        }
        return .file;
    }
    return .inline_material;
}

/// A `MeshRenderer.material` naming a material file: a `.json` under
/// `assets/` (the rule `assets/material_file.zig` keeps, restated here so
/// this file stays free of the asset layer).
pub fn isMaterialFileName(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "assets/") and std.ascii.endsWithIgnoreCase(name, ".json");
}

/// Whether `entity` takes the style's outline: a styled surface on a mesh
/// that is a thing in the world (see the file comment).
pub fn takesInk(world: *const World, entity: Entity, files: ?FileLookup) bool {
    const renderer = world.getComponent(entity, components.MeshRenderer) orelse return false;
    const route = surfaceRoute(world, entity, files);
    if (route == .none or route == .kept) return false;
    const mesh = renderer.getMesh();
    if (mesh.len == 0 or std.mem.eql(u8, mesh, "plane")) return false;
    if (!renderer.cast_shadows) return false;
    const material: ?Material = if (world.getComponent(entity, Material)) |inline_material|
        inline_material.*
    else if (files) |lookup|
        (if (isMaterialFileName(renderer.getMaterial())) lookup.material(renderer.getMaterial()) else null)
    else
        null;
    if (material) |surface| {
        if (surface.isTranslucent()) return false;
    }
    return true;
}

/// What `applyToWorld` changed. `files` lists the material files whose
/// wearers take the surface (each once); the caller restyles them.
pub const Report = struct {
    surfaces_set: u32 = 0,
    surfaces_added: u32 = 0,
    surfaces_removed: u32 = 0,
    outlines_set: u32 = 0,
    outlines_added: u32 = 0,
    outlines_removed: u32 = 0,
    cameras_set: u32 = 0,
    cameras_added: u32 = 0,
    cameras_removed: u32 = 0,
    sprites_set: u32 = 0,
    /// Unlit and custom-shader surfaces left as they are.
    kept: u32 = 0,
    files: std.ArrayList([]u8) = .empty,

    /// Free the material file list.
    pub fn deinit(self: *Report, allocator: Allocator) void {
        for (self.files.items) |path| allocator.free(path);
        self.files.deinit(allocator);
    }

    /// Whether the world changed at all (the files are the caller's to count).
    pub fn changedWorld(self: *const Report) bool {
        return self.surfaces_set + self.surfaces_added + self.surfaces_removed +
            self.outlines_set + self.outlines_added + self.outlines_removed +
            self.cameras_set + self.cameras_added + self.cameras_removed + self.sprites_set > 0;
    }

    /// Add `other`'s counts and material files to this report (another
    /// world styled the same way: a level on disk, a prefab file).
    pub fn merge(self: *Report, allocator: Allocator, other: *const Report) Allocator.Error!void {
        inline for (.{ "surfaces_set", "surfaces_added", "surfaces_removed", "outlines_set", "outlines_added", "outlines_removed", "cameras_set", "cameras_added", "cameras_removed", "sprites_set", "kept" }) |name| {
            @field(self, name) += @field(other, name);
        }
        for (other.files.items) |path| try self.noteFile(allocator, path);
    }

    fn noteFile(self: *Report, allocator: Allocator, path: []const u8) Allocator.Error!void {
        for (self.files.items) |known| {
            if (std.mem.eql(u8, known, path)) return;
        }
        const owned = try allocator.dupe(u8, path);
        errdefer allocator.free(owned);
        try self.files.append(allocator, owned);
    }
};

/// The entities that carry `T`, copied: a store may reorder as components
/// come and go.
fn holders(allocator: Allocator, world: *const World, comptime T: type) Allocator.Error![]Entity {
    return allocator.dupe(Entity, world.entitiesWith(T));
}

/// **Apply `choice` to every entity in `world`**: surfaces, outlines, every
/// camera's post-processing and every sprite's filter (see the file comment
/// for the rules). Material files are only listed in `report.files`.
pub fn applyToWorld(allocator: Allocator, world: *World, choice: Choice, files: ?FileLookup, report: *Report) !void {
    const chosen = look(choice);

    const meshes = try holders(allocator, world, components.MeshRenderer);
    defer allocator.free(meshes);
    for (meshes) |entity| try styleEntity(allocator, world, entity, chosen, files, report);

    const cameras = try holders(allocator, world, components.CameraComponent);
    defer allocator.free(cameras);
    for (cameras) |entity| {
        if (world.getComponentMut(entity, PostProcess)) |post| {
            if (stylePost(post, chosen)) report.cameras_set += 1;
            if (choice == .none and sameValue(PostProcess, post, &plain_post)) {
                world.removeComponent(entity, PostProcess);
                report.cameras_removed += 1;
            }
        } else if (choice != .none) {
            var post = PostProcess{};
            _ = stylePost(&post, chosen);
            try world.setComponent(entity, PostProcess, post);
            report.cameras_added += 1;
        }
    }

    const sprites = try holders(allocator, world, components.Sprite);
    defer allocator.free(sprites);
    for (sprites) |entity| {
        const sprite = world.getComponentMut(entity, components.Sprite).?;
        if (sprite.filter != chosen.sprite_filter) {
            sprite.filter = chosen.sprite_filter;
            report.sprites_set += 1;
        }
    }
    const tilemaps = try holders(allocator, world, components.Tilemap);
    defer allocator.free(tilemaps);
    for (tilemaps) |entity| {
        const tilemap = world.getComponentMut(entity, components.Tilemap).?;
        const wanted: components.TilemapFilter = switch (chosen.sprite_filter) {
            .auto => .auto,
            .linear => .linear,
            .nearest => .nearest,
        };
        if (tilemap.filter != wanted) {
            tilemap.filter = wanted;
            report.sprites_set += 1;
        }
    }
}

/// **One entity, as a new one is made in a styled project**: its surface
/// and outline (never a camera's post — the project fallback covers a new
/// camera). What `spawn` and the importer call.
pub fn styleEntity(allocator: Allocator, world: *World, entity: Entity, chosen: *const Look, files: ?FileLookup, report: *Report) !void {
    switch (surfaceRoute(world, entity, files)) {
        .none => return,
        .kept => report.kept += 1,
        .file => try report.noteFile(allocator, world.getComponent(entity, components.MeshRenderer).?.getMaterial()),
        .inline_material => {
            if (world.getComponentMut(entity, Material)) |material| {
                if (styleMaterial(material, chosen)) report.surfaces_set += 1;
                if (sameValue(Material, material, &added_surface)) {
                    world.removeComponent(entity, Material);
                    report.surfaces_removed += 1;
                }
            } else if (hasSurface(chosen)) {
                try world.setComponent(entity, Material, addedSurface(chosen));
                report.surfaces_added += 1;
            }
        },
    }

    const wants_ink = chosen.ink != null and takesInk(world, entity, files);
    if (world.getComponentMut(entity, Outline)) |outline| {
        if (wants_ink) {
            if (copyFields(Outline, outline, &chosen.ink.?, &ink_fields)) report.outlines_set += 1;
        } else if (isStyleInk(outline)) {
            world.removeComponent(entity, Outline);
            report.outlines_removed += 1;
        }
    } else if (wants_ink) {
        try world.setComponent(entity, Outline, chosen.ink.?);
        report.outlines_added += 1;
    }
}

/// **A new entity in a styled project** (`spawn`, a model the importer
/// stands in the scene): its surface and its outline, added or written but
/// never taken away — what the caller named is put back over it by the
/// caller. Answers the material file it wears when that file needs the
/// style too.
pub fn styleNewEntity(world: *World, entity: Entity, chosen: *const Look, files: ?FileLookup) !?[]const u8 {
    var file: ?[]const u8 = null;
    switch (surfaceRoute(world, entity, files)) {
        .none => return null,
        .kept => {},
        .file => file = world.getComponent(entity, components.MeshRenderer).?.getMaterial(),
        .inline_material => {
            if (world.getComponentMut(entity, Material)) |material| {
                _ = styleMaterial(material, chosen);
            } else if (hasSurface(chosen)) {
                try world.setComponent(entity, Material, addedSurface(chosen));
            }
        },
    }
    if (chosen.ink) |ink| {
        if (takesInk(world, entity, files)) {
            if (world.getComponentMut(entity, Outline)) |outline| {
                _ = copyFields(Outline, outline, &ink, &ink_fields);
            } else {
                try world.setComponent(entity, Outline, ink);
            }
        }
    }
    return file;
}

/// **The swatch scene** every style's thumbnail (the editor's `/style` sheet)
/// and its render test is drawn from: a floor, a hero sphere, a crate, a tall
/// blue slab and a green cone under a noon sun, seen from a camera at three
/// quarters. Plain primitives and presets, so the swatch shows the STYLE and
/// nothing a project brought. The caller owns the world.
pub fn swatchWorld(allocator: Allocator) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const camera = try world.createNamedEntity("Camera");
    try world.setComponent(camera, Transform, Transform.ident.withRotation(math.vec3_right, math.toRadians(-16)).translate(math.vec3(0, 2.1, 6.2)));
    try world.setComponent(camera, components.CameraComponent, .{ .fov = 50, .near = 0.1, .far = 200 });
    const sun = try world.createNamedEntity("Sun");
    try world.setComponent(sun, Transform, .{ .rotation = @import("../environment/presets.zig").rotationToward(math.normalize3(math.vec3(-0.55, -0.7, -0.45))) });
    try world.setComponent(sun, components.LightComponent, .{ .kind = .directional, .intensity = 2.5, .cast_shadows = true });
    const environment = try world.createNamedEntity("Environment");
    try world.setComponent(environment, components.Environment, .{});
    _ = try @import("../environment/presets.zig").apply(&world, .noon);
    try swatchMesh(&world, "Ground", "cube", "ground", Transform.ident.withScaleVec(math.vec3(12, 0.2, 12)).translate(math.vec3(0, -0.1, 0)), false);
    try swatchMesh(&world, "Hero", "sphere", "orange", Transform.ident.withScale(1.2).translate(math.vec3(-0.2, 0.6, 1.2)), true);
    try swatchMesh(&world, "Crate", "cube", "#b07a45", Transform.ident.withRotation(math.vec3_up, math.toRadians(30)).translate(math.vec3(-1.9, 0.5, 0.2)), true);
    try swatchMesh(&world, "Slab", "cube", "blue", Transform.ident.withScaleVec(math.vec3(0.9, 2.2, 0.9)).translate(math.vec3(1.7, 1.1, -0.4)), true);
    try swatchMesh(&world, "Tree", "cone", "green", Transform.ident.withScaleVec(math.vec3(0.9, 1.6, 0.9)).translate(math.vec3(-0.6, 0.8, -1.6)), true);
    return world;
}

fn swatchMesh(world: *World, name: []const u8, mesh: []const u8, material: []const u8, transform: Transform, casts: bool) !void {
    const entity = try world.createNamedEntity(name);
    try world.setComponent(entity, Transform, transform);
    var renderer = components.MeshRenderer{ .cast_shadows = casts };
    renderer.setMesh(mesh);
    renderer.setMaterial(material);
    try world.setComponent(entity, components.MeshRenderer, renderer);
}

// ─── The description `get_art_style` answers ────────────────────────────────

const Stringify = std.json.Stringify;

/// **Every style as JSON**: the one the project wears (`wearing`, null for
/// none), then each style's name, label, summary, the values it writes that
/// differ from the defaults, and its hints; then which fields a style owns.
/// What `get_art_style` answers and the sheet's captions read. Caller frees.
pub fn describe(allocator: Allocator, wearing: ?Style) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var jws: Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    writeDescription(&jws, wearing) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeDescription(jws: *Stringify, wearing: ?Style) Stringify.Error!void {
    try jws.beginObject();
    try jws.objectField("style");
    if (wearing) |style| try jws.write(@tagName(style)) else try jws.write(null);
    try jws.objectField("styles");
    try jws.beginArray();
    for (&looks) |*entry| try writeLook(jws, entry);
    try jws.endArray();
    try jws.objectField("owned");
    try jws.beginObject();
    try jws.objectField("Material");
    try jws.write(surface_fields);
    try jws.objectField("Outline");
    try jws.write(ink_fields);
    try jws.objectField("PostProcess");
    try jws.write(post_fields);
    try jws.objectField("Sprite");
    try jws.write(&[_][]const u8{"filter"});
    try jws.objectField("Tilemap");
    try jws.write(&[_][]const u8{"filter"});
    try jws.endObject();
    try jws.endObject();
}

/// One style: its name, words, the values it writes that differ from the
/// defaults, and its hints.
fn writeLook(jws: *Stringify, entry: *const Look) Stringify.Error!void {
    try jws.beginObject();
    try jws.objectField("name");
    try jws.write(if (entry.style) |style| @tagName(style) else none_name);
    try jws.objectField("label");
    try jws.write(entry.label);
    try jws.objectField("summary");
    try jws.write(entry.summary);
    try jws.objectField("material");
    try writeChanged(jws, Material, &entry.surface, &plain_surface, &surface_fields);
    try jws.objectField("outline");
    if (entry.ink) |ink| {
        try jws.beginObject();
        try jws.objectField("width");
        try writeNumber(jws, ink.width);
        try jws.objectField("color");
        try writeColor(jws, ink.color);
        try jws.endObject();
    } else try jws.write(null);
    try jws.objectField("post_process");
    try writeChanged(jws, PostProcess, &entry.post, &plain_post, &post_fields);
    try jws.objectField("sprite_filter");
    try jws.write(@tagName(entry.sprite_filter));
    try jws.objectField("hints");
    try jws.write(entry.hints);
    try jws.endObject();
}

/// The `names` fields of `value` that differ from `plain`, as an object.
fn writeChanged(jws: *Stringify, comptime T: type, value: *const T, plain: *const T, comptime names: []const []const u8) Stringify.Error!void {
    try jws.beginObject();
    inline for (names) |name| {
        const field = @field(value.*, name);
        if (!std.meta.eql(field, @field(plain.*, name))) {
            try jws.objectField(name);
            try writeValue(jws, field);
        }
    }
    try jws.endObject();
}

/// One owned value as JSON: a number at its shortest, a colour as three
/// channels, an enum by name — the shape scene files and `project.json`
/// take it in.
pub fn writeValue(jws: *Stringify, value: anytype) Stringify.Error!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .float => try writeNumber(jws, value),
        .vector => try writeColor(jws, value),
        .@"enum" => try jws.write(@tagName(value)),
        else => try jws.write(value),
    }
}

fn writeNumber(jws: *Stringify, value: f32) Stringify.Error!void {
    try jws.beginWriteRaw();
    try jws.writer.print("{d}", .{if (std.math.isFinite(value)) value else 0});
    jws.endWriteRaw();
}

fn writeColor(jws: *Stringify, color: Vec) Stringify.Error!void {
    const lanes: [4]f32 = color;
    try jws.beginArray();
    for (lanes[0..3]) |lane| try writeNumber(jws, lane);
    try jws.endArray();
}

// ─── project.json: `art_style` ───────────────────────────────────────────────

/// The `project.json` key the chosen style lives under: `{"style": "toon"}`.
/// Absent (or `none`) is no style. The importer and `spawn` read it so a model
/// brought in later wears the style too.
pub const manifest_key = "art_style";

/// The style `project.json` names, or null for none, no key, or a name this
/// engine does not know (which `check` reports — `validateManifest`).
pub fn fromManifestJson(allocator: Allocator, bytes: []const u8) ?Style {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return null;
    defer parsed.deinit();
    const choice = choiceOf(parsed.value) orelse return null;
    return switch (choice) {
        .none => null,
        .style => |style| style,
    };
}

/// The style a parsed manifest's `art_style` names (`Manifest.art_style`),
/// or null for none, no key, or a name this engine does not draw.
pub fn fromManifestValue(entry: ?std.json.Value) ?Style {
    const value = entry orelse return null;
    const choice = choiceOfEntry(value) orelse return null;
    return switch (choice) {
        .none => null,
        .style => |style| style,
    };
}

/// The `art_style` entry of a parsed manifest, as a choice; null when absent
/// or unreadable.
fn choiceOf(document: std.json.Value) ?Choice {
    if (document != .object) return null;
    return choiceOfEntry(document.object.get(manifest_key) orelse return null);
}

fn choiceOfEntry(entry: std.json.Value) ?Choice {
    if (entry != .object) return null;
    const style = entry.object.get("style") orelse return null;
    if (style != .string) return null;
    return Choice.parse(style.string);
}

/// What `check` says about `project.json`'s `art_style`: null when it is
/// absent or well-formed, else the sentence.
pub fn manifestProblem(allocator: Allocator, bytes: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const entry = parsed.value.object.get(manifest_key) orelse return null;
    if (entry != .object) return "\"art_style\" is an object: {\"style\": \"toon\"}";
    const style = entry.object.get("style") orelse return "\"art_style\" names no style: {\"style\": \"toon\"}";
    if (style != .string or Choice.parse(style.string) == null) return "\"art_style\".style is not a style this engine draws (" ++ choice_list ++ ")";
    return null;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("art_styles_tests.zig");
}
