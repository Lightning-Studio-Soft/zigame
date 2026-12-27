//! Optional <model>.creature.json. Its coordinates are in rest-space metres.
const std = @import("std");
const space = @import("space.zig");
const Point = space.Point;
pub const suffix = ".creature.json";
pub const max_bytes = 64 * 1024;
pub const schema = @embedFile("creature.schema.json");

pub const Limits = struct {
    hole_mm: f64 = 12,
    fold_deg: f64 = 165,
    long_edge_x: f64 = 8,
    uv_overlap_pct: f64 = 0.5,
    uv_thin_x: f64 = 2.6,
    weight_off: f64 = 0.02,
    crease_deg: f64 = 50,
    crease_mm: f64 = 12,
    bald_mm: f64 = 1,
    bald_cm2: f64 = 0.30,
    jump: f64 = 2,
    jump_cm2: f64 = 1,
    part_deg: f64 = 110,
    part_cm: f64 = 4,
    seam_mm: f64 = 6,
    seam_deg: f64 = 40,
    seam_color: f64 = 0.10,
    into_skin_pct: f64 = 1,
    eye_hair_pct: f64 = 2,
    shape_off_pct: f64 = 25,
};
pub const Region = struct {
    name: []const u8,
    at: Point,
    reach: Point,
    both: bool = true,
    pub fn contains(self: Region, point: Point) bool {
        var distance: f64 = 0;
        for (0..3) |axis| {
            const coordinate = if (axis == 0 and self.both) @abs(point[axis]) else point[axis];
            const diff = (coordinate - self.at[axis]) / self.reach[axis];
            distance += diff * diff;
        }
        return distance < 1;
    }
};
pub const Drawing = struct {
    @"eye height / head width": ?f64 = null,
    @"distance between eyes / head width": ?f64 = null,
    @"eyes above the chin / head height": ?f64 = null,
    @"head height / whole height": ?f64 = null,
    @"nose width / head width": ?f64 = null,
};
pub const Config = struct {
    part: []const u8 = "",
    shape: []const u8 = "",
    color: []const u8 = "",
    long: ?f64 = null,
    bare: []const Region = &.{},
    drawing: Drawing = .{},
    limits: Limits = .{},
};
pub fn parse(arena: std.mem.Allocator, bytes: []const u8) !Config {
    if (bytes.len > max_bytes) return error.DeclarationsTooLarge;
    const config = try std.json.parseFromSliceLeaky(Config, arena, bytes, .{});
    if (config.bare.len > 128) return error.TooManyPlaces;
    for (config.bare) |region| {
        if (std.mem.trim(u8, region.name, " \t\r\n").len == 0 or region.name.len > 256) return error.InvalidPlaceName;
        for (region.at, region.reach) |center, radius| {
            if (!std.math.isFinite(center) or !(radius > 0 and std.math.isFinite(radius))) return error.InvalidPlace;
        }
        if (region.both and region.at[0] < 0) return error.MirroredPlaceNeedsPositiveX;
    }
    if (config.long) |length| if (!(length > 0 and length <= 10)) return error.InvalidFurLength;
    inline for (@typeInfo(Drawing).@"struct".field_names) |field| if (@field(config.drawing, field)) |value| {
        if (!(value > 0 and std.math.isFinite(value))) return error.InvalidDrawing;
    };
    inline for (@typeInfo(Limits).@"struct".field_names) |field| {
        const value = @field(config.limits, field);
        if (!std.math.isFinite(value) or value < 0) return error.InvalidLimit;
    }
    if (config.limits.crease_deg > config.limits.fold_deg or config.limits.fold_deg > 180 or config.limits.part_deg > 180 or config.limits.seam_deg > 180) return error.InvalidAngle;
    for ([_][]const u8{ config.shape, config.color }) |path| if (path.len != 0 and !@import("../assets/fur_map.zig").validPath(path)) return error.InvalidFurMapPath;
    return config;
}
