//! **The materials and pictures of an FBX or an OBJ** (docs/ASSETS.md →
//! "FBX and OBJ"), as what the engine's glTF reader takes: a base colour and
//! its texture, how metallic and how rough, what it glows with, cut out or
//! not. Every other map is named in the import's one line about what was left
//! out, since the engine reads those from a `Material`.
const std = @import("std");
const glb_writer = @import("glb_writer.zig");
const fbx = @import("fbx.zig");
const textures = @import("fbx_textures.zig");

const c = fbx.c;
const Builder = fbx.Builder;
const Allocator = std.mem.Allocator;
const Error = fbx.Error;

/// A material as a mesh needs to know it.
pub const Look = struct {
    /// Index into `Store.list`.
    index: u32,
    /// The UV set its base colour is mapped by ("" for the first).
    uv_set: []const u8,
    /// Moved, turned or tiled UVs, baked into the vertices; null for none.
    uv: ?c.ufbx_matrix,
    textured: bool,
};

pub const Store = struct {
    list: std.ArrayList(glb_writer.Material) = .empty,
    images: std.ArrayList(glb_writer.Image) = .empty,
    /// By ufbx `typed_id`.
    looks: []?Look = &.{},
    /// By the picture's own path in the file: many materials share one.
    pictures: std.StringHashMapUnmanaged(?u32) = .empty,
    /// What each image was read as, by its index.
    read: std.ArrayList(textures.Picture) = .empty,

    pub fn init(self: *Store, builder: *Builder) error{OutOfMemory}!void {
        self.looks = try builder.arena.alloc(?Look, builder.scene.unnamed_0.unnamed_0.materials.count);
        @memset(self.looks, null);
    }

    pub fn get(self: *Store, builder: *Builder, material: *c.ufbx_material) Error!Look {
        const id = material.unnamed_0.unnamed_0.typed_id;
        if (id < self.looks.len) {
            if (self.looks[id]) |known| return known;
        }
        const look = try self.build(builder, material);
        if (id < self.looks.len) self.looks[id] = look;
        return look;
    }

    fn build(self: *Store, builder: *Builder, material: *c.ufbx_material) Error!Look {
        const pbr = &material.pbr.unnamed_0.unnamed_0;
        const old = &material.fbx.unnamed_0.unnamed_0;
        var out = glb_writer.Material{ .name = fbx.textOf(material.unnamed_0.unnamed_0.name) };

        const painted = fileTexture(&pbr.base_color) orelse fileTexture(&old.diffuse_color);
        const image = if (painted) |texture| try self.pictureOf(builder, texture) else null;
        var base: [3]f32 = .{ 1, 1, 1 };
        // Where there is a texture, the colour beside it is what the exporter
        // had no use for: Maya leaves a grey that would darken the picture.
        if (painted == null and pbr.base_color.has_value) {
            const factor = if (pbr.base_factor.has_value) pbr.base_factor.unnamed_0.value_real else 1;
            for (&base, pbr.base_color.unnamed_0.value_vec3.unnamed_0.v) |*lane, value| lane.* = std.math.clamp(fbx.finite(value * factor), 0, 1);
        }

        const opacity = opacityOf(pbr);
        const cut = fileTexture(&pbr.opacity) orelse fileTexture(&old.transparency_color) orelse fileTexture(&old.transparency_factor);
        out.base_color = .{ base[0], base[1], base[2], opacity };
        if (opacity < 0.995) out.alpha = .blend;
        if (image) |index| {
            out.base_color_image = index;
            // Leaves and hair: the same picture says where there is nothing.
            if (cut != null and samePicture(cut.?, painted.?) and try textures.hasAlpha(builder.arena, self.read.items[index])) {
                out.alpha = .cutout;
                out.base_color[3] = 1;
            }
        }
        out.metallic = metallicOf(pbr);
        out.roughness = roughnessOf(material);
        if (fileTexture(&pbr.emission_color) == null and pbr.emission_color.has_value) {
            const factor = if (pbr.emission_factor.has_value) pbr.emission_factor.unnamed_0.value_real else 1;
            for (&out.emissive, pbr.emission_color.unnamed_0.value_vec3.unnamed_0.v) |*lane, value| lane.* = @max(0, fbx.finite(value * factor));
        }
        out.double_sided = material.features.unnamed_0.unnamed_0.double_sided.enabled;

        const others = [_]struct { what: []const u8, map: *const c.ufbx_material_map }{
            .{ .what = "normal", .map = &pbr.normal_map },
            .{ .what = "bump", .map = &old.bump },
            .{ .what = "roughness", .map = &pbr.roughness },
            .{ .what = "glossiness", .map = &pbr.glossiness },
            .{ .what = "metallic", .map = &pbr.metalness },
            .{ .what = "occlusion", .map = &pbr.ambient_occlusion },
            .{ .what = "emissive", .map = &pbr.emission_color },
            .{ .what = "opacity", .map = &pbr.opacity },
            .{ .what = "specular", .map = &old.specular_color },
            .{ .what = "height", .map = &pbr.displacement_map },
        };
        for (others) |other| {
            const texture = fileTexture(other.map) orelse continue;
            if (painted) |base_texture| {
                if (samePicture(texture, base_texture)) continue;
            }
            const line = try std.fmt.allocPrint(builder.arena, "{s} {s}", .{ other.what, fbx.baseName(pathOf(texture)) });
            for (builder.left.maps.items) |known| {
                const same_file = std.mem.endsWith(u8, known, line[other.what.len..]) and known.len - (line.len - other.what.len) <= 10;
                if (same_file) break;
            } else try builder.left.maps.append(builder.arena, line);
        }

        const index: u32 = @intCast(self.list.items.len);
        try self.list.append(builder.arena, out);
        return .{
            .index = index,
            .uv_set = if (painted) |texture| fbx.textOf(texture.uv_set) else "",
            .uv = if (painted) |texture| (if (texture.has_uv_transform) texture.uv_to_texture else null) else null,
            .textured = image != null,
        };
    }

    // ─── Pictures ───────────────────────────────────────────────────────

    /// The picture `texture` names, in `images`; null (and a warning that
    /// names it, once) when it isn't there or can't be read.
    fn pictureOf(self: *Store, builder: *Builder, texture: *c.ufbx_texture) Error!?u32 {
        const arena = builder.arena;
        const path = pathOf(texture);
        const entry = try self.pictures.getOrPut(arena, path);
        if (entry.found_existing) return entry.value_ptr.*;
        entry.value_ptr.* = null;

        const name = if (baseOf(path)) |base| base else "a texture with no name";
        var refused: ?[]const u8 = null;
        const found: ?Found = search: {
            if (texture.content.size > 0) {
                const held = @as([*]const u8, @ptrCast(texture.content.data.?))[0..texture.content.size];
                switch (try textures.prepare(arena, name, held)) {
                    .picture => |picture| break :search .{ .path = name, .picture = picture },
                    .refused => |why| refused = why,
                }
            }
            break :search try findPicture(builder, texture, &refused);
        };
        const taken = found orelse {
            if (refused) |why| {
                try builder.warn("texture {s}: {s}. Its material has no texture", .{ name, why });
            } else if (builder.request.files == null) {
                try builder.warn("texture {s} isn't in the file, which came alone: import the ZIP or the folder it belongs to", .{name});
            } else {
                try builder.warn("texture {s} wasn't found, so its material has none: put it beside the model, or import the whole folder or ZIP", .{name});
            }
            return null;
        };

        const image: glb_writer.Image = .{
            .name = std.fs.path.stem(name),
            .source = source: {
                if (builder.request.files) |files| {
                    if (files.shareFn) |share| {
                        // A picture that needed no rewriting keeps its name, whatever its case.
                        const wanted = if (namedAsRead(taken)) taken.path else try std.fmt.allocPrint(arena, "{s}{s}", .{ withoutExtension(taken.path), taken.picture.extension });
                        const kept = share(files.ctx, arena, wanted, taken.picture.bytes) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => null,
                        };
                        if (kept) |at| break :source .{ .beside = at };
                    }
                }
                break :source .{ .embedded = .{ .mime = taken.picture.mime, .bytes = taken.picture.bytes } };
            },
        };
        const index: u32 = @intCast(self.images.items.len);
        try self.images.append(arena, image);
        try self.read.append(arena, taken.picture);
        entry.value_ptr.* = index;
        return index;
    }
};

const Found = struct { path: []const u8, picture: textures.Picture };

/// Whether a picture's extension says what it is.
fn namedAsRead(found: Found) bool {
    const extension = std.fs.path.extension(found.path);
    if (std.ascii.eqlIgnoreCase(extension, found.picture.extension)) return true;
    return std.ascii.eqlIgnoreCase(extension, ".jpeg") and std.mem.eql(u8, found.picture.extension, ".jpg");
}

/// The folders beside a model its textures are usually in. `{stem}.fbm` is
/// where Autodesk's tools unpack a file's own.
const usual_folders = [_][]const u8{ "", "textures/", "Textures/", "texture/", "Texture/", "images/", "maps/", "materials/" };
/// What a kit ships in place of the `.psd` or `.tga` its artist worked in.
const usual_extensions = [_][]const u8{ ".png", ".jpg", ".jpeg", ".tga", ".bmp" };

fn findPicture(builder: *Builder, texture: *c.ufbx_texture, refused: *?[]const u8) Error!?Found {
    const arena = builder.arena;
    // As it was written, when that is inside the model's folder.
    for ([_][]const u8{ fbx.textOf(texture.relative_filename), fbx.textOf(texture.filename) }) |written| {
        const inside = try builder.insidePath(written) orelse continue;
        if (try take(builder, inside, refused)) |found| return found;
    }
    const base = baseOf(pathOf(texture)) orelse return null;
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(arena, base);
    for (usual_extensions) |extension| {
        if (std.ascii.endsWithIgnoreCase(base, extension)) continue;
        try names.append(arena, try std.fmt.allocPrint(arena, "{s}{s}", .{ withoutExtension(base), extension }));
    }
    for (names.items) |name| {
        for (usual_folders) |folder| {
            if (try take(builder, try std.fmt.allocPrint(arena, "{s}{s}", .{ folder, name }), refused)) |found| return found;
        }
        if (try take(builder, try std.fmt.allocPrint(arena, "{s}.fbm/{s}", .{ builder.stem, name }), refused)) |found| return found;
    }
    const files = builder.request.files orelse return null;
    const search = files.searchFn orelse return null;
    for (names.items) |name| {
        const bytes = (search(files.ctx, arena, name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        }) orelse continue;
        switch (try textures.prepare(arena, name, bytes)) {
            .picture => |picture| return .{ .path = name, .picture = picture },
            .refused => |why| refused.* = why,
        }
    }
    return null;
}

fn take(builder: *Builder, path: []const u8, refused: *?[]const u8) Error!?Found {
    const bytes = try builder.readBeside(path) orelse return null;
    switch (try textures.prepare(builder.arena, path, bytes)) {
        .picture => |picture| return .{ .path = path, .picture = picture },
        .refused => |why| {
            refused.* = why;
            return null;
        },
    }
}

/// The file texture a map is drawn from: itself, or the first one a layered
/// or shader texture is made of.
fn fileTexture(map: *const c.ufbx_material_map) ?*c.ufbx_texture {
    if (!map.texture_enabled) return null;
    const texture: *c.ufbx_texture = @as(?*c.ufbx_texture, map.texture) orelse return null;
    if (texture.type == c.UFBX_TEXTURE_FILE) return texture;
    if (texture.file_textures.count > 0) return texture.file_textures.data[0];
    return null;
}

fn pathOf(texture: *const c.ufbx_texture) []const u8 {
    for ([_]c.ufbx_string{ texture.relative_filename, texture.filename, texture.absolute_filename, texture.unnamed_0.unnamed_0.name }) |candidate| {
        if (candidate.length > 0) return fbx.textOf(candidate);
    }
    return "";
}

fn samePicture(left: *const c.ufbx_texture, right: *const c.ufbx_texture) bool {
    return left == right or std.mem.eql(u8, pathOf(left), pathOf(right));
}

/// The file's own name, or null for one no file could have.
fn baseOf(path: []const u8) ?[]const u8 {
    const base = fbx.baseName(path);
    if (base.len == 0 or base.len > 200) return null;
    for (base) |byte| {
        if (byte < 0x20 or byte == 0x7f or byte == ':') return null;
    }
    return base;
}

fn withoutExtension(path: []const u8) []const u8 {
    return path[0 .. path.len - std.fs.path.extension(path).len];
}

// ─── Numbers ────────────────────────────────────────────────────────────────

const PbrMaps = @TypeOf(@as(c.ufbx_material_pbr_maps, undefined).unnamed_0.unnamed_0);

/// 1 is solid. A file that says wholly invisible means something else by it:
/// exporters disagree on which way round FBX's transparency runs.
fn opacityOf(pbr: *const PbrMaps) f32 {
    if (!pbr.opacity.has_value or fileTexture(&pbr.opacity) != null) return 1;
    const value = pbr.opacity.unnamed_0.value_real;
    if (!std.math.isFinite(value) or value <= 0.001) return 1;
    return @floatCast(std.math.clamp(value, 0, 1));
}

/// A map drives what its number doesn't: without the map, not a metal.
fn metallicOf(pbr: *const PbrMaps) f32 {
    if (!pbr.metalness.has_value or fileTexture(&pbr.metalness) != null) return 0;
    return std.math.clamp(fbx.finite(pbr.metalness.unnamed_0.value_real), 0, 1);
}

/// What a surface nobody described is taken to be.
const plain_roughness: f32 = 0.8;

fn roughnessOf(material: *const c.ufbx_material) f32 {
    const pbr = &material.pbr.unnamed_0.unnamed_0;
    const old = &material.fbx.unnamed_0.unnamed_0;
    if (fileTexture(&pbr.roughness) != null or fileTexture(&pbr.glossiness) != null) return plain_roughness;
    // The old shading models have a highlight, not a roughness: one of little
    // strength is a rough surface however tight it is.
    const old_model = switch (material.shader_type) {
        c.UFBX_SHADER_FBX_LAMBERT, c.UFBX_SHADER_FBX_PHONG, c.UFBX_SHADER_UNKNOWN => true,
        c.UFBX_SHADER_WAVEFRONT_MTL => c.ufbx_find_prop_len(&material.unnamed_0.unnamed_0.props, "Pr", 2) == null,
        else => false,
    };
    if (old_model) {
        if (!old.specular_exponent.has_value or !old.specular_color.has_value) return plain_roughness;
        const exponent = fbx.finite(old.specular_exponent.unnamed_0.value_real);
        const factor = if (old.specular_factor.has_value) fbx.finite(old.specular_factor.unnamed_0.value_real) else 1;
        const color = fbx.vec3(old.specular_color.unnamed_0.value_vec3);
        const strength = std.math.clamp(@max(color[0], @max(color[1], color[2])) * factor, 0, 1);
        if (exponent <= 0) return plain_roughness;
        const tight = @sqrt(2 / (exponent + 2));
        return std.math.clamp(1 - (1 - tight) * strength, 0.05, 1);
    }
    if (material.features.unnamed_0.unnamed_0.roughness_as_glossiness.enabled and pbr.glossiness.has_value) {
        return std.math.clamp(1 - fbx.finite(pbr.glossiness.unnamed_0.value_real), 0, 1);
    }
    if (!pbr.roughness.has_value) return plain_roughness;
    return std.math.clamp(fbx.finite(pbr.roughness.unnamed_0.value_real), 0, 1);
}
