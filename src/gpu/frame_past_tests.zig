//! A picture asked for between two of a window's frames changes neither
//! (`frame_past.zig`).
const std = @import("std");
const frame_past = @import("frame_past.zig");
const world_renderer = @import("world_renderer.zig");

test "frame past: every field is one the renderer has, of the same type" {
    inline for (@typeInfo(frame_past.FramePast).@"struct".field_names) |name| {
        try std.testing.expect(@FieldType(frame_past.FramePast, name) == @FieldType(world_renderer.WorldRenderer, name));
    }
}
