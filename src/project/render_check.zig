//! `zigame check` for the scene-feature render components (docs/RENDERING.md
//! → "Level of detail" and the sections after it): what no single field's
//! range can say about itself — a `Lod` with nothing to switch, levels out of
//! order, a mesh that is not there.
//!
//! Called from `validate.zig`'s scene pass with its collector and its asset
//! checkers, so every finding is an ordinary `path: severity: message`
//! diagnostic naming the entity, and a missing mesh reads exactly as it does
//! for a `MeshRenderer`.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const project_mod = @import("project.zig");
const behaviour = @import("behaviour.zig");
const asset_path = @import("../assets/asset_path.zig");
const decal_owner = @import("../scene/decal_owner.zig");
const picture = @import("../image/picture.zig");
const shader_check = @import("shader_check.zig");
const height_files = @import("../terrain/height_files.zig");
const blocking_io = @import("../util/blocking_io.zig");
const cube_lut = @import("../assets/cube_lut.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;

/// Check every render component of the scene features in `world`.
/// `collector` has `add(severity, path, line, comptime fmt, args)` and
/// `isFirstLook(path)`, true once for each file;
/// `checkers.mesh(allocator, collector, project, rel, label, name)` is
/// validate's own glTF check, run on every mesh name that is not a
/// primitive, and `checkers.texture` its material-file/PNG check.
pub fn check(
    allocator: std.mem.Allocator,
    collector: anytype,
    project: *const project_mod.Project,
    world: *const World,
    rel: []const u8,
    comptime checkers: anytype,
) error{OutOfMemory}!void {
    var label_buffer: [96]u8 = undefined;
    for (world.entitiesWith(components.Lod)) |entity| {
        const lod = world.getComponent(entity, components.Lod) orelse continue;
        const label = labelOf(world, entity, &label_buffer);
        try checkLod(allocator, collector, project, world, rel, label, entity, lod, checkers);
    }
    for (world.entitiesWith(components.Decal)) |entity| {
        const decal = world.getComponent(entity, components.Decal) orelse continue;
        const label = labelOf(world, entity, &label_buffer);
        try checkPicture(collector, project, rel, label, "Decal.texture", decal.getTexture());
        if (!world.hasComponent(entity, components.Transform)) {
            try collector.add(.warn, rel, null, "{s}: a Decal without a Transform is projected from the origin", .{label});
        }
        if (decal.only_parent and decal_owner.of(world, entity) == null) {
            try collector.add(.warn, rel, null, "{s}: Decal.only_parent with no mesh over it lies on nothing", .{label});
        }
    }
    for (world.entitiesWith(components.Terrain)) |entity| {
        const terrain = world.getComponent(entity, components.Terrain) orelse continue;
        const label = labelOf(world, entity, &label_buffer);
        // A material naming a file reads exactly as a MeshRenderer's does.
        if (asset_path.isAssetRef(terrain.getMaterial())) try checkers.texture(allocator, collector, project, rel, label, terrain.getMaterial());
        if (terrain.getHeightmap().len > 0) try checkHeightmap(allocator, collector, project, rel, label, terrain.getHeightmap());
        try checkGround(allocator, collector, project, world, rel, label, entity, terrain, checkers);
    }
    for (world.entitiesWith(components.TerrainMaterials)) |entity| if (!world.hasComponent(entity, components.Terrain)) {
        try collector.add(.warn, rel, null, "{s}: TerrainMaterials without a Terrain paints nothing", .{labelOf(world, entity, &label_buffer)});
    };
    for (world.entitiesWith(components.ModelScatter)) |entity| {
        const set = world.getComponent(entity, components.ModelScatter).?;
        const label = labelOf(world, entity, &label_buffer);
        try checkers.mesh(allocator, collector, project, rel, label, set.getMesh(), "");
        try checkPlaces(allocator, collector, project, rel, label, set.getPlaces());
    }
    for (world.entitiesWith(components.TerrainScatter)) |entity| if (!world.hasComponent(entity, components.Terrain)) {
        try collector.add(.warn, rel, null, "{s}: TerrainScatter without a Terrain grows nothing", .{labelOf(world, entity, &label_buffer)});
    };
    for (world.entitiesWith(components.Occluder)) |entity| {
        const label = labelOf(world, entity, &label_buffer);
        const renderer = world.getComponent(entity, components.MeshRenderer) orelse {
            try collector.add(.warn, rel, null, "{s}: an Occluder without a MeshRenderer hides nothing", .{label});
            continue;
        };
        const mesh = renderer.getMesh();
        if (!std.mem.eql(u8, mesh, "cube") and !std.mem.eql(u8, mesh, "plane")) {
            try collector.add(.warn, rel, null, "{s}: an Occluder on \"{s}\" is ignored — only a cube or a plane is exactly its box", .{ label, mesh });
        }
    }
    for (world.entitiesWith(components.ReflectionProbe)) |entity| {
        if (world.hasComponent(entity, components.Transform)) continue;
        const label = labelOf(world, entity, &label_buffer);
        try collector.add(.warn, rel, null, "{s}: a ReflectionProbe without a Transform captures from the origin", .{label});
    }
    // Phase 22 (docs/RENDERING.md → "Toon shading" and after): a material's
    // ramp and shader, an outline with nothing to outline, a face with no map
    // or no toon material, a LUT that is not one.
    for (world.entitiesWith(components.MaterialComponent)) |entity| {
        const material = world.getComponent(entity, components.MaterialComponent) orelse continue;
        const label = labelOf(world, entity, &label_buffer);
        try checkMaterial(allocator, collector, project, rel, label, material);
    }
    for (world.entitiesWith(components.Fur)) |entity| {
        const coat = world.getComponent(entity, components.Fur).?;
        const label = labelOf(world, entity, &label_buffer);
        if (!world.hasComponent(entity, components.MeshRenderer)) try collector.add(.warn, rel, null, "{s}: Fur without a MeshRenderer draws nothing", .{label});
        if (coat.part_len != 0) if (world.getComponent(entity, components.MeshRenderer)) |renderer| {
            const mesh = renderer.getMesh();
            const ref = asset_path.parseRef(mesh);
            if (!asset_path.isAssetRef(mesh) or (ref.fragment != null and !std.mem.eql(u8, ref.fragment.?, coat.partName()))) {
                try collector.add(.err, rel, null, "{s}: Fur.part '{s}' is not a node of {s}", .{ label, coat.partName(), mesh });
            } else {
                const target = try std.fmt.allocPrint(allocator, "{s}#{s}", .{ ref.path, coat.partName() });
                defer allocator.free(target);
                const subject = try std.fmt.allocPrint(allocator, "{s} Fur.part", .{label});
                defer allocator.free(subject);
                try checkers.mesh(allocator, collector, project, rel, subject, target, "");
            }
        };
        const shape = try checkFurMap(allocator, collector, project, rel, label, "shape_map", coat.shapeMap());
        const color = try checkFurMap(allocator, collector, project, rel, label, "color_map", coat.colorMap());
        const state = try checkFurMap(allocator, collector, project, rel, label, "state_map", coat.stateMap());
        const regions = try checkFurMap(allocator, collector, project, rel, label, "region_map", coat.regionMap());
        if (regions) |size| if (shape orelse color orelse state) |expected| {
            if (!std.meta.eql(size, expected)) try collector.add(.err, rel, null, "{s}: Fur.region_map ({d}x{d}) must match the other fur maps ({d}x{d})", .{ label, size[0], size[1], expected[0], expected[1] });
        };
        if (state) |size| if (shape orelse color) |expected| {
            if (!std.meta.eql(size, expected)) try collector.add(.err, rel, null, "{s}: Fur.state_map ({d}x{d}) must match the other fur maps ({d}x{d})", .{ label, size[0], size[1], expected[0], expected[1] });
        };
        if (shape != null and color != null and !std.meta.eql(shape.?, color.?)) {
            try collector.add(.err, rel, null, "{s}: Fur.color_map ({d}x{d}) must match Fur.shape_map ({d}x{d})", .{ label, color.?[0], color.?[1], shape.?[0], shape.?[1] });
        }
    }
    for (world.entitiesWith(components.Outline)) |entity| {
        const outline = world.getComponent(entity, components.Outline) orelse continue;
        const label = labelOf(world, entity, &label_buffer);
        const renderer = world.getComponent(entity, components.MeshRenderer) orelse {
            try collector.add(.warn, rel, null, "{s}: an Outline without a MeshRenderer draws nothing", .{label});
            continue;
        };
        if (outline.vertex_alpha_width and components.mesh_renderer_mod.isPrimitiveMesh(renderer.getMesh())) {
            try collector.add(.warn, rel, null, "{s}: Outline.vertex_alpha_width on the primitive \"{s}\", which has no vertex colours: the full width is drawn", .{ label, renderer.getMesh() });
        }
    }
    for (world.entitiesWith(components.FaceShading)) |entity| {
        const face = world.getComponent(entity, components.FaceShading) orelse continue;
        const label = labelOf(world, entity, &label_buffer);
        try checkPicture(collector, project, rel, label, "FaceShading.texture", face.getTexture());
        if (!world.hasComponent(entity, components.MeshRenderer)) {
            try collector.add(.warn, rel, null, "{s}: FaceShading without a MeshRenderer shades nothing", .{label});
        }
        const toon = if (world.getComponent(entity, components.MaterialComponent)) |material| material.isToon() else false;
        if (!toon) {
            try collector.add(.warn, rel, null, "{s}: FaceShading needs a Material with model toon on the same entity; this one is shaded PBR", .{label});
        }
        if (face.head != @import("../ecs/sparse_set.zig").null_entity and !world.isAlive(face.head)) {
            try collector.add(.warn, rel, null, "{s}: FaceShading.head names entity {d}, which is not in the scene; the mesh's own axes are used", .{ label, face.head });
        }
    }
    for (world.entitiesWith(components.PostProcess)) |entity| {
        const post = world.getComponent(entity, components.PostProcess) orelse continue;
        const label = labelOf(world, entity, &label_buffer);
        try checkLut(allocator, collector, project, rel, label, post.getLut());
        try checkShader(allocator, collector, project, rel, label, post.getShader(), "PostProcess");
        try checkPicture(collector, project, rel, label, "PostProcess.shader_texture1", post.shader_texture1[0..post.shader_texture1_len]);
        try checkPicture(collector, project, rel, label, "PostProcess.shader_texture2", post.shader_texture2[0..post.shader_texture2_len]);
    }
    for (world.entitiesWith(components.Water)) |entity| {
        const water = world.getComponent(entity, components.Water) orelse continue;
        const label = labelOf(world, entity, &label_buffer);
        try checkShader(allocator, collector, project, rel, label, water.getShader(), "Water");
        try checkPicture(collector, project, rel, label, "Water.shader_texture1", water.shader_texture1[0..water.shader_texture1_len]);
        try checkPicture(collector, project, rel, label, "Water.shader_texture2", water.shader_texture2[0..water.shader_texture2_len]);
        if (water.shader_len > 0 and !water.isDeep()) {
            try collector.add(.warn, rel, null, "{s}: Water.shader draws nothing while Water.clarity is 0", .{label});
        }
    }
    for (world.entitiesWith(components.Buoyancy)) |entity| {
        const pool = world.getComponent(entity, components.Buoyancy) orelse continue;
        if (!pool.follow_water or world.hasComponent(entity, components.Water)) continue;
        try collector.add(.warn, rel, null, "{s}: Buoyancy.follow_water needs a Water on the same entity; nothing floats in this one", .{labelOf(world, entity, &label_buffer)});
    }
    const has_lights_2d = world.entitiesWith(components.Light2D).len > 0;
    for (world.entitiesWith(components.SpriteLighting)) |entity| {
        const lighting = world.getComponent(entity, components.SpriteLighting) orelse continue;
        const label = labelOf(world, entity, &label_buffer);
        try checkPicture(collector, project, rel, label, "SpriteLighting.normal_map", lighting.getNormalMap());
        if (!world.hasComponent(entity, components.Sprite) and !world.hasComponent(entity, components.Tilemap)) {
            try collector.add(.warn, rel, null, "{s}: SpriteLighting without a Sprite or a Tilemap does nothing", .{label});
        } else if (lighting.normal_map_len > 0 and lighting.lit and !has_lights_2d and !collector.isLevel(rel)) {
            // A level's lights may be the base scene's; a lone scene has none.
            try collector.add(.warn, rel, null, "{s}: its normal map shows only under a Light2D, and this scene has none", .{label});
        }
    }
}

/// A `Material`'s Phase 22 fields (docs/RENDERING.md → "Toon shading",
/// "Custom materials"): the ramp is a PNG that exists; the shader is a `.wgsl`
/// under `assets/` that exists and keeps the custom material contract
/// (`shader_check.zig`) — a breach is an error naming the file and its line,
/// the same words the renderer logs. `rel` is the scene (or the material
/// file) the finding is reported against.
pub fn checkMaterial(
    allocator: std.mem.Allocator,
    collector: anytype,
    project: *const project_mod.Project,
    rel: []const u8,
    label: []const u8,
    material: *const components.MaterialComponent,
) error{OutOfMemory}!void {
    try checkPicture(collector, project, rel, label, "Material.ramp_texture", material.getRampTexture());
    try checkShader(allocator, collector, project, rel, label, material.getShader(), "Material");
}

fn checkShader(allocator: std.mem.Allocator, collector: anytype, project: *const project_mod.Project, rel: []const u8, label: []const u8, path: []const u8, comptime owner: []const u8) error{OutOfMemory}!void {
    // What the file has to declare, and a word for that.
    const contract, const role_name = comptime if (std.mem.eql(u8, owner, "PostProcess"))
        .{ shader_check.checkScreen, "screen:" }
    else if (std.mem.eql(u8, owner, "Water"))
        .{ shader_check.checkWater, "water:" }
    else
        .{ shader_check.check, "" };
    if (path.len == 0) return;
    if (asset_path.escapesProject(path)) {
        return collector.add(.err, rel, null, "{s}: " ++ owner ++ ".shader \"{s}\" leaves the project (..)", .{ label, path });
    }
    if (asset_path.kindOf(path) != .shader) {
        return collector.add(.err, rel, null, "{s}: " ++ owner ++ ".shader \"{s}\" is not a .wgsl under assets/shaders/", .{ label, path });
    }
    if (!project.exists(path)) {
        return collector.add(.err, rel, null, "{s}: " ++ owner ++ ".shader \"{s}\" does not exist", .{ label, path });
    }
    // The same file can be named by more than one of them. Check each contract.
    var key: [asset_path.max_path_len + role_name.len]u8 = undefined;
    const role = std.fmt.bufPrint(&key, role_name ++ "{s}", .{path}) catch return;
    if (!try collector.isFirstLook(role)) return;
    const source = project.readFile(allocator, path, shader_check.max_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return collector.add(.err, rel, null, "{s}: " ++ owner ++ ".shader \"{s}\": cannot read ({s})", .{ label, path, @errorName(err) }),
    };
    defer allocator.free(source);
    if (contract(source)) |finding| {
        const line: ?u32 = if (finding.line == 0) null else @intCast(finding.line);
        return collector.add(.err, path, line, "{f}", .{finding});
    }
}

/// A `PostProcess.lut`: empty is fine; otherwise a `.cube` under `assets/`
/// that exists and parses (`assets/cube_lut.zig`), or the error with its line.
fn checkLut(
    allocator: std.mem.Allocator,
    collector: anytype,
    project: *const project_mod.Project,
    rel: []const u8,
    label: []const u8,
    path: []const u8,
) error{OutOfMemory}!void {
    if (path.len == 0) return;
    if (asset_path.escapesProject(path)) {
        return collector.add(.err, rel, null, "{s}: PostProcess.lut \"{s}\" leaves the project (..)", .{ label, path });
    }
    if (asset_path.kindOf(path) != .lut) {
        return collector.add(.err, rel, null, "{s}: PostProcess.lut \"{s}\" is not a .cube under assets/", .{ label, path });
    }
    if (!project.exists(path)) {
        return collector.add(.err, rel, null, "{s}: PostProcess.lut \"{s}\" does not exist", .{ label, path });
    }
    if (!try collector.isFirstLook(path)) return;
    const text = project.readFile(allocator, path, cube_lut.max_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return collector.add(.err, rel, null, "{s}: PostProcess.lut \"{s}\": cannot read ({s})", .{ label, path, @errorName(err) }),
    };
    defer allocator.free(text);
    var diag = cube_lut.Diag{};
    var lut = cube_lut.parse(allocator, text, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const line: ?u32 = if (diag.line == 0) null else @intCast(diag.line);
            return collector.add(.err, path, line, "not a .cube LUT this engine reads: {s}", .{diag.message()});
        },
    };
    lut.deinit();
}

/// A `Terrain`'s height map: every file of it is there, is grey and is of one
/// size the engine takes, and 8-bit heights are said to stand in steps.
fn checkHeightmap(allocator: std.mem.Allocator, collector: anytype, project: *const project_mod.Project, rel: []const u8, label: []const u8, path: []const u8) error{OutOfMemory}!void {
    var report: height_files.Report = .{};
    _ = height_files.inspect(allocator, .{ .io = blocking_io.io(), .root = project.root }, path, &report) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => return collector.add(.err, rel, null, "{s}: {s}", .{ label, report.problem() }),
    };
    if (report.warning().len > 0) try collector.add(.warn, rel, null, "{s}: {s}", .{ label, report.warning() });
}

fn checkPlaces(allocator: std.mem.Allocator, collector: anytype, project: *const project_mod.Project, rel: []const u8, label: []const u8, name: []const u8) error{OutOfMemory}!void {
    const places = @import("../assets/places.zig");
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const path = asset_path.normalize(&buffer, name) orelse return collector.add(.err, rel, null, "{s}: invalid ModelScatter.places \"{s}\"", .{ label, name });
    const bytes = project.readFile(allocator, path, places.max_bytes) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return collector.add(.err, rel, null, "{s}: cannot read ModelScatter.places \"{s}\" ({s})", .{ label, path, @errorName(err) });
    };
    defer allocator.free(bytes);
    places.validate(bytes) catch |err| return collector.add(.err, rel, null, "{s}: invalid ModelScatter.places \"{s}\" ({s})", .{ label, path, @errorName(err) });
}

/// Match the renderer's precedence. File errors are reported by the ordinary
/// material check, so skip this extra warning when the file cannot be read.
fn terrainShader(allocator: std.mem.Allocator, project: *const project_mod.Project, inline_material: ?*const components.MaterialComponent, name: []const u8) error{OutOfMemory}!bool {
    if (inline_material) |material| return material.getShader().len > 0;
    const file = @import("../assets/material_file.zig");
    if (!file.isMaterialFile(name)) return false;
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const path = asset_path.normalize(&buffer, name) orelse return false;
    const bytes = project.readFile(allocator, path, file.max_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer allocator.free(bytes);
    var diag = file.Diag{};
    const material = file.parse(allocator, bytes, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return material.getShader().len > 0;
}

/// A terrain's `TerrainMaterials` and `TerrainScatter` (docs/RENDERING.md →
/// "Ground materials", "What grows on the ground"): every mask is a picture
/// that is there, a row's material file is checked as a MeshRenderer's, and a
/// rule grows on a material slot the terrain has and has a valid mesh.
fn checkGround(allocator: std.mem.Allocator, collector: anytype, project: *const project_mod.Project, world: *const World, rel: []const u8, label: []const u8, entity: Entity, terrain: *const components.Terrain, comptime checkers: anytype) error{OutOfMemory}!void {
    var what_buffer: [64]u8 = undefined;
    const set = world.getComponent(entity, components.TerrainMaterials);
    const rows: usize = if (set) |materials| materials.rows().len else 0;
    if (set) |materials| {
        if (rows > 0 and try terrainShader(allocator, project, world.getComponent(entity, components.MaterialComponent), terrain.getMaterial())) {
            try collector.add(.warn, rel, null, "{s}: the terrain shader overrides TerrainMaterials for drawing. Scatter rules still use its rows", .{label});
        }
        if (terrain.getHeightmap().len == 0) try collector.add(.warn, rel, null, "{s}: TerrainMaterials paints a Terrain on a heightmap only; this one wears its own material alone", .{label});
        for (materials.rows(), 0..) |*row, index| {
            const what = std.fmt.bufPrint(&what_buffer, "TerrainMaterials row {d}'s mask", .{index}) catch "a TerrainMaterials mask";
            try checkPicture(collector, project, rel, label, what, row.getMask());
            if (asset_path.isAssetRef(row.getMaterial())) try checkers.texture(allocator, collector, project, rel, label, row.getMaterial());
        }
    }
    const growth = world.getComponent(entity, components.TerrainScatter) orelse return;
    if (terrain.getHeightmap().len == 0) try collector.add(.warn, rel, null, "{s}: TerrainScatter grows on a Terrain on a heightmap only; nothing grows on this one", .{label});
    for (growth.used(), 0..) |*rule, index| {
        const what = std.fmt.bufPrint(&what_buffer, "TerrainScatter rule {d}'s mask", .{index}) catch "a TerrainScatter mask";
        try checkPicture(collector, project, rel, label, what, rule.getMask());
        if (rule.on_material >= 0 and @as(usize, @intCast(rule.on_material)) > rows) {
            try collector.add(.err, rel, null, "{s}: TerrainScatter rule {d} grows on material {d}, but the terrain has only its own (0) and {d} TerrainMaterials row(s) (1 to {d}); it grows nowhere", .{ label, index, rule.on_material, rows, rows });
        }
        if (asset_path.isAssetRef(rule.getMesh()) and !behaviour.of(project.manifest()).rules_grow_models) {
            try collector.add(.err, rel, null, "{s}: TerrainScatter rule {d} grows \"{s}\", a 3D model, and this project keeps to zigame 1.0's rules, which grow primitives only (cube, sphere, plane, cylinder, cone or torus); nothing is drawn. `zigame behaviour <dir> on rules_grow_models` has it grow", .{ label, index, rule.getMesh() });
        } else if (!components.mesh_renderer_mod.isPrimitiveMesh(rule.getMesh())) {
            const subject = try std.fmt.allocPrint(allocator, "{s}: TerrainScatter rule {d}", .{ label, index });
            defer allocator.free(subject);
            try checkers.mesh(allocator, collector, project, rel, subject, rule.getMesh(), "");
        }
        if (asset_path.isAssetRef(rule.getMaterial())) try checkers.texture(allocator, collector, project, rel, label, rule.getMaterial());
    }
}

/// A picture a component names: empty is fine (the component says what that
/// means); otherwise a .png or .jpg under `assets/` that exists.
fn checkPicture(collector: anytype, project: *const project_mod.Project, rel: []const u8, label: []const u8, what: []const u8, path: []const u8) error{OutOfMemory}!void {
    if (path.len == 0) return;
    if (asset_path.escapesProject(path)) {
        return collector.add(.err, rel, null, "{s}: {s} \"{s}\" leaves the project (..)", .{ label, what, path });
    }
    if (asset_path.kindOf(path) != .picture) {
        return collector.add(.err, rel, null, "{s}: {s} \"{s}\" is not a " ++ picture.extensions_text ++ " under assets/", .{ label, what, path });
    }
    if (!project.exists(path)) {
        return collector.add(.err, rel, null, "{s}: {s} \"{s}\" does not exist", .{ label, what, path });
    }
}

fn checkLod(
    allocator: std.mem.Allocator,
    collector: anytype,
    project: *const project_mod.Project,
    world: *const World,
    rel: []const u8,
    label: []const u8,
    entity: Entity,
    lod: *const components.Lod,
    comptime checkers: anytype,
) error{OutOfMemory}!void {
    if (!world.hasComponent(entity, components.MeshRenderer)) {
        try collector.add(.warn, rel, null, "{s}: Lod without a MeshRenderer does nothing (it switches the MeshRenderer's mesh)", .{label});
    }
    // The look the renderer asks for is asked of every one of its meshes.
    const variant = if (world.getComponent(entity, components.MeshRenderer)) |renderer| renderer.getVariant() else "";
    for ([_][]const u8{ lod.getMesh1(), lod.getMesh2() }) |mesh| {
        if (mesh.len == 0) continue;
        if (components.mesh_renderer_mod.isPrimitiveMesh(mesh)) continue;
        try checkers.mesh(allocator, collector, project, rel, label, mesh, variant);
    }
    if (lod.mesh1_len == 0 and lod.mesh2_len == 0 and lod.cull_distance <= 0) {
        try collector.add(.warn, rel, null, "{s}: Lod names no mesh and no cull distance, so it changes nothing", .{label});
    }
    if (lod.mesh1_len > 0 and lod.mesh2_len > 0 and lod.distance2 <= lod.distance1) {
        try collector.add(.warn, rel, null, "{s}: Lod.distance2 ({d}) is not past distance1 ({d}), so mesh1 is never drawn", .{ label, lod.distance2, lod.distance1 });
    }
    if (lod.cull_distance > 0) {
        const last: f32 = if (lod.mesh2_len > 0) lod.distance2 else if (lod.mesh1_len > 0) lod.distance1 else 0;
        if (last > 0 and lod.cull_distance <= last) {
            try collector.add(.warn, rel, null, "{s}: Lod.cull_distance ({d}) hides the entity before its last level ({d} m) is ever drawn", .{ label, lod.cull_distance, last });
        }
    }
}

/// `"name" (id N)` or `entity N`, the way every other check names an entity.
fn labelOf(world: *const World, entity: Entity, buffer: []u8) []const u8 {
    if (world.getName(entity)) |name| {
        return std.fmt.bufPrint(buffer, "\"{s}\" (id {d})", .{ name, entity }) catch "entity";
    }
    return std.fmt.bufPrint(buffer, "entity {d}", .{entity}) catch "entity";
}

test {
    _ = @import("render_check_tests.zig");
    // Phase 22: outlines, face shading, custom shaders, ramps and LUTs.
    _ = @import("render_check_stylized_tests.zig");
}

fn checkFurMap(allocator: std.mem.Allocator, collector: anytype, project: *const project_mod.Project, rel: []const u8, label: []const u8, field: []const u8, path: []const u8) error{OutOfMemory}!?[2]u32 {
    const map = @import("../assets/fur_map.zig");
    if (path.len == 0) return null;
    if (!map.validPath(path)) {
        try collector.add(.err, rel, null, "{s}: Fur.{s} needs a PNG under assets/, got {s}", .{ label, field, path });
        return null;
    }
    const bytes = project.readFile(allocator, path, map.max_bytes) catch |err| {
        try collector.add(.err, rel, null, "{s}: cannot read Fur.{s} {s} ({s})", .{ label, field, path, @errorName(err) });
        return null;
    };
    defer allocator.free(bytes);
    const regions = std.mem.eql(u8, field, "region_map");
    const color = std.mem.eql(u8, field, "color_map");
    var picture_data = (if (regions) map.decodeRegions(allocator, bytes) else map.decode(allocator, bytes, color)) catch |err| {
        const format = if (regions) "8-bit greyscale" else if (color) "RGB8 or RGBA8" else "RGBA8";
        try collector.add(.err, rel, null, "{s}: Fur.{s} {s} needs a non-interlaced {s} PNG up to {d} pixels per side ({s})", .{ label, field, path, format, map.max_side, @errorName(err) });
        return null;
    };
    defer picture_data.deinit(allocator);
    return .{ picture_data.width, picture_data.height };
}
