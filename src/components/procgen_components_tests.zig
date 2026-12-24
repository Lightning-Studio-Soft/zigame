//! `Planet` and `TerrainVolume` without a device: defaults, descriptors, the
//! fixed strings, and that both are registered and round-trip through the
//! registry like any component (docs/PROCGEN.md).
const std = @import("std");
const planet_mod = @import("planet.zig");
const volume_mod = @import("terrain_volume.zig");
const components = @import("mod.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "Planet defaults: 200 m, seed 1, 20 m of relief, 16-cell chunks at 5 levels, the ground preset, collision on" {
    var planet = planet_mod.Planet{};
    try expectEqual(@as(f32, 200), planet.radius);
    try expectEqual(@as(i32, 1), planet.seed);
    try expectEqual(@as(f32, 20), planet.max_height);
    try expectEqual(@as(u32, 16), planet.resolution);
    try expectEqual(@as(u32, 5), planet.detail);
    try expectEqual(@as(usize, 0), planet.getGraph().len);
    try expectEqual(@as(usize, 0), planet.getEdits().len);
    try std.testing.expectEqualStrings("ground", planet.getMaterial());
    try expect(planet.collision and planet.cast_shadows and planet.receive_shadows);
    try expect(!planet.seamless);
    try expectEqual(@as(usize, 14), planet_mod.fields.len);

    planet.setGraph("assets/mars.gen.json");
    planet.setEdits("assets/mars.edits.json");
    planet.setMaterial("#886644");
    try std.testing.expectEqualStrings("assets/mars.gen.json", planet.getGraph());
    try std.testing.expectEqualStrings("assets/mars.edits.json", planet.getEdits());
    try std.testing.expectEqualStrings("#886644", planet.getMaterial());
    // A path longer than the buffer is cut, never overrun.
    const long: [200]u8 = @splat('x');
    planet.setGraph(&long);
    try expectEqual(planet_mod.max_path_len - 1, planet.getGraph().len);
}

test "TerrainVolume defaults: a 96 x 32 x 96 box, 8 m of relief, 4 levels" {
    const volume = volume_mod.TerrainVolume{};
    try expectEqual(@as(f32, 96), volume.size[0]);
    try expectEqual(@as(f32, 32), volume.size[1]);
    try expectEqual(@as(f32, 8), volume.max_height);
    try expectEqual(@as(u32, 4), volume.detail);
    try std.testing.expectEqualStrings("ground", volume.getMaterial());
    try expect(!volume.seamless and !volume.cuts_terrain);
    try expectEqual(@as(usize, 15), volume_mod.fields.len);
}

test "how the levels of a world meet is draw-only, and nothing else of it is" {
    for ([_][]const @import("../ecs/component_meta.zig").FieldDescriptor{ components.planet_meta.fields, components.terrain_volume_meta.fields }) |fields| {
        for (fields) |field| try expectEqual(std.mem.eql(u8, field.name, "seamless"), field.presentation);
    }
}

test "both are registered after the built-ins that came before them" {
    var registry = ComponentRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const planet_meta = registry.getMetaByName("Planet") orelse return error.TestUnexpectedResult;
    const volume_meta = registry.getMetaByName("TerrainVolume") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Rendering", planet_meta.category);
    try std.testing.expectEqualStrings("Rendering", volume_meta.category);
    // After every component that came before them (AGENTS.md): a scene file's
    // component order is registration order, and existing files must not
    // move. Other streams append after them, so this is order, not position.
    const occluder = indexOf("Occluder").?;
    const planet = indexOf("Planet").?;
    try std.testing.expect(occluder < planet);
    try std.testing.expectEqual(planet + 1, indexOf("TerrainVolume").?);
}

fn indexOf(name: []const u8) ?usize {
    for (components.builtin_metas, 0..) |meta, index| {
        if (std.mem.eql(u8, meta.name, name)) return index;
    }
    return null;
}
