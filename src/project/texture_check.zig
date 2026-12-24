//! **`zigame check` on what pictures cost** (docs/ASSETS.md → "Pictures that
//! cost more than they show"): one that is larger than anything it is on ever
//! shows, one that is worn without its smaller sizes, one whose numbers are
//! read as colours or its colours as numbers, one no graphics card can keep
//! compressed, and one a material names that is not there.
//!
//! A picture is judged once, by everything that wears it in every scene and
//! prefab: `gather` notes who does, and how many times a metre of it shows the
//! picture (`assets/uv_density.zig`), and `report` then speaks. What it cannot
//! measure it lets be: a picture that a script, a screen or any other component
//! names, or that lies on something nobody knows the size of, is never called
//! too large.
//!
//! Every finding is a warning: the game plays with it.
const std = @import("std");
const components = @import("../components/mod.zig");
const component_registry = @import("../ecs/component_registry.zig");
const field_access = @import("../ecs/field_access.zig");
const world_mod = @import("../ecs/world.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const math = @import("../math/vec.zig");
const project_mod = @import("project.zig");
const manifest_mod = @import("manifest.zig");
const asset_path = @import("../assets/asset_path.zig");
const asset_usage = @import("../assets/usage.zig");
const gltf = @import("../assets/gltf.zig");
const import_settings = @import("../assets/import_settings.zig");
const material_file = @import("../assets/material_file.zig");
const mip_chain = @import("../assets/mip_chain.zig");
const texture_cook = @import("../assets/texture_cook.zig");
const uv_density = @import("../assets/uv_density.zig");
const picture = @import("../image/picture.zig");
const picture_head = @import("../image/picture_head.zig");
const blocking_io = @import("../util/blocking_io.zig");
const mesh_mod = @import("../scene/mesh/mesh.zig");

const Allocator = std.mem.Allocator;
const Project = project_mod.Project;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Role = texture_cook.Role;
const Material = components.MaterialComponent;

/// Texels to a metre past which there is nothing left to see: of what is half a
/// metre away a 4K screen shows 3741.
pub const most_texels = 4096;
/// What a saving in graphics memory has to come to, in bytes, to be worth a word.
pub const worth_saying = 4_000_000;
/// No picture is told to be smaller than this.
const least_side = 64;
/// Lines of one kind before the rest are counted.
pub const most_lines = 12;

/// How a material reads a picture.
const Reads = enum {
    colors,
    numbers,

    fn of(role: Role) Reads {
        return if (role == .color) .colors else .numbers;
    }
};

const Wearer = struct {
    /// `"Crate" (id 4) in scenes/main.json`.
    who: []const u8,
    /// The entity alone, and its scene or prefab.
    label: []const u8,
    rel: []const u8,
    /// `Material.normal_texture`.
    field: []const u8,
    role: Role,
};

/// A picture of the project, or of one of its models, and who wears it.
const Picture = struct {
    /// The file it is, or is in.
    file: []const u8,
    /// Whose import settings it is read by.
    settings: []const u8,
    /// Its name in the model; "" for a file of its own.
    inside: []const u8 = "",
    head: ?picture_head.Head = null,
    /// The mean of a normal map's first rows, of a model's own.
    mean: ?[3]f32 = null,
    /// Pictures to a metre where that is least, and who shows it that large.
    density: f32 = std.math.floatMax(f32),
    largest: []const u8 = "",
    /// Something shows it that nobody can measure.
    unknown: bool = false,
    /// Who wears it first as colours, and as numbers, and as a normal map.
    first: std.EnumArray(Reads, ?Wearer) = .initFill(null),
    normal: ?Wearer = null,

    fn wearer(self: *const Picture) ?Wearer {
        return self.first.get(.colors) orelse self.first.get(.numbers);
    }
};

/// What a mesh brings: how closely its first UVs pack a picture, to a metre of
/// its own, and the pictures of its file.
const Shape = struct {
    density: f32,
    own: []const Own = &.{},

    const Own = struct {
        key: []const u8,
        field: []const u8,
        role: Role,
        density: f32,
    };
};

const Kind = enum { missing, refused, no_levels, wrong_space, too_large, not_compressed };

pub const Uses = struct {
    allocator: Allocator,
    /// Every name and wearer.
    arena: std.heap.ArenaAllocator,
    pictures: std.StringArrayHashMapUnmanaged(Picture) = .empty,
    shapes: std.StringHashMapUnmanaged(Shape) = .empty,
    materials: std.StringHashMapUnmanaged(?*const Material) = .empty,
    /// The import settings that were spoken of: a model's are for all it holds.
    sidecars: std.StringHashMapUnmanaged(void) = .empty,
    said: std.EnumArray(Kind, u32) = .initFill(0),

    pub fn init(allocator: Allocator) Uses {
        return .{ .allocator = allocator, .arena = .init(allocator) };
    }

    pub fn deinit(self: *Uses) void {
        self.pictures.deinit(self.allocator);
        self.shapes.deinit(self.allocator);
        self.materials.deinit(self.allocator);
        self.sidecars.deinit(self.allocator);
        self.arena.deinit();
    }

    // ─── Who wears what ─────────────────────────────────────────────────

    /// Keep what `model`, just read from `path`, brings: once, however many
    /// entities draw it.
    pub fn keepModel(self: *Uses, project: *const Project, path: []const u8, model: *const gltf.Model) error{OutOfMemory}!void {
        const slot = try self.shapes.getOrPut(self.allocator, path);
        if (slot.found_existing) return;
        errdefer _ = self.shapes.remove(path);
        const arena = self.arena.allocator();
        slot.key_ptr.* = try arena.dupe(u8, path);
        slot.value_ptr.* = .{ .density = 0 };
        const scale = import_settings.read(self.allocator, project, path).scale;

        // The least of every picture in every role over the whole file.
        const Least = std.EnumArray(gltf.Map, f32);
        const least = try self.allocator.alloc(Least, model.images.len);
        defer self.allocator.free(least);
        const none = std.math.floatMax(f32);
        @memset(least, .initFill(none));
        var first: f32 = none;
        for (model.primitives) |*primitive| {
            const wide = if (primitive.skin != null) 1 else widest(primitive.transform);
            const own = if (wide * scale > 0) uv_density.of(primitive.mesh.vertices, primitive.mesh.indices) / (wide * scale) else 0;
            const second = if (primitive.uvs1) |uvs| uv_density.ofLayout(primitive.mesh.vertices, uvs, primitive.mesh.indices) / (wide * scale) else 0;
            first = @min(first, own);
            for (0..primitive.variants.len + 1) |variant| {
                const wear = primitive.wear(if (variant == 0) null else @intCast(variant - 1));
                const material = &model.materials[wear.material orelse continue];
                for (std.enums.values(gltf.Map)) |map| {
                    const image = material.imageOf(map) orelse continue;
                    if (image >= least.len) continue;
                    const density = least[image].getPtr(map);
                    density.* = @min(density.*, if (wear.second_uv.contains(map)) second else own);
                }
            }
        }

        var brought: std.ArrayList(Shape.Own) = .empty;
        for (least, model.images, 0..) |*densities, *image, index| {
            const bytes = image.bytes orelse continue;
            var key: ?[]const u8 = null;
            for (std.enums.values(gltf.Map)) |map| {
                if (densities.get(map) == none) continue;
                if (key == null) key = try self.ownPicture(slot.key_ptr.*, image, index, bytes);
                const role: Role = switch (map) {
                    .normal, .clearcoat_normal => .normal,
                    .occlusion => .single,
                    else => if (map.isColor()) .color else .numbers,
                };
                try brought.append(arena, .{ .key = key.?, .field = @tagName(map), .role = role, .density = densities.get(map) });
            }
        }
        slot.value_ptr.* = .{ .density = if (first == none) 0 else first, .own = brought.items };
    }

    /// The entry of a model's picture: that of its file when it has one.
    fn ownPicture(self: *Uses, model: []const u8, image: *const gltf.Image, index: usize, bytes: []const u8) error{OutOfMemory}![]const u8 {
        const arena = self.arena.allocator();
        var entry = Picture{ .file = model, .settings = model };
        var key: []const u8 = undefined;
        if (image.uri) |uri| {
            const outside = try gltf.externalPath(arena, uri);
            const folder = std.fs.path.dirnamePosix(model) orelse "";
            key = try std.fmt.allocPrint(arena, "{s}/{s}", .{ folder, outside.path });
            entry.file = key;
        } else {
            key = try std.fmt.allocPrint(arena, "{s}#{d}", .{ model, index });
            entry.inside = if (image.name.len > 0) try arena.dupe(u8, image.name) else try std.fmt.allocPrint(arena, "image {d}", .{index});
        }
        const slot = try self.pictures.getOrPut(self.allocator, key);
        if (!slot.found_existing) {
            entry.head = picture_head.of(bytes);
            entry.mean = try picture_head.meanOf(self.allocator, bytes[0..@min(bytes.len, rows_bytes)]);
            slot.value_ptr.* = entry;
        }
        return slot.key_ptr.*;
    }

    /// Note what every entity of `world`, the scene or prefab `rel`, wears.
    pub fn gather(self: *Uses, project: *const Project, registry: *const component_registry.ComponentRegistry, world: *const World, rel: []const u8) error{OutOfMemory}!void {
        for (world.entitiesWith(components.MeshRenderer)) |entity| try self.worn(project, world, entity, rel);
        for (world.entitiesWith(components.Decal)) |entity| try self.projected(world, entity, rel);
        // On ground, or on all that hangs under something: how large, nobody
        // knows.
        for (world.entitiesWith(Material)) |entity| {
            if (world.hasComponent(entity, components.MeshRenderer) or world.hasComponent(entity, components.Decal)) continue;
            try self.maps(world.getComponent(entity, Material).?, .{ .world = world, .entity = entity, .rel = rel }, 0);
        }
        for (world.entitiesWith(components.SurfaceWear)) |entity| {
            if (world.hasComponent(entity, components.MeshRenderer)) continue;
            const slot = try self.pictureAt(world.getComponent(entity, components.SurfaceWear).?.getMaskTexture()) orelse continue;
            try self.note(slot, .{ .world = world, .entity = entity, .rel = rel }, "SurfaceWear.mask_texture", .numbers, 0);
        }
        // What any other component names is shown in ways this knows nothing of.
        const measured = [_][]const u8{ components.mesh_renderer_mod.meta.name, components.decal_mod.meta.name, components.material_mod.meta.name, components.surface_wear_mod.meta.name };
        for (registry.allMetas()) |*meta| {
            const known = for (measured) |name| {
                if (std.mem.eql(u8, meta.name, name)) break true;
            } else false;
            if (known) continue;
            const store = world.getStore(meta.type_id) orelse continue;
            for (0..store.len()) |index| {
                const data = store.dataAt(index);
                try self.otherwise(project, meta.fields, data);
                try self.otherwise(project, registry.extraFields(meta, data), data);
                for (meta.rows) |*rows| for (0..field_access.rowCount(data, rows)) |row| {
                    try self.otherwise(project, rows.fields, field_access.rowPtr(data, rows, row));
                };
            }
        }
    }

    fn otherwise(self: *Uses, project: *const Project, fields: []const component_registry.FieldDescriptor, data: [*]const u8) error{OutOfMemory}!void {
        for (fields) |*field| {
            if (field.field_type != .string) continue;
            const name = field_access.readString(data, field);
            if (name.len == 0) continue;
            if (try self.pictureAt(name)) |slot| {
                slot.unknown = true;
            } else if (material_file.isMaterialFile(name)) {
                const material = try self.materialAt(project, name) orelse continue;
                try self.otherwise(project, components.material_mod.meta.fields, @ptrCast(material));
            }
        }
    }

    /// A `MeshRenderer`, with its `Material` and what lies on it.
    fn worn(self: *Uses, project: *const Project, world: *const World, entity: Entity, rel: []const u8) error{OutOfMemory}!void {
        const renderer = world.getComponent(entity, components.MeshRenderer) orelse return;
        const shape = try self.shapeOf(renderer.getMesh());
        const wide = widest(hierarchy.worldMatrix(world, entity));
        const by = By{ .world = world, .entity = entity, .rel = rel };
        for (shape.own) |*one| {
            try self.note(self.pictures.getPtr(one.key).?, by, one.field, one.role, over(one.density, wide));
        }
        const laid = over(shape.density, wide);
        const look_of = renderer.getMaterial();
        const material = world.getComponent(entity, Material) orelse if (material_file.isMaterialFile(look_of)) try self.materialAt(project, look_of) else null;
        if (try self.pictureAt(look_of)) |slot| {
            try self.note(slot, by, "MeshRenderer.material", .color, laid * if (material) |own| tileOf(own) else 1);
        }
        if (material) |own| try self.maps(own, by, if (own.mapping == .mesh) laid else 1);
        const wear = world.getComponent(entity, components.SurfaceWear) orelse return;
        if (try self.pictureAt(wear.getMaskTexture())) |slot| try self.note(slot, by, "SurfaceWear.mask_texture", .numbers, laid);
    }

    /// A `Decal`: its picture once over the box's width and height, and a lit
    /// one's maps with it.
    fn projected(self: *Uses, world: *const World, entity: Entity, rel: []const u8) error{OutOfMemory}!void {
        const decal = world.getComponent(entity, components.Decal) orelse return;
        const placed = hierarchy.worldMatrix(world, entity);
        const width = math.length3(placed[0])[0] * @abs(decal.size[0]);
        const height = math.length3(placed[2])[0] * @abs(decal.size[2]);
        const laid = over(1, @sqrt(width * height));
        const by = By{ .world = world, .entity = entity, .rel = rel };
        if (try self.pictureAt(decal.getTexture())) |slot| try self.note(slot, by, "Decal.texture", .color, laid);
        if (world.getComponent(entity, Material)) |material| if (decal.lit) try self.maps(material, by, laid);
    }

    /// The pictures of a material on a surface that shows its UVs `laid` times
    /// to a metre.
    fn maps(self: *Uses, material: *const Material, by: By, laid: f32) error{OutOfMemory}!void {
        for (components.material_mod.meta.fields) |*field| {
            if (field.field_type != .string) continue;
            const slot = try self.pictureAt(field_access.readString(@ptrCast(material), field)) orelse continue;
            const role = texture_cook.roleOf(field.name) orelse {
                slot.unknown = true;
                continue;
            };
            const closer = if (role == .detail) material.detail_scale else 1;
            const full = try std.fmt.allocPrint(self.arena.allocator(), "Material.{s}", .{field.name});
            try self.note(slot, by, full, role, laid * tileOf(material) * closer);
        }
    }

    const By = struct {
        world: *const World,
        entity: Entity,
        rel: []const u8,
    };

    fn note(self: *Uses, slot: *Picture, by: By, field: []const u8, role: Role, density: f32) error{OutOfMemory}!void {
        const first = slot.first.getPtr(.of(role));
        const largest = density > 0 and density < slot.density;
        if (!(density > 0)) slot.unknown = true;
        if (first.* != null and !largest and (role != .normal or slot.normal != null)) return;
        const arena = self.arena.allocator();
        const label = if (by.world.getName(by.entity)) |name|
            try std.fmt.allocPrint(arena, "\"{s}\" (id {d})", .{ name, by.entity })
        else
            try std.fmt.allocPrint(arena, "entity {d}", .{by.entity});
        const wearer = Wearer{ .who = try std.fmt.allocPrint(arena, "{s} in {s}", .{ label, by.rel }), .label = label, .rel = try arena.dupe(u8, by.rel), .field = field, .role = role };
        if (first.* == null) first.* = wearer;
        if (role == .normal and slot.normal == null) slot.normal = wearer;
        if (largest) {
            slot.density = density;
            slot.largest = wearer.who;
        }
    }

    /// The entry of a picture file `name` names, or null when it names none.
    fn pictureAt(self: *Uses, name: []const u8) error{OutOfMemory}!?*Picture {
        if (!picture.isPicturePath(name)) return null;
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const path = asset_path.normalize(&buffer, name) orelse return null;
        if (asset_path.escapesProject(path)) return null;
        const slot = try self.pictures.getOrPut(self.allocator, path);
        if (!slot.found_existing) {
            errdefer _ = self.pictures.swapRemove(path);
            slot.key_ptr.* = try self.arena.allocator().dupe(u8, path);
            slot.value_ptr.* = .{ .file = slot.key_ptr.*, .settings = slot.key_ptr.* };
        }
        return slot.value_ptr;
    }

    /// The material file `name`, read once. Null when it is not there or says
    /// nothing a material can (which the check of the scene names).
    fn materialAt(self: *Uses, project: *const Project, name: []const u8) error{OutOfMemory}!?*const Material {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const path = asset_path.normalize(&buffer, name) orelse return null;
        if (asset_path.escapesProject(path)) return null;
        if (self.materials.get(path)) |known| return known;
        const arena = self.arena.allocator();
        const slot = try self.materials.getOrPut(self.allocator, try arena.dupe(u8, path));
        slot.value_ptr.* = null;
        const bytes = project.readFile(self.allocator, path, material_file.max_bytes) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
        defer self.allocator.free(bytes);
        var diag = material_file.Diag{};
        const material = material_file.parse(self.allocator, bytes, &diag) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
        const kept = try arena.create(Material);
        kept.* = material;
        slot.value_ptr.* = kept;
        return kept;
    }

    /// What `MeshRenderer.mesh` names: a shape of the engine's, or a model that
    /// `keepModel` was handed. Of any other nothing is known.
    fn shapeOf(self: *Uses, mesh: []const u8) error{OutOfMemory}!Shape {
        if (components.mesh_renderer_mod.isPrimitiveMesh(mesh)) {
            const slot = try self.shapes.getOrPut(self.allocator, mesh);
            if (!slot.found_existing) {
                errdefer _ = self.shapes.remove(mesh);
                slot.key_ptr.* = try self.arena.allocator().dupe(u8, mesh);
                slot.value_ptr.* = .{ .density = try primitiveDensity(self.allocator, mesh) };
            }
            return slot.value_ptr.*;
        }
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const path = asset_path.normalize(&buffer, asset_path.parseRef(mesh).path) orelse return .{ .density = 0 };
        return self.shapes.get(path) orelse .{ .density = 0 };
    }

    // ─── What to say of it ──────────────────────────────────────────────

    /// Say what is wrong with each picture, in the order of their names, once
    /// every scene and prefab was gathered.
    pub fn report(self: *Uses, project: *const Project, collector: anytype) error{OutOfMemory}!void {
        const ByName = struct {
            names: []const []const u8,
            pub fn lessThan(ctx: @This(), one: usize, other: usize) bool {
                return std.mem.lessThan(u8, ctx.names[one], ctx.names[other]);
            }
        };
        self.pictures.sortUnstable(ByName{ .names = self.pictures.keys() });
        var elsewhere: ?Elsewhere = null;
        defer if (elsewhere) |*texts| texts.deinit(self.allocator);
        for (self.pictures.values()) |*one| {
            // Nothing that this knows wears it.
            const wearer = one.wearer() orelse continue;
            if (!try self.look(project, collector, one, wearer)) continue;
            const settings = import_settings.read(self.allocator, project, one.settings);
            try self.checkLevels(collector, one, wearer, settings);
            try self.checkSpace(project, collector, one, settings);
            const wanted = wantedSize(one, settings) orelse continue;
            if (wanted.now - wanted.then < worth_saying) continue;
            const head = one.head.?;
            const now = Megabytes{ .bytes = wanted.now };
            const then = Megabytes{ .bytes = wanted.then };
            if (wanted.kind == .not_compressed) {
                try self.say(collector, .not_compressed, one.file, "{f}{d}x{d} cannot be compressed, for that takes sides that are multiples of 4: it takes {f} instead of {f}. Save it as {d}x{d}", .{ Inside{ .one = one }, head.width, head.height, now, then, wanted.width, wanted.height });
                continue;
            }
            // A script or a screen may show it larger than any scene does.
            if (elsewhere == null) elsewhere = try .read(self.allocator, project);
            if (elsewhere.?.names(std.fs.path.stem(one.file))) continue;
            try self.say(collector, .too_large, one.file, "{f}{d}x{d} is more than is ever seen of it: {s} shows it the largest, {d:.0} of its texels to a metre, and a 4K screen shows 3741 of what is half a metre away. At {d}x{d} it looks the same and takes {f} instead of {f}", .{ Inside{ .one = one }, head.width, head.height, one.largest, texelsAMetre(one), wanted.width, wanted.height, then, now });
        }
        for (std.enums.values(Kind)) |kind| {
            const more = self.said.get(kind) -| most_lines;
            if (more == 0) continue;
            try collector.add(.warn, asset_path.assets_dir, null, "{d} more picture{s} {s}", .{ more, if (more == 1) "" else "s", switch (kind) {
                .missing => "that materials name are not there",
                .refused => "cannot be read",
                .no_levels => "are worn without their smaller sizes",
                .wrong_space => "are read or saved in the wrong color space",
                .too_large => "are larger than is ever seen of them",
                .not_compressed => "cannot be compressed: their sides are no multiples of 4",
            } });
        }
    }

    fn say(self: *Uses, collector: anytype, kind: Kind, path: []const u8, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        const count = self.said.getPtr(kind);
        count.* += 1;
        if (count.* <= most_lines) try collector.add(.warn, path, null, fmt, args);
    }

    /// Read what the file says of itself. False when there is no more to say.
    fn look(self: *Uses, project: *const Project, collector: anytype, one: *Picture, wearer: Wearer) error{OutOfMemory}!bool {
        const model = one.head != null or one.inside.len > 0;
        // The check of the scene has said it of these.
        const known = std.mem.eql(u8, wearer.field, "MeshRenderer.material") or std.mem.eql(u8, wearer.field, "Decal.texture");
        if (!model) {
            if (!project.exists(one.file)) {
                if (!known) try self.say(collector, .missing, wearer.rel, "{s}: {s} \"{s}\" does not exist, so it is drawn without it", .{ wearer.label, wearer.field, one.file });
                return false;
            }
            var start: [picture_head.png_bytes]u8 = undefined;
            const read = readStart(self.allocator, project, one.file, &start);
            one.head = picture_head.of(start[0..read]);
            if (one.head == null) {
                const longer = try self.allocator.alloc(u8, picture_head.jpeg_bytes);
                defer self.allocator.free(longer);
                one.head = picture_head.of(longer[0..readStart(self.allocator, project, one.file, longer)]);
            }
        }
        const refused = if (one.head) |head| head.refused else "not a PNG or JPEG file";
        if (refused.len == 0) return true;
        if (!known) try self.say(collector, .refused, one.file, "{f}{s}, so {s} ({s}) is drawn without it", .{ Inside{ .one = one, .is = true }, refused, wearer.who, wearer.field });
        return false;
    }

    fn checkLevels(self: *Uses, collector: anytype, one: *const Picture, wearer: Wearer, settings: import_settings.Settings) error{OutOfMemory}!void {
        const head = one.head.?;
        // A crisp picture is meant to be seen texel by texel.
        if (settings.mipmaps or settings.filter == .nearest or @max(head.width, head.height) <= least_side) return;
        const width, const height = sizeOf(head);
        const path = try import_settings.sidecarPath(self.arena.allocator(), one.settings);
        if ((try self.sidecars.getOrPut(self.allocator, path)).found_existing) return;
        try self.say(collector, .no_levels, path, "\"mipmaps\": false on a picture that a mesh wears ({s}): without its smaller sizes it flickers from afar, and all {f} of it stay in memory however far it is. Leave it out", .{
            wearer.who, Megabytes{ .bytes = memoryOf(width, height, wearer.role, false, settings) },
        });
    }

    fn checkSpace(self: *Uses, project: *const Project, collector: anytype, one: *Picture, settings: import_settings.Settings) error{OutOfMemory}!void {
        if (one.inside.len == 0 and settings.color_space != .auto) {
            const told: Reads = if (settings.color_space == .srgb) .colors else .numbers;
            const wrong: Reads = if (told == .colors) .numbers else .colors;
            if (one.first.get(wrong)) |wearer| {
                const path = try import_settings.sidecarPath(self.arena.allocator(), one.settings);
                try self.say(collector, .wrong_space, path, "\"color_space\": \"{t}\" on a picture of {t} ({s} wears it as {s}): {s}. Leave it out, and every map is read as what it is", .{
                    settings.color_space, wrong, wearer.who, wearer.field, @as([]const u8, if (wrong == .colors) "it is drawn too light and pale" else "what is half in it is read as a fifth"),
                });
            }
        }
        const wearer = one.normal orelse return;
        if (one.mean == null and one.inside.len == 0) {
            const start = try self.allocator.alloc(u8, rows_bytes);
            defer self.allocator.free(start);
            one.mean = try picture_head.meanOf(self.allocator, start[0..readStart(self.allocator, project, one.file, start)]);
        }
        const mean = one.mean orelse return;
        // Flat is 128, 128, 255; what flat becomes when it is saved as a color
        // is 188, 188, 255. A map leans as far as that both ways at once only
        // when somebody encoded it.
        if (!(@abs(mean[0] - 188) < 14 and @abs(mean[1] - 188) < 14 and mean[2] > 225)) return;
        try self.say(collector, .wrong_space, one.file, "{f}was saved as colors, and a normal map is numbers: its red and green are {d:.0} and {d:.0} on average instead of 128, so all of {s} is lit as if it leaned. Save it as linear (\"Non-Color\") data", .{ Inside{ .one = one }, mean[0], mean[1], wearer.who });
    }
};

/// The bytes of a PNG normal map whose rows are looked at.
const rows_bytes = 256 * 1024;

/// "its picture "body" " for one in a model, and nothing for a file's own.
const Inside = struct {
    one: *const Picture,
    is: bool = false,

    pub fn format(self: Inside, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.one.inside.len > 0) try writer.print("its picture \"{s}\" ", .{self.one.inside});
        if (self.is) try writer.writeAll("is ");
    }
};

const Megabytes = struct {
    bytes: u64,

    pub fn format(self: Megabytes, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d:.1} MB", .{@as(f64, @floatFromInt(self.bytes)) / 1_000_000});
    }
};

/// What may name a picture besides scenes.
const Elsewhere = struct {
    /// Every script, end to end.
    scripts: []u8,
    /// Every screen and the manifest.
    screens: []u8,

    fn read(allocator: Allocator, project: *const Project) error{OutOfMemory}!Elsewhere {
        var lua: std.ArrayList([]u8) = .empty;
        defer freeNames(allocator, &lua);
        try asset_usage.listScripts(allocator, project, &lua);
        const scripts = try textOf(allocator, project, lua.items);
        errdefer allocator.free(scripts);

        var json: std.ArrayList([]u8) = .empty;
        defer freeNames(allocator, &json);
        try asset_usage.listFiles(allocator, project, "ui", ".json", &json);
        try json.ensureUnusedCapacity(allocator, 1);
        json.appendAssumeCapacity(try allocator.dupe(u8, manifest_mod.file_name));
        return .{ .scripts = scripts, .screens = try textOf(allocator, project, json.items) };
    }

    fn deinit(self: *Elsewhere, allocator: Allocator) void {
        allocator.free(self.scripts);
        allocator.free(self.screens);
    }

    /// Whether one of them names the file with this `stem`. A script may put a
    /// name together, so there the stem alone in quotes will do; in a screen
    /// that is a key, such as "label".
    fn names(self: *const Elsewhere, stem: []const u8) bool {
        return named(self.scripts, stem, "\"'.]") or named(self.screens, stem, ".");
    }
};

/// Whether `text` holds `stem` as a file is named: after a folder or a quote,
/// and before one of `ends`.
fn named(text: []const u8, stem: []const u8, ends: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, stem)) |at| {
        const end = at + stem.len;
        const before = at > 0 and std.mem.indexOfScalar(u8, "\"'/\\[", text[at - 1]) != null;
        const after = end < text.len and std.mem.indexOfScalar(u8, ends, text[end]) != null;
        if (before and after) return true;
        from = at + 1;
    }
    return false;
}

const Wanted = struct {
    /// `.too_large` or `.not_compressed`.
    kind: Kind,
    width: u32,
    height: u32,
    /// What it takes in memory, and what it would.
    now: u64,
    then: u64,
};

/// The size of its texture: its own, or that of the copy it is drawn from when no
/// texture can be as large.
fn sizeOf(head: picture_head.Head) [2]u32 {
    return if (mip_chain.TooBig.of(head.width, head.height)) |big| big.drawn() else .{ head.width, head.height };
}

fn texelsAMetre(one: *const Picture) f32 {
    const width, const height = sizeOf(one.head.?);
    return @sqrt(@as(f32, @floatFromInt(width)) * @as(f32, @floatFromInt(height))) * one.density;
}

/// The size a picture had better have, or null when its own is right: the
/// nearest that is compressed for one that is not for its sides, or else as
/// small as shows all that is ever seen of it.
fn wantedSize(one: *const Picture, settings: import_settings.Settings) ?Wanted {
    const width, const height = sizeOf(one.head.?);
    const role = one.wearer().?.role;
    var out = Wanted{ .kind = .too_large, .width = width, .height = height, .now = memoryOf(width, height, role, settings.mipmaps, settings), .then = undefined };
    if (settings.compress and settings.filter != .nearest and !texture_cook.fits(width, height) and texture_cook.worthKeeping(width, height)) {
        out.kind = .not_compressed;
        out.width = nearestFour(width);
        out.height = nearestFour(height);
    } else {
        if (one.unknown or one.largest.len == 0) return null;
        const levels = @floor(@log2(texelsAMetre(one) / most_texels));
        if (!(levels >= 1)) return null;
        var left: u32 = @intFromFloat(@min(levels, 15));
        while (left > 0 and @max(out.width, out.height) >= 2 * least_side) : (left -= 1) {
            out.width = @max(out.width / 2, 1);
            out.height = @max(out.height / 2, 1);
        }
    }
    out.then = @min(memoryOf(out.width, out.height, role, settings.mipmaps, settings), out.now);
    return out;
}

fn nearestFour(side: u32) u32 {
    return @max((side + 2) / 4 * 4, 4);
}

/// What a picture of this size takes on the graphics card, with its `levels`.
fn memoryOf(width: u32, height: u32, role: Role, levels: bool, settings: import_settings.Settings) u64 {
    const texels = @as(u64, width) * height;
    const bytes = if (!settings.compress or settings.filter == .nearest or !texture_cook.fits(width, height)) texels * 4 else switch (role) {
        .single, .relief => texels / 2,
        else => texels,
    };
    return if (levels) bytes * 4 / 3 else bytes;
}

/// `density` on something `wide` times as large as it was made, or 0 when one of
/// them says nothing.
fn over(density: f32, wide: f32) f32 {
    return if (wide > 1e-6 and std.math.isFinite(wide)) density / wide else 0;
}

/// How often a material repeats its maps on the UVs it is given, on the axis
/// where that is least.
fn tileOf(material: *const Material) f32 {
    return @min(@abs(material.uv_scale[0]), @abs(material.uv_scale[1]));
}

fn widest(placed: math.Mat) f32 {
    var out: f32 = 0;
    for (placed[0..3]) |row| out = @max(out, math.length3(row)[0]);
    return out;
}

fn primitiveDensity(allocator: Allocator, name: []const u8) error{OutOfMemory}!f32 {
    var mesh: mesh_mod.Mesh = try if (std.mem.eql(u8, name, "cube"))
        @import("../scene/mesh/cube.zig").cube(allocator)
    else if (std.mem.eql(u8, name, "sphere"))
        @import("../scene/mesh/sphere.zig").sphere(allocator, 0.5, 32, 20)
    else if (std.mem.eql(u8, name, "plane"))
        @import("../scene/mesh/plane.zig").plane(allocator, 10)
    else if (std.mem.eql(u8, name, "cylinder"))
        @import("../scene/mesh/cylinder.zig").cylinder(allocator, 0.5, 1, 32)
    else if (std.mem.eql(u8, name, "cone"))
        @import("../scene/mesh/cone.zig").cone(allocator, 0.5, 1, 32)
    else if (std.mem.eql(u8, name, "torus"))
        @import("../scene/mesh/torus.zig").torus(allocator, 0.5, 0.15, 32, 16)
    else
        return 0;
    defer mesh.deinit();
    return uv_density.of(mesh.vertices, mesh.indices);
}

/// As much of the start of a project's file as fits `out`; 0 when it cannot be
/// read.
fn readStart(allocator: Allocator, project: *const Project, rel: []const u8, out: []u8) usize {
    const io = blocking_io.io();
    const path = project.resolve(allocator, rel) catch return 0;
    defer allocator.free(path);
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return 0;
    defer file.close(io);
    return file.readPositionalAll(io, out, 0) catch 0;
}

fn freeNames(allocator: Allocator, names: *std.ArrayList([]u8)) void {
    for (names.items) |name| allocator.free(name);
    names.deinit(allocator);
}

/// These files, end to end.
fn textOf(allocator: Allocator, project: *const Project, files: []const []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (files) |name| {
        const bytes = project.readFile(allocator, name, asset_usage.max_scan_bytes) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else continue;
        defer allocator.free(bytes);
        try out.appendSlice(allocator, bytes);
        try out.append(allocator, '\n');
    }
    return out.toOwnedSlice(allocator);
}

test {
    _ = @import("texture_check_tests.zig");
}
