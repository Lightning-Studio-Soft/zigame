//! One model drawn at the local transforms in a binary placement file.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");

pub const ModelScatter = struct {
    mesh: [256]u8 = @splat(0),
    mesh_len: u8 = 0,
    places: [256]u8 = @splat(0),
    places_len: u8 = 0,
    draw_distance: f32 = 500,
    cast_shadows: bool = true,
    solid: bool = false,

    /// The model, optionally one named part.
    pub fn getMesh(self: *const ModelScatter) []const u8 {
        return self.mesh[0..self.mesh_len];
    }

    pub fn setPlaces(self: *ModelScatter, path: []const u8) void {
        const length = @min(path.len, std.math.maxInt(u8));
        self.places = @splat(0);
        @memcpy(self.places[0..length], path[0..length]);
        self.places_len = @intCast(length);
    }

    /// The file of local transforms.
    pub fn getPlaces(self: *const ModelScatter) []const u8 {
        return self.places[0..self.places_len];
    }
};

pub const fields = [_]component_meta.FieldDescriptor{
    .{ .name = "mesh", .display_name = "Mesh", .field_type = .string, .len_field = "mesh_len", .tooltip = "A glTF model under assets/, optionally #Node. A Material beside this overrides its materials." },
    .{ .name = "places", .display_name = "Places", .field_type = .string, .len_field = "places_len", .tooltip = "A .places file under assets/, each place in it relative to this entity. Empty: Place by hand makes one." },
    .{ .name = "draw_distance", .display_name = "Draw Distance", .field_type = .float, .min = 1, .max = 20000, .speed = 1, .presentation = true, .tooltip = "Metres from the eye. Copies thin over the last 18%." },
    .{ .name = "cast_shadows", .display_name = "Cast Shadows", .field_type = .bool, .presentation = true, .tooltip = "Nearby copies throw shadows." },
    .{ .name = "solid", .display_name = "Solid", .field_type = .bool, .tooltip = "Bodies, characters and rays meet every copy, by a simpler shape of the model." },
};

pub const meta = component_meta.describe(ModelScatter, .{
    .name = "ModelScatter",
    .category = "Rendering",
    .description = "Many copies of one model from a file of places. No terrain needed.",
}, &fields);
