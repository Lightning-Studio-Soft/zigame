//! `TerrainMaterials` and `TerrainScatter` as data: their defaults, their
//! limits, and that a terrain with neither is the terrain it was.
const std = @import("std");
const terrain_materials = @import("terrain_materials.zig");
const terrain_scatter = @import("terrain_scatter.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "terrain_materials: a row is the ground everywhere until it is told where, and at most eight fit" {
    var materials = terrain_materials.TerrainMaterials{};
    try expectEqual(@as(usize, 0), materials.rows().len);
    for (0..terrain_materials.max_materials) |_| try expect(materials.add(.{}) != null);
    try expect(materials.add(.{}) == null);
    const row = materials.rows()[0];
    try expectEqualStrings("ground", row.getMaterial());
    try expectEqualStrings("", row.getMask());
    try expect(row.slope_min == 0 and row.slope_max == 90);
    try expect(row.height_min <= terrain_materials.lowest and row.height_max >= terrain_materials.highest);
    try expectEqual(@as(usize, 10), terrain_materials.material_fields.len);
    try expectEqual(@as(usize, 1), terrain_materials.meta.rows.len);
}

test "terrain_scatter: a rule grows nothing solid unless asked, names are cut to fit, and at most eight fit" {
    var growth = terrain_scatter.TerrainScatter{};
    var rule = terrain_scatter.ScatterRule{};
    rule.setMesh("sphere");
    rule.setMaterial("#7d8287");
    const long: [200]u8 = @splat('a');
    rule.setMask(&long);
    try expectEqualStrings("sphere", rule.getMesh());
    try expectEqualStrings("#7d8287", rule.getMaterial());
    try expectEqual(@as(usize, terrain_scatter.path_capacity - 1), rule.getMask().len);
    try expect(rule.on_material == -1);
    for (0..terrain_scatter.max_rules) |_| try expect(growth.add(rule) != null);
    try expect(growth.add(rule) == null);
    try expect(rule.solid == .none and rule.trunk_width == 0.4);
    try expectEqual(@as(usize, 20), terrain_scatter.rule_fields.len);
    // Both came after the first release: a file, and a digest it was played against,
    // say nothing of them until they are used. What stops a body is no mere look.
    for (terrain_scatter.rule_fields[18..], [_][]const u8{ "solid", "trunk_width" }) |field, name| {
        try expectEqualStrings(name, field.name);
        try expect(field.omit_default and field.since.len > 0 and !field.presentation);
    }
}
