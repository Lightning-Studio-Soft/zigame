//! **TerrainScatter** — grass, rocks and trees grown on a height-mapped
//! `Terrain` by rule: how dense, how far apart, on which slopes and heights,
//! where a mask says or where one of its `TerrainMaterials` lies, from a seed
//! (docs/RENDERING.md → "What grows on the ground").
//!
//! The places are a pure function of the map, the rules and the seed
//! (`terrain/scatter.zig`): the same on every machine, and nothing is written
//! to the project. Each stands on `HeightMap.heightAt`, as a crowd does. What
//! is near the eye is drawn; further off a rule is thinned and then dropped
//! (`draw_distance`). A rule says what of it stops a body (`solid`), near what
//! moves and wherever the camera is (docs/PHYSICS.md → "What grows, solid").
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const terrain_materials = @import("terrain_materials.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const MaskChannel = terrain_materials.MaskChannel;

/// Rules one terrain holds.
pub const max_rules = 8;
pub const name_capacity = terrain_materials.name_capacity;
pub const path_capacity = terrain_materials.path_capacity;

/// What of a thing that grows stops a body.
pub const ScatterSolid = enum(u8) {
    /// None of it: bodies, characters and rays pass through.
    none,
    /// All of it, as it is drawn: a rock.
    whole,
    /// A post up its middle, as tall as it is: a tree, walked under.
    trunk,
};

/// One kind of thing that grows, and where.
pub const ScatterRule = struct {
    /// A glTF file under assets/ or a primitive: `cone`, `sphere`, `cube`, `cylinder`, `torus` or `plane`.
    mesh: [name_capacity]u8 = component_meta.fixedString(name_capacity, "cone"),
    mesh_len: u8 = 4,
    /// What it is drawn with: any name `MeshRenderer.material` takes.
    material: [name_capacity]u8 = component_meta.fixedString(name_capacity, "#3d6b35"),
    material_len: u8 = 7,
    /// How many to a square metre where every rule allows it.
    density: f32 = 0.01,
    /// Metres at least between two of this rule.
    spacing: f32 = 0,
    /// The gentlest slope it grows on, in degrees from flat.
    slope_min: f32 = 0,
    /// The steepest slope it grows on, in degrees from flat.
    slope_max: f32 = 35,
    /// The lowest it grows, metres over the terrain's black.
    height_min: f32 = terrain_materials.lowest,
    /// The highest it grows, metres over the terrain's black.
    height_max: f32 = terrain_materials.highest,
    /// A picture under `assets/` laid over the whole map; "" is everywhere.
    mask: [path_capacity]u8 = @splat(0),
    mask_len: u8 = 0,
    mask_channel: MaskChannel = .red,
    /// Grows only where this material of the `TerrainMaterials` beside it
    /// lies: 0 the terrain's own, 1 to 8 its rows, -1 any.
    on_material: i32 = -1,
    /// Its size in metres along x, y and z (a primitive is 1 m).
    scale: math.Vec = .{ 1, 1, 1, 0 },
    /// How much each one's size varies either way, 0.25 is a quarter.
    scale_jitter: f32 = 0.25,
    /// Metres it stands sunk into the ground.
    sink: f32 = 0,
    /// 0 stands upright, 1 leans with the ground.
    tilt: f32 = 0,
    /// Another seed, other places.
    seed: u32 = 0,
    /// Metres from the eye it is drawn to; thinned over the last third.
    draw_distance: f32 = 150,
    /// Throws a shadow. Off for grass saves a pass over every blade.
    cast_shadows: bool = true,
    /// How much of the wind of the scene's `Weather` it leans with.
    weather_wind: f32 = 1,
    /// What of it stops a body.
    solid: ScatterSolid = .none,
    /// Metres across of the post a `trunk` is, at the size `scale` says; a bigger
    /// one has a thicker trunk.
    trunk_width: f32 = 0.4,

    pub fn getMesh(self: *const ScatterRule) []const u8 {
        return self.mesh[0..@min(self.mesh_len, name_capacity - 1)];
    }

    pub fn setMesh(self: *ScatterRule, name: []const u8) void {
        setString(&self.mesh, &self.mesh_len, name);
    }

    pub fn getMaterial(self: *const ScatterRule) []const u8 {
        return self.material[0..@min(self.material_len, name_capacity - 1)];
    }

    /// A model keeps its own materials when the rule has the primitive default.
    pub fn modelMaterial(self: *const ScatterRule) []const u8 {
        const name = self.getMaterial();
        return if (std.mem.eql(u8, name, (ScatterRule{}).getMaterial())) "" else name;
    }

    pub fn setMaterial(self: *ScatterRule, name: []const u8) void {
        setString(&self.material, &self.material_len, name);
    }

    pub fn getMask(self: *const ScatterRule) []const u8 {
        return self.mask[0..@min(self.mask_len, path_capacity - 1)];
    }

    pub fn setMask(self: *ScatterRule, path: []const u8) void {
        setString(&self.mask, &self.mask_len, path);
    }
};

fn setString(buffer: anytype, len: *u8, text: []const u8) void {
    const kept = @min(text.len, buffer.len - 1);
    @memset(buffer, 0);
    @memcpy(buffer[0..kept], text[0..kept]);
    len.* = @intCast(kept);
}

pub const TerrainScatter = struct {
    rules: [max_rules]ScatterRule = @splat(.{}),
    rule_count: u8 = 0,

    /// The rules in use.
    pub fn used(self: *const TerrainScatter) []const ScatterRule {
        return self.rules[0..@min(self.rule_count, max_rules)];
    }

    /// Add a rule (dropped past `max_rules`); the new rule to fill in.
    pub fn add(self: *TerrainScatter, rule: ScatterRule) ?*ScatterRule {
        if (self.rule_count >= max_rules) return null;
        self.rules[self.rule_count] = rule;
        self.rule_count += 1;
        return &self.rules[self.rule_count - 1];
    }
};

pub const rule_fields = [_]FieldDescriptor{
    .{ .name = "mesh", .display_name = "Mesh", .field_type = .string, .len_field = "mesh_len", .tooltip = "A glTF model under assets/ or cone, sphere, cube, cylinder, torus or plane." },
    .{ .name = "material", .display_name = "Material", .field_type = .string, .len_field = "material_len", .tooltip = "What it is drawn with: a preset, #rrggbb, a picture or a material file." },
    .{ .name = "density", .display_name = "Density", .field_type = .float, .min = 0, .max = 8, .speed = 0.001, .tooltip = "How many to a square metre where every rule allows it: 2 is grass, 0.01 a wood." },
    .{ .name = "spacing", .display_name = "Spacing", .field_type = .float, .min = 0, .max = 1000, .speed = 0.1, .tooltip = "Metres at least between two of this rule; it caps the density too." },
    .{ .name = "slope_min", .display_name = "Slope Min", .field_type = .float, .min = 0, .max = 90, .speed = 0.5, .tooltip = "The gentlest slope it grows on, in degrees from flat." },
    .{ .name = "slope_max", .display_name = "Slope Max", .field_type = .float, .min = 0, .max = 90, .speed = 0.5, .tooltip = "The steepest slope it grows on, in degrees from flat." },
    .{ .name = "height_min", .display_name = "Height Min", .field_type = .float, .min = terrain_materials.lowest, .max = terrain_materials.highest, .speed = 1, .tooltip = "The lowest it grows, in metres over the terrain's black. -10000 is no limit." },
    .{ .name = "height_max", .display_name = "Height Max", .field_type = .float, .min = terrain_materials.lowest, .max = terrain_materials.highest, .speed = 1, .tooltip = "The highest it grows, in metres over the terrain's black: a tree line. 10000 is no limit." },
    .{ .name = "mask", .display_name = "Mask", .field_type = .string, .len_field = "mask_len", .tooltip = "A picture under assets/ laid over the whole map: it grows where it is light, thinner where grey. Empty: everywhere." },
    .{ .name = "mask_channel", .display_name = "Mask Channel", .field_type = .enum_field, .tooltip = "The mask's channel this rule reads." },
    .{ .name = "on_material", .display_name = "On Material", .field_type = .int, .min = -1, .max = 8, .tooltip = "Grows only where this material of the TerrainMaterials beside it lies: 0 the terrain's own, 1 to 8 its rows, -1 on any." },
    .{ .name = "scale", .display_name = "Scale", .field_type = .vec3, .speed = 0.05, .tooltip = "Its size in metres along x, y and z: a primitive is 1 m, a cone 1.5 x 6 x 1.5 is a pine." },
    .{ .name = "scale_jitter", .display_name = "Scale Jitter", .field_type = .float, .min = 0, .max = 0.9, .speed = 0.01, .tooltip = "How much each one's size varies either way: 0.25 is up to a quarter bigger or smaller." },
    .{ .name = "sink", .display_name = "Sink", .field_type = .float, .min = 0, .max = 100, .speed = 0.05, .tooltip = "Metres it stands sunk into the ground, so a trunk does not float on a slope." },
    .{ .name = "tilt", .display_name = "Tilt", .field_type = .float, .min = 0, .max = 1, .speed = 0.01, .tooltip = "0 stands upright (trees), 1 leans with the ground (grass, rocks)." },
    .{ .name = "seed", .display_name = "Seed", .field_type = .int, .tooltip = "Another seed, other places. The same seed is the same places on every machine." },
    .{ .name = "draw_distance", .display_name = "Draw Distance", .field_type = .float, .min = 1, .max = 20000, .speed = 1, .tooltip = "Metres from the eye it is drawn to; over the last third fewer and fewer are, so it fades out rather than ending on a line." },
    .{ .name = "cast_shadows", .display_name = "Cast Shadows", .field_type = .bool, .tooltip = "Whether each one throws a shadow. Grass in its thousands is cheaper without." },
    .{ .name = "weather_wind", .display_name = "Weather Wind", .field_type = .float, .min = 0, .max = 1, .speed = 0.01, .omit_default = true, .since = "1.1.0", .presentation = true, .tooltip = "How much of the scene's Weather wind it leans and sways with: 1 all of it, 0 stands still. What is no taller than it is wide, a rock, never does." },
    .{ .name = "solid", .display_name = "Solid", .field_type = .enum_field, .omit_default = true, .since = "1.1.0", .tooltip = "What of it stops a body: none, whole (all of it as it is drawn: a rock) or trunk (a post up its middle: a tree)." },
    .{ .name = "trunk_width", .display_name = "Trunk Width", .field_type = .float, .min = 0.01, .max = 100, .speed = 0.01, .omit_default = true, .since = "1.1.0", .tooltip = "Metres across of the post a trunk is. One that scale_jitter makes bigger has a thicker trunk." },
};

pub const rows_descriptor = RowsDescriptor{
    .name = "rules",
    .display_name = "Rules",
    .row_name = "Rule",
    .count_field = "rule_count",
    .fields = &rule_fields,
    .tooltip = "Up to 8 things that grow, each by density, spacing, slope, height, a mask or a material, from its seed.",
};

pub const fields = [_]FieldDescriptor{};

pub const rows = [_]RowsDescriptor{rows_descriptor};

pub const meta = component_meta.describeWithRows(TerrainScatter, .{
    .name = "TerrainScatter",
    .category = "Rendering",
    .description = "Grass, rocks and trees grown by rule on the height-mapped Terrain beside it (density, slope, height, a mask), `solid` ones with collision, so nobody walks through: the same places on every machine.",
}, &fields, &rows);
