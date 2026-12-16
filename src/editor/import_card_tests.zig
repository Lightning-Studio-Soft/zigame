const std = @import("std");
const import_card = @import("import_card.zig");
const import_settings = @import("../assets/import_settings.zig");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");

const World = world_mod.World;
const allocator = std.testing.allocator;

fn openWorld() !World {
    return World.init(allocator);
}

test "the card finds the model an entity was imported as" {
    var world = try openWorld();
    defer world.deinit();
    const entity = try world.createNamedEntity("Fox");
    var renderer = components.MeshRenderer{};
    renderer.setMesh("assets/models/fox.glb");
    try world.setComponent(entity, components.MeshRenderer, renderer);

    const asset = import_card.assetOf(&world, entity) orelse return error.NoAsset;
    try std.testing.expectEqualStrings("assets/models/fox.glb", asset.path);
    try std.testing.expectEqual(import_card.Kind.model, asset.kind);
    try std.testing.expectEqualStrings("MeshRenderer", asset.component);
    try std.testing.expectEqualStrings("fox.glb", asset.name());
}

test "a built-in mesh is not an asset, so no card is drawn for a plain cube" {
    var world = try openWorld();
    defer world.deinit();
    const entity = try world.createNamedEntity("Cube");
    var renderer = components.MeshRenderer{};
    renderer.setMesh("cube");
    try world.setComponent(entity, components.MeshRenderer, renderer);
    try std.testing.expect(import_card.assetOf(&world, entity) == null);
}

test "the picture on a material, on a sprite and on a plane all reach the card" {
    var world = try openWorld();
    defer world.deinit();

    const surface = try world.createNamedEntity("Wall");
    var renderer = components.MeshRenderer{};
    renderer.setMesh("cube");
    try world.setComponent(surface, components.MeshRenderer, renderer);
    var material = components.MaterialComponent{};
    material.setBaseColorTexture("assets/textures/crate.png");
    try world.setComponent(surface, components.MaterialComponent, material);
    const on_material = import_card.assetOf(&world, surface) orelse return error.NoAsset;
    try std.testing.expectEqualStrings("assets/textures/crate.png", on_material.path);
    try std.testing.expectEqual(import_card.Kind.texture, on_material.kind);

    // The plane an imported picture becomes in a 3-D scene names the texture in
    // `MeshRenderer.material` (`ops.importTexture`), which is not a material
    // FILE and must still reach the card.
    const plane = try world.createNamedEntity("Tile");
    var plane_renderer = components.MeshRenderer{};
    plane_renderer.setMesh("plane");
    plane_renderer.setMaterial("assets/textures/tile.png");
    try world.setComponent(plane, components.MeshRenderer, plane_renderer);
    const on_plane = import_card.assetOf(&world, plane) orelse return error.NoAsset;
    try std.testing.expectEqualStrings("assets/textures/tile.png", on_plane.path);
    try std.testing.expectEqual(import_card.Kind.texture, on_plane.kind);

    // …and a material FILE is not an import at all: it is authored JSON with no
    // sidecar of its own.
    var file_renderer = components.MeshRenderer{};
    file_renderer.setMesh("cube");
    file_renderer.setMaterial("assets/materials/wood.json");
    const wooden = try world.createNamedEntity("Crate");
    try world.setComponent(wooden, components.MeshRenderer, file_renderer);
    try std.testing.expect(import_card.assetOf(&world, wooden) == null);

    const sprite_entity = try world.createNamedEntity("Coin");
    var sprite = components.Sprite{};
    sprite.setTexture("assets/textures/coin.png");
    try world.setComponent(sprite_entity, components.Sprite, sprite);
    const on_sprite = import_card.assetOf(&world, sprite_entity) orelse return error.NoAsset;
    try std.testing.expectEqualStrings("assets/textures/coin.png", on_sprite.path);
    try std.testing.expectEqualStrings("Sprite", on_sprite.component);
}

test "an AudioSource's clip is the card's asset" {
    var world = try openWorld();
    defer world.deinit();
    const entity = try world.createNamedEntity("Speaker");
    var source = components.AudioSource{};
    source.setClip("assets/sounds/coin.wav");
    try world.setComponent(entity, components.AudioSource, source);

    const asset = import_card.assetOf(&world, entity) orelse return error.NoAsset;
    try std.testing.expectEqual(import_card.Kind.sound, asset.kind);
    try std.testing.expectEqualStrings("coin.wav", asset.name());
}

test "each kind draws its own keys, and a font draws none" {
    try std.testing.expectEqual(@as(usize, 6), import_card.fieldsFor(.texture).len);
    try std.testing.expectEqual(@as(usize, 5), import_card.fieldsFor(.model).len);
    try std.testing.expectEqual(@as(usize, 3), import_card.fieldsFor(.sound).len);
    try std.testing.expectEqual(@as(usize, 0), import_card.fieldsFor(.font).len);
    // Every key of the format is reachable from some kind: a field the card
    // cannot draw is a field a person cannot edit.
    var seen: std.EnumSet(import_card.Field) = .empty;
    for ([_]import_card.Kind{ .texture, .model, .sound }) |kind| {
        for (import_card.fieldsFor(kind)) |field| seen.insert(field);
    }
    try std.testing.expectEqual(@typeInfo(import_card.Field).@"enum".field_names.len, seen.count());
}

/// `std.ascii.indexOfIgnoreCase` is gone on this Zig (the toolchain skill's
/// table); the window loop over `eqlIgnoreCase` is the replacement.
fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var start: usize = 0;
    while (start + needle.len <= haystack.len) : (start += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[start..][0..needle.len], needle)) return true;
    }
    return false;
}

test "every row of the card is a key the loader acts on, and its tooltip says what it does" {
    // The model and sound keys used to be drawn quiet with "Not honoured by the
    // loader yet" — the format was ahead of the code. The loader, the physics
    // and the mixer now act on all of them (docs/ASSETS.md → "Import
    // settings"), so no row may still apologise.
    inline for (@typeInfo(import_card.Field).@"enum".field_names) |name| {
        const field = @field(import_card.Field, name);
        const tooltip = field.tooltip();
        try std.testing.expect(tooltip.len > 0);
        try std.testing.expect(!containsIgnoreCase(tooltip, "not honoured"));
        try std.testing.expect(!containsIgnoreCase(tooltip, " yet"));
    }
    // The model and sound rows name what they do to the thing on screen.
    try std.testing.expect(std.mem.indexOf(u8, import_card.Field.scale.tooltip(), "collider") != null);
    try std.testing.expect(std.mem.indexOf(u8, import_card.Field.up_axis.tooltip(), "Z-up") != null);
    try std.testing.expect(std.mem.indexOf(u8, import_card.Field.merge.tooltip(), "one mesh") != null);
    try std.testing.expect(std.mem.indexOf(u8, import_card.Field.loop_start.tooltip(), "loop") != null);
    try std.testing.expect(std.mem.indexOf(u8, import_card.Field.normalize.tooltip(), "peak") != null);
}

test "the caption names the file and the value, not the entity" {
    var buffer: [import_card.max_caption_len]u8 = @splat(0);
    try std.testing.expectEqualStrings(
        "Set crate.png filter to nearest",
        import_card.captionFor(&buffer, "assets/textures/crate.png", .filter, "nearest"),
    );
    try std.testing.expectEqualStrings(
        "Set fox.glb up axis to z",
        import_card.captionFor(&buffer, "assets/models/fox.glb", .up_axis, "z"),
    );
}

test "an edit key is per file and per field, so a retyped number is one checkpoint" {
    const first = import_card.editKey("assets/textures/crate.png", .filter);
    try std.testing.expectEqual(first, import_card.editKey("assets/textures/crate.png", .filter));
    try std.testing.expect(first != import_card.editKey("assets/textures/crate.png", .mipmaps));
    try std.testing.expect(first != import_card.editKey("assets/textures/tile.png", .filter));
}

test "the grid shown is the explicit one; auto and none both read as zero" {
    try std.testing.expectEqual(@as(u32, 0), import_card.gridOf(.{}).columns);
    try std.testing.expectEqual(@as(u32, 0), import_card.gridOf(.{ .sprite_sheet = .auto }).columns);
    const explicit = import_card.gridOf(.{ .sprite_sheet = .{ .grid = .{ .columns = 4, .rows = 2 } } });
    try std.testing.expectEqual(@as(u32, 4), explicit.columns);
    try std.testing.expectEqual(@as(u32, 2), explicit.rows);

    // Typing a zero into either lane clears the sheet, which is how a person
    // undoes a wrong detection.
    try std.testing.expectEqual(import_settings.SpriteSheet.none, import_card.sheetFor(0, 2));
    try std.testing.expectEqual(import_settings.SpriteSheet.none, import_card.sheetFor(4, 0));
    const set = import_card.sheetFor(4, 2);
    try std.testing.expectEqual(@as(u32, 4), set.grid.columns);
}
