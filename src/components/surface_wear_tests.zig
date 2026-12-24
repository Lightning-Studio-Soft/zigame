//! `SurfaceWear`'s own parts: when there is any of it, and where it is painted.
const std = @import("std");
const surface_wear = @import("surface_wear.zig");

const testing = std.testing;
const SurfaceWear = surface_wear.SurfaceWear;

test "a surface wears nothing until one of its numbers says so" {
    var worn = SurfaceWear{};
    try testing.expect(!worn.any());
    inline for (.{ "dirt", "dust", "moss", "snow", "wetness", "edge_wear" }) |name| {
        @field(worn, name) = 0.01;
        try testing.expect(worn.any());
        @field(worn, name) = 0;
    }
    // A color, a mask and a size of patches put nothing on it.
    worn.patch_size = 9;
    worn.vertex_mask = true;
    worn.setMaskTexture("assets/mask.png");
    try testing.expect(!worn.any());
    try testing.expectEqualStrings("assets/mask.png", worn.getMaskTexture());
}

test "every field of a wear is only drawn, so none is in a state digest" {
    for (surface_wear.fields) |field| try testing.expect(field.presentation);
}
