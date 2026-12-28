//! A coat on the first UV layout of a MeshRenderer. Only its authoring
//! values are serialised. The renderer owns the three writable pictures.
const std = @import("std");
const meta_mod = @import("../ecs/component_meta.zig");
const Vec = @import("../math/vec.zig").Vec;
const capacity = @import("material.zig").texture_path_capacity;
const Field = meta_mod.FieldDescriptor;

/// Full keeps the authored samples evenly spaced for comparison.
/// Auto follows the window's measured quality when requested, else the adapter.
pub const Quality = enum(u8) { auto, low, medium, high, full };

/// One continuous sample budget shared by the colour and motion passes.
/// A fractional last layer fades through the skin instead of jumping as
/// the view moves. A zero budget tells the shader to use fixed spacing.
pub const Sampling = struct {
    budget: f32,
    layers: u8,
    shadows: u8,

    /// Maximum live layers for a hair of this length, rounded up for
    /// the draw call. Keep in step with fur_height in fur.wgsl.
    pub fn count(budget: f32, metres: f32) u8 {
        const portion = std.math.clamp(@sqrt(@max(metres, 0) / 0.08), 0.36, 1);
        return @intFromFloat(@ceil(@max(6, budget * portion)));
    }
};

/// Fur lengths are world metres, independent of the model's scale.
pub const Fur = struct {
    enabled: bool = true,
    part: [128]u8 = @splat(0),
    part_len: u8 = 0,
    length: f32 = 0.075,
    layers: u8 = 32,
    quality: Quality = .high,
    density: f32 = 640,
    root_thickness: f32 = 0.88,
    tip_thickness: f32 = 0.22,
    clump: f32 = 0.38,
    curl: f32 = 0.23,
    gravity: f32 = 0.45,
    wind: Vec = .{ 0, 0, 0, 0 },
    root_tint: Vec = .{ 0.32, 0.20, 0.13, 1 },
    tip_tint: Vec = .{ 1.0, 0.85, 0.66, 1 },
    shine: f32 = 0.35,
    shape_map: [capacity]u8 = @splat(0),
    shape_map_len: u8 = 0,
    color_map: [capacity]u8 = @splat(0),
    color_map_len: u8 = 0,
    state_map: [capacity]u8 = @splat(0),
    state_map_len: u8 = 0,
    region_map: [capacity]u8 = @splat(0),
    region_map_len: u8 = 0,

    /// Smaller on screen means fewer samples. Use the nearest point
    /// of the coat bounds, and keep the close limit for an unknown view.
    pub fn sampling(self: *const Fur, metres_per_pixel: f32, discrete: bool) Sampling {
        const authored = std.math.clamp(self.layers, 8, 96);
        const choice: Quality = if (self.quality == .auto) (if (discrete) .medium else .low) else self.quality;
        const ceiling: u8 = switch (choice) {
            .low => 12,
            .medium => 24,
            .high => 32,
            .full => return .{ .budget = 0, .layers = authored, .shadows = 6 },
            .auto => unreachable,
        };
        const pixels = if (metres_per_pixel > 0) self.length / metres_per_pixel else 128;
        const scale = @sqrt(std.math.clamp(pixels / 128, 0, 1));
        const budget = @max(6, @as(f32, @floatFromInt(@min(ceiling, authored))) * scale);
        return .{ .budget = budget, .layers = Sampling.count(budget, self.length), .shadows = if (choice == .low) 1 else 2 };
    }

    /// Hair cut to nothing leaves exactly the bare mesh.
    pub fn active(self: *const Fur) bool {
        return self.enabled and self.length > 0 and self.density > 0;
    }

    /// The same node name as a mesh path fragment. Empty covers all nodes.
    pub fn partName(self: *const Fur) []const u8 {
        return self.part[0..self.part_len];
    }

    /// Optional linear data map.
    pub fn shapeMap(self: *const Fur) []const u8 {
        return self.shape_map[0..self.shape_map_len];
    }

    /// Optional wetness and dirt map.
    pub fn stateMap(self: *const Fur) []const u8 {
        return self.state_map[0..self.state_map_len];
    }

    /// Read-only labels for strokes, independent of saved edits.
    pub fn regionMap(self: *const Fur) []const u8 {
        return self.region_map[0..self.region_map_len];
    }

    /// Optional sRGB dye map.
    pub fn colorMap(self: *const Fur) []const u8 {
        return self.color_map[0..self.color_map_len];
    }
};

fn amount(name: []const u8, title: []const u8, tooltip: []const u8) Field {
    return .{ .name = name, .display_name = title, .field_type = .float, .min = 0, .max = 1, .speed = 0.01, .presentation = true, .tooltip = tooltip };
}

/// The scene, inspector and schema share these limits.
pub const fields = [_]Field{
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .presentation = true, .tooltip = "Draw the coat over the skin." },
    .{ .name = "part", .display_name = "Part", .field_type = .string, .len_field = "part_len", .presentation = true, .tooltip = "Node to coat, like the name after # in a model path. Leave empty to coat the whole model." },
    .{ .name = "length", .display_name = "Length", .field_type = .float, .min = 0, .max = 10, .speed = 0.001, .presentation = true, .tooltip = "Longest hair in metres. Zero leaves bare skin." },
    .{ .name = "layers", .display_name = "Layers", .field_type = .int, .min = 8, .max = 96, .presentation = true, .tooltip = "Shells from skin to tip. More fill gaps in long hair at a cost." },
    .{ .name = "quality", .display_name = "Quality", .field_type = .enum_field, .presentation = true, .tooltip = "Maximum layers: low 12, medium 24, high 32. Auto follows picture quality when enabled, otherwise medium on discrete cards and low elsewhere. Full uses all authored layers at every distance." },
    .{ .name = "density", .display_name = "Density", .field_type = .float, .min = 0, .max = 8192, .presentation = true, .tooltip = "Hair cells across one UV tile. Zero leaves bare skin." },
    amount("root_thickness", "Root Thickness", "Diameter at the root as a fraction of the hair spacing."),
    amount("tip_thickness", "Tip Thickness", "Diameter at the tip as a fraction of the hair spacing."),
    amount("clump", "Clump", "How closely hairs gather into locks."),
    amount("curl", "Curl", "How much locks wave along their length."),
    amount("gravity", "Gravity", "How strongly the tips droop."),
    // The dry curve caps the turn at eight. Leave room for gusts while
    // keeping the squared length and the bounds of a stroke finite.
    .{ .name = "wind", .display_name = "Wind", .field_type = .vec3, .min = -32, .max = 32, .bounded_lanes = true, .presentation = true, .tooltip = "Breeze in world axes, from -32 to 32 hair lengths on each axis." },
    .{ .name = "root_tint", .display_name = "Root Tint", .field_type = .color, .presentation = true, .tooltip = "Linear colour multiplying the dye near the skin." },
    .{ .name = "tip_tint", .display_name = "Tip Tint", .field_type = .color, .presentation = true, .tooltip = "Linear colour multiplying the dye at the ends." },
    amount("shine", "Shine", "Strength of the glint along each hair."),
    .{ .name = "shape_map", .display_name = "Shape Map", .field_type = .string, .len_field = "shape_map_len", .presentation = true, .tooltip = "RGBA PNG under assets/. RGB is rest-space lean (0.5 upright), alpha is length. Empty gives full upright fur." },
    .{ .name = "color_map", .display_name = "Color Map", .field_type = .string, .len_field = "color_map_len", .presentation = true, .tooltip = "Matching RGB or RGBA PNG under assets/. sRGB dye, opaque alpha. Empty gives white under the tints." },
    .{ .name = "state_map", .display_name = "State Map", .field_type = .string, .len_field = "state_map_len", .presentation = true, .tooltip = "Matching linear RGBA PNG under assets/. Red is wetness and green is dirt. Empty gives clean dry fur." },
    .{ .name = "region_map", .display_name = "Region Map", .field_type = .string, .len_field = "region_map_len", .presentation = true, .tooltip = "Matching 8-bit greyscale PNG under assets/. Each value selects a part of the coat. Zero is unassigned." },
};

/// A presentation-only mesh treatment.
pub const meta = meta_mod.describe(Fur, .{ .name = "Fur", .category = "Rendering", .description = "A layered coat of hair on a still or skinned MeshRenderer, shaped and dyed by optional shape, colour and state maps.", .also = "hair plush fluff coat shells" }, &fields);
