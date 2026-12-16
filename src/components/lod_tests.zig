//! `Lod` without a device: which mesh a distance picks, and the descriptors.
const std = @import("std");
const lod_mod = @import("lod.zig");

const Lod = lod_mod.Lod;

test "Lod defaults: two empty levels at 20 and 50 m, never hidden" {
    const lod = Lod{};
    try std.testing.expectEqualStrings("", lod.getMesh1());
    try std.testing.expectEqualStrings("", lod.getMesh2());
    try std.testing.expectEqual(@as(f32, 20), lod.distance1);
    try std.testing.expectEqual(@as(f32, 50), lod.distance2);
    try std.testing.expectEqual(@as(f32, 0), lod.cull_distance);
    // With nothing set, every distance draws the MeshRenderer's own mesh.
    try std.testing.expectEqualStrings("sphere", lod.choose("sphere", 1000) orelse "hidden");
}

test "Lod picks the mesh by distance, skips an empty level, and hides past the cull distance" {
    var lod = Lod{ .distance1 = 10, .distance2 = 30, .cull_distance = 60 };
    lod.setMesh1("cube");
    lod.setMesh2("assets/tree.glb#Low");
    try std.testing.expectEqualStrings("sphere", lod.choose("sphere", 5) orelse "hidden");
    try std.testing.expectEqualStrings("cube", lod.choose("sphere", 10) orelse "hidden");
    try std.testing.expectEqualStrings("assets/tree.glb#Low", lod.choose("sphere", 45) orelse "hidden");
    try std.testing.expectEqual(@as(?[]const u8, null), lod.choose("sphere", 60));
    // An empty second level keeps the first.
    lod.setMesh2("");
    try std.testing.expectEqualStrings("cube", lod.choose("sphere", 45) orelse "hidden");
    // A NaN distance (a broken camera) shows the full mesh.
    try std.testing.expectEqualStrings("sphere", lod.choose("sphere", std.math.nan(f32)) orelse "hidden");
}

test "Lod describes five fields" {
    try std.testing.expectEqual(@as(usize, 5), lod_mod.fields.len);
    try std.testing.expectEqualStrings("Lod", lod_mod.meta.name);
}
