/// Tests for built-in components.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const components = @import("mod.zig");
const world_journal = @import("../ecs/world_journal.zig");
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;

test "registerBuiltins succeeds" {
    var reg = ComponentRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try components.registerBuiltins(&reg);
    try std.testing.expectEqual(@as(usize, 126), reg.count());
}

/// What a scene, a script or a project's own code could name in 1.0.0.
const first_names = "Transform MeshRenderer Camera Light Tag Script Spinner RigidBody Collider AudioSource AudioListener Label " ++
    "CharacterBody Material Animator ParticleEmitter Sprite Tilemap PostProcess Variables Timer Lifetime Trigger Collectible Mover " ++
    "FollowCamera Health Damage Hitbox Spawner Projectile Shooter Checkpoint Respawn Door Switch SceneLoader SpriteAnimator Music " ++
    "PlayerController Persist SaveTrigger Panel Bar Image Button Text Screen Screens SaveSlots Prefab Environment SubScenes Joint " ++
    "Buoyancy Vehicle ReverbZone AudioOcclusion BlendTree FootIk Morph Lod Decal Light2D SpriteLighting Terrain Water " ++
    "ReflectionProbe Occluder Planet TerrainVolume Outline FaceShading HitFlash PlayerSlot Fighter FightStage FightCamera " ++
    "ActiveRagdoll Grab Breakable Rope ImpactSound FloatingOrigin Crowd CrowdWaves Replicated Levels LevelSelect Setting Credits " ++
    "BoneAttachment Cloth ClothCollider";

test "the components 1.0.0 had come first, in the order they had: a newer one goes at the end, and makes way for a project's own" {
    var names = std.mem.tokenizeScalar(u8, first_names, ' ');
    var count: usize = 0;
    while (names.next()) |name| : (count += 1) try std.testing.expectEqualStrings(name, components.builtin_metas[count].name);
    try std.testing.expectEqual(count, components.first_release_count);
}

/// Whether a descriptor of `meta` names this byte.
fn isNamed(meta: *const component_meta.ComponentMeta, byte: usize) bool {
    for (meta.fields) |*field| {
        if (byte >= field.offset and byte < field.offset + field.size) return true;
        if (field.len_offset == byte) return true;
    }
    for (meta.rows) |*rows| {
        if (byte >= rows.offset and byte < rows.offset + rows.stride * rows.capacity) return true;
        if (byte == rows.count_offset) return true;
    }
    return false;
}

test "whatever a component keeps beside its settings goes back when a change is taken back" {
    const allocator = std.testing.allocator;
    for (&components.builtin_metas) |*meta| {
        const before = meta.default_bytes orelse continue;
        const after = try allocator.alignedAlloc(u8, .@"16", meta.size);
        defer allocator.free(after);
        const now = try allocator.alignedAlloc(u8, .@"16", meta.size);
        defer allocator.free(now);
        // Every byte no descriptor names, as if a handler had written it.
        for (after, before, 0..) |*byte, was, at| byte.* = if (isNamed(meta, at)) was else ~was;
        @memcpy(now, after);
        world_journal.shiftComponent(meta, now.ptr, after, before, .if_unchanged);
        for (now, before, 0..) |byte, was, at| {
            if (byte == was) continue;
            std.debug.print("{s}: byte {d} stays as the change made it\n", .{ meta.name, at });
            return error.TestUnexpectedResult;
        }
    }
}

test "MeshRenderer get/set mesh" {
    var mr = components.MeshRenderer{};
    mr.setMesh("cube");
    try std.testing.expectEqualStrings("cube", mr.getMesh());
}

test "MeshRenderer get/set material" {
    var mr = components.MeshRenderer{};
    mr.setMaterial("default_pbr");
    try std.testing.expectEqualStrings("default_pbr", mr.getMaterial());
}

test "CameraComponent defaults" {
    const cam = components.CameraComponent{};
    try std.testing.expectEqual(components.ProjectionMode.perspective, cam.mode);
    try std.testing.expectEqual(@as(f32, 60.0), cam.fov);
    try std.testing.expect(cam.active);
}

test "LightComponent defaults" {
    const light = components.LightComponent{};
    try std.testing.expectEqual(components.LightKind.directional, light.kind);
    try std.testing.expectEqual(@as(f32, 1.0), light.intensity);
    try std.testing.expect(light.cast_shadows);
}

test "Tag init and slice" {
    const tag = components.Tag.init("player");
    try std.testing.expectEqualStrings("player", tag.slice());
}

test "ScriptComponent path" {
    var sc = components.ScriptComponent{};
    sc.setPath("scripts/player.lua");
    try std.testing.expectEqualStrings("scripts/player.lua", sc.getPath());
    try std.testing.expect(sc.enabled);
}

test "transform_meta has correct fields" {
    try std.testing.expectEqualStrings("Transform", components.transform_meta.name);
    try std.testing.expectEqual(@as(usize, 3), components.transform_meta.fields.len);
}

test "all metas have valid type_ids, layouts and defaults" {
    var reg = ComponentRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try components.registerBuiltins(&reg);

    for (reg.allMetas()) |m| {
        try std.testing.expect(m.type_id != 0);
        try std.testing.expect(m.size > 0);
        // Every component exposes SOMETHING: fields, row tables, or both
        // (`Variables` is only a row table).
        try std.testing.expect(m.fields.len > 0 or m.rows.len > 0);
        try std.testing.expectEqual(m.size, m.default_bytes.?.len);
        for (m.rows) |table| {
            try std.testing.expect(table.stride > 0);
            try std.testing.expect(table.capacity > 0);
            try std.testing.expect(table.fields.len > 0);
            try std.testing.expect(table.offset + table.stride * table.capacity <= m.size);
            try std.testing.expect(table.count_offset < m.size);
            try std.testing.expectEqual(table.stride, table.default_row.len);
            for (table.fields) |field| {
                try std.testing.expect(field.size > 0);
                try std.testing.expect(field.offset + field.size <= table.stride);
            }
        }
        for (m.fields) |field| {
            try std.testing.expect(field.size > 0);
            try std.testing.expect(field.offset + field.size <= m.size);
            switch (field.field_type) {
                .string => try std.testing.expect(field.capacity == field.size),
                .enum_field => try std.testing.expect(field.enum_names.len > 0),
                .vec2, .vec3, .vec4, .color => try std.testing.expectEqual(@as(usize, 16), field.size),
                else => {},
            }
        }
    }
}

test "builtin field names are unique per component" {
    for (components.builtin_metas) |m| {
        for (m.fields, 0..) |field, index| {
            for (m.fields[index + 1 ..]) |other| {
                try std.testing.expect(!std.mem.eql(u8, field.name, other.name));
            }
        }
    }
}

test "isPrimitiveMesh" {
    try std.testing.expect(components.mesh_renderer_mod.isPrimitiveMesh("cube"));
    try std.testing.expect(components.mesh_renderer_mod.isPrimitiveMesh("torus"));
    try std.testing.expect(!components.mesh_renderer_mod.isPrimitiveMesh("Cube"));
    try std.testing.expect(!components.mesh_renderer_mod.isPrimitiveMesh(""));
}
