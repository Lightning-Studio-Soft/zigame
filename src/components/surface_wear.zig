//! SurfaceWear — what time and weather leave on a mesh, whatever it is made of:
//! bare edges, dirt in the joints, moss, dust, water and snow, each a number of
//! 0 to 1 (docs/RENDERING.md → "Wear").
//!
//! On an entity without a mesh of its own it is for every mesh under it that
//! has none: a whole street gets its snow from one, and a script that raises
//! `wetness` makes it rain on all of it.
//!
//! Only drawn: nothing in the simulation reads it.
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

const texture_path_capacity = 128;

pub const SurfaceWear = struct {
    /// In hollows and joints first, and in runs down a wall.
    dirt: f32 = 0,
    /// A veil on what faces up.
    dust: f32 = 0,
    /// In patches where water stays; never on what faces down.
    moss: f32 = 0,
    /// On what faces up, the low places first, until it covers all of it.
    snow: f32 = 0,
    /// Darkens what soaks it up and smooths all of it; from 0.4 on it stands in
    /// puddles on what is level.
    wetness: f32 = 0,
    /// Rubbed bare where the surface sticks out.
    edge_wear: f32 = 0,

    /// Linear RGB, each.
    dirt_color: math.Vec = .{ 0.08, 0.06, 0.04, 1 },
    dust_color: math.Vec = .{ 0.42, 0.37, 0.30, 1 },
    moss_color: math.Vec = .{ 0.06, 0.10, 0.02, 1 },
    snow_color: math.Vec = .{ 0.80, 0.84, 0.90, 1 },
    edge_color: math.Vec = .{ 0.45, 0.43, 0.40, 1 },
    /// 1: what the edges are rubbed down to is metal.
    edge_metallic: f32 = 0,

    /// How wide the patches are it comes in, in metres.
    patch_size: f32 = 1.5,
    /// Where somebody painted it: PNG or JPEG under `assets/`, over the mesh's
    /// own texture layout. Red is dirt and dust, green moss and snow, blue
    /// water, alpha bare edges; black takes it away. Empty: everywhere.
    mask_texture: [texture_path_capacity]u8 = @splat(0),
    mask_texture_len: u8 = 0,
    /// The mesh's own vertex colours are the mask, the same four.
    vertex_mask: bool = false,
    /// It moves: the patches stay on it and not where it was.
    moves: bool = false,

    pub fn setMaskTexture(self: *SurfaceWear, path: []const u8) void {
        const length = @min(path.len, texture_path_capacity - 1);
        @memcpy(self.mask_texture[0..length], path[0..length]);
        self.mask_texture[length] = 0;
        self.mask_texture_len = @intCast(length);
    }

    pub fn getMaskTexture(self: *const SurfaceWear) []const u8 {
        return self.mask_texture[0..self.mask_texture_len];
    }

    /// Whether any of it is on the surface.
    pub fn any(self: *const SurfaceWear) bool {
        return @max(self.dirt, self.dust, self.moss, self.snow, self.wetness, self.edge_wear) > 0;
    }
};

fn amount(comptime name: []const u8, comptime display_name: []const u8, comptime tooltip: []const u8) FieldDescriptor {
    return .{ .name = name, .display_name = display_name, .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .tooltip = tooltip };
}

fn color(comptime name: []const u8, comptime display_name: []const u8) FieldDescriptor {
    return .{ .name = name, .display_name = display_name, .field_type = .color, .presentation = true, .section = "Colours", .tooltip = "Linear RGB." };
}

pub const fields = [_]FieldDescriptor{
    amount("dirt", "Dirt", "In hollows and joints first, and in runs down a wall. Rust, with a Dirt Color of rust."),
    amount("dust", "Dust", "A veil on what faces up."),
    amount("moss", "Moss", "In patches where water stays, never on what faces down."),
    amount("snow", "Snow", "On what faces up, the low places first."),
    amount("wetness", "Wetness", "Dark and shiny; from 0.4 on water stands in puddles on what is level."),
    amount("edge_wear", "Edge Wear", "Rubbed bare where the surface sticks out."),
    color("dirt_color", "Dirt Color"),
    color("dust_color", "Dust Color"),
    color("moss_color", "Moss Color"),
    color("snow_color", "Snow Color"),
    color("edge_color", "Edge Color"),
    .{ .name = "edge_metallic", .display_name = "Edge Metallic", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .presentation = true, .section = "Colours", .tooltip = "1: the bare edges are metal." },
    .{ .name = "patch_size", .display_name = "Patch Size", .field_type = .float, .min = 0.01, .max = 1000.0, .speed = 0.05, .presentation = true, .section = "Where", .tooltip = "How wide the patches are it comes in, in metres." },
    .{ .name = "mask_texture", .display_name = "Mask Texture", .field_type = .string, .len_field = "mask_texture_len", .presentation = true, .section = "Where", .tooltip = "PNG or JPEG under assets/ painted over the mesh's texture layout: red dirt and dust, green moss and snow, blue water, alpha edges; black takes it away. Empty = everywhere." },
    .{ .name = "vertex_mask", .display_name = "Vertex Mask", .field_type = .bool, .presentation = true, .section = "Where", .tooltip = "The mesh's own vertex colours are the mask, the same four." },
    .{ .name = "moves", .display_name = "Moves", .field_type = .bool, .presentation = true, .section = "Where", .tooltip = "For what moves or bends: the patches stay on it, and on a character's skin." },
};

pub const meta = component_meta.describe(SurfaceWear, .{
    .name = "SurfaceWear",
    .category = "Rendering",
    .description = "Dirt, dust, moss, snow, wetness and bare edges on its mesh or, without one, on all its children's.",
}, &fields);

test {
    _ = @import("surface_wear_tests.zig");
}
