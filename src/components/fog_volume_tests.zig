//! `FogVolume`: its fields are only for the eye, so a scene's digest never
//! sees them, and their defaults make fog one can see.
const std = @import("std");
const fog_volume = @import("fog_volume.zig");

test "every field of a fog volume is presentation, and a new one is visible fog" {
    for (fog_volume.fields) |field| try std.testing.expect(field.presentation);
    const volume = fog_volume.FogVolume{};
    try std.testing.expect(volume.density > 0);
    for (0..3) |axis| try std.testing.expect(volume.size[axis] > 0);
}
