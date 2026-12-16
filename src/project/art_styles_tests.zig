//! The art styles as data (docs/RENDERING.md → "Art styles"): each style
//! applied to a template's scene writes the fields it owns and nothing else,
//! re-applying a style after another restores the first exactly, `none` gives
//! the template back, and the rules for what takes an outline hold.
const std = @import("std");
const art_styles = @import("art_styles.zig");
const templates = @import("templates.zig");
const template_test_support = @import("template_test_support.zig");
const rendering_settings = @import("rendering_settings.zig");
const serialization = @import("../scene/serialization.zig");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The templates every property is held on: a 3D platformer, a 3D sandbox
/// and a 2D game with sprites.
const template_names = [_][]const u8{ "platformer", "sandbox3d", "top_down_2d" };

const Loaded = struct {
    registry: template_test_support.TemplateRegistry,
    world: World,

    fn init(name: []const u8) !Loaded {
        const template = templates.find(name) orelse return error.NoSuchTemplate;
        var registry = try template_test_support.TemplateRegistry.init(allocator, template.name);
        errdefer registry.deinit();
        var world = World.init(allocator);
        errdefer world.deinit();
        try serialization.worldFromJson(allocator, &world, registry.registry(), templates.sceneOf(template).?);
        return .{ .registry = registry, .world = world };
    }

    fn deinit(self: *Loaded) void {
        self.world.deinit();
        self.registry.deinit();
    }

    fn json(self: *const Loaded) ![]u8 {
        return serialization.worldToJson(allocator, &self.world, self.registry.registry());
    }

    fn apply(self: *Loaded, choice: art_styles.Choice) !art_styles.Report {
        var report = art_styles.Report{};
        errdefer report.deinit(allocator);
        try art_styles.applyToWorld(allocator, &self.world, choice, null, &report);
        return report;
    }
};

fn every() [art_styles.looks.len + 1]art_styles.Choice {
    var choices: [art_styles.looks.len + 1]art_styles.Choice = undefined;
    for (art_styles.looks, 0..) |entry, index| choices[index] = .{ .style = entry.style.? };
    choices[choices.len - 1] = .none;
    return choices;
}

/// The owned field names of a component, or an empty list.
fn ownedOf(name: []const u8) []const []const u8 {
    if (std.mem.eql(u8, name, "Material")) return &art_styles.surface_fields;
    if (std.mem.eql(u8, name, "Outline")) return &art_styles.ink_fields;
    if (std.mem.eql(u8, name, "PostProcess")) return &art_styles.post_fields;
    if (std.mem.eql(u8, name, "Sprite") or std.mem.eql(u8, name, "Tilemap")) return &.{"filter"};
    return &.{};
}

/// A component's JSON object with its owned fields taken out: what a style
/// must never change.
fn unowned(meta: *const component_meta.ComponentMeta, ptr: [*]const u8) !std.json.Parsed(std.json.Value) {
    const text = try serialization.componentToJson(allocator, meta, ptr);
    defer allocator.free(text);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    errdefer parsed.deinit();
    for (ownedOf(meta.name)) |field| _ = parsed.value.object.orderedRemove(field);
    return parsed;
}

fn sameJson(left: std.json.Value, right: std.json.Value) !bool {
    const left_text = try std.json.Stringify.valueAlloc(allocator, left, .{});
    defer allocator.free(left_text);
    const right_text = try std.json.Stringify.valueAlloc(allocator, right, .{});
    defer allocator.free(right_text);
    return std.mem.eql(u8, left_text, right_text);
}

test "each style applied to a template scene writes the fields it owns and nothing else" {
    for (template_names) |template_name| {
        for (every()) |choice| {
            var before = try Loaded.init(template_name);
            defer before.deinit();
            var after = try Loaded.init(template_name);
            defer after.deinit();
            var report = try after.apply(choice);
            defer report.deinit(allocator);

            const registry = after.registry.registry();
            // The same entities, with the same names.
            try expectEqual(before.world.entityCount(), after.world.entityCount());
            var entities = before.world.entityIterator();
            while (entities.next()) |entity| {
                try expect(after.world.isAlive(entity));
                try expectEqualStrings(before.world.getName(entity) orelse "", after.world.getName(entity) orelse "");
                for (registry.allMetas()) |*meta| {
                    const old = before.world.getComponentByMeta(entity, meta);
                    const new = after.world.getComponentByMeta(entity, meta);
                    const owned = ownedOf(meta.name);
                    if (owned.len == 0) {
                        // A component no style owns is untouched, byte for byte.
                        try expectEqual(old != null, new != null);
                        if (old) |old_ptr| {
                            const old_text = try serialization.componentToJson(allocator, meta, old_ptr);
                            defer allocator.free(old_text);
                            const new_text = try serialization.componentToJson(allocator, meta, new.?);
                            defer allocator.free(new_text);
                            try expectEqualStrings(old_text, new_text);
                        }
                        continue;
                    }
                    if (old == null and new == null) continue;
                    // Added by the style: everything but the owned fields is
                    // the component's own default — and a `Material` keeps
                    // the mesh's own surface (`keep_base`), which is how it
                    // changes nothing it does not own on a glTF or a preset.
                    const kept_base = components.MaterialComponent{ .keep_base = true };
                    const default_bytes: [*]const u8 = if (std.mem.eql(u8, meta.name, "Material")) @ptrCast(&kept_base) else meta.default_bytes.?.ptr;
                    const old_ptr: [*]const u8 = old orelse default_bytes;
                    const new_ptr: [*]const u8 = new orelse default_bytes;
                    var old_rest = try unowned(meta, old_ptr);
                    defer old_rest.deinit();
                    var new_rest = try unowned(meta, new_ptr);
                    defer new_rest.deinit();
                    if (!try sameJson(old_rest.value, new_rest.value)) {
                        std.debug.print("{s} / {s}: {s} on {d} changed a field it does not own\n", .{ template_name, choice.name(), meta.name, entity });
                        return error.TestUnexpectedResult;
                    }
                }
            }
        }
    }
}

test "a style applied after another restores the first exactly, for every pair" {
    for (template_names) |template_name| {
        for (every()) |first| {
            for (every()) |second| {
                var loaded = try Loaded.init(template_name);
                defer loaded.deinit();
                var report_first = try loaded.apply(first);
                report_first.deinit(allocator);
                const wanted = try loaded.json();
                defer allocator.free(wanted);
                var report_second = try loaded.apply(second);
                report_second.deinit(allocator);
                var report_again = try loaded.apply(first);
                report_again.deinit(allocator);
                const got = try loaded.json();
                defer allocator.free(got);
                if (!std.mem.eql(u8, wanted, got)) {
                    std.debug.print("{s}: {s} after {s} is not {s}\n", .{ template_name, first.name(), second.name(), first.name() });
                    return error.TestUnexpectedResult;
                }
            }
        }
    }
}

test "none after any style gives the template's scene back" {
    for (template_names) |template_name| {
        var original = try Loaded.init(template_name);
        defer original.deinit();
        const wanted = try original.json();
        defer allocator.free(wanted);
        for (art_styles.looks) |entry| {
            var loaded = try Loaded.init(template_name);
            defer loaded.deinit();
            var styled = try loaded.apply(.{ .style = entry.style.? });
            styled.deinit(allocator);
            var cleared = try loaded.apply(.none);
            cleared.deinit(allocator);
            const got = try loaded.json();
            defer allocator.free(got);
            if (!std.mem.eql(u8, wanted, got)) {
                std.debug.print("{s}: none after {s} is not the template\n", .{ template_name, @tagName(entry.style.?) });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "re-applying the style a world already wears changes nothing" {
    for (art_styles.looks) |entry| {
        var loaded = try Loaded.init("platformer");
        defer loaded.deinit();
        var first = try loaded.apply(.{ .style = entry.style.? });
        defer first.deinit(allocator);
        try expect(first.changedWorld());
        var again = try loaded.apply(.{ .style = entry.style.? });
        defer again.deinit(allocator);
        try expect(!again.changedWorld());
    }
}

/// A world with one of each case the outline rule names.
fn ruleWorld() !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const names = [_][]const u8{ "Thing", "Floor", "Backdrop", "Glass", "Glow", "Custom", "Mine", "Styled" };
    for (names) |name| {
        const entity = try world.createNamedEntity(name);
        try world.setComponent(entity, Transform, Transform.ident);
        var renderer = components.MeshRenderer{};
        renderer.setMesh(if (std.mem.eql(u8, name, "Floor")) "plane" else "cube");
        if (std.mem.eql(u8, name, "Backdrop")) renderer.cast_shadows = false;
        try world.setComponent(entity, components.MeshRenderer, renderer);
    }
    try world.setComponent(3, components.MaterialComponent, .{ .alpha = 0.4 });
    try world.setComponent(4, components.MaterialComponent, .{ .unlit = true });
    var custom = components.MaterialComponent{};
    custom.setShader("assets/shaders/stripes.wgsl");
    try world.setComponent(5, components.MaterialComponent, custom);
    // The person's own outline, and one a style drew.
    try world.setComponent(6, components.Outline, .{ .width = 5, .color = .{ 1, 0, 0, 1 } });
    try world.setComponent(7, components.Outline, art_styles.look(.{ .style = .comic }).ink.?);
    return world;
}

test "the outline goes on things, never on the ground, a backdrop or glass" {
    var world = try ruleWorld();
    defer world.deinit();
    var report = art_styles.Report{};
    defer report.deinit(allocator);
    try art_styles.applyToWorld(allocator, &world, .{ .style = .toon }, null, &report);
    const ink = art_styles.look(.{ .style = .toon }).ink.?;
    try expect(art_styles.sameValue(components.Outline, world.getComponent(0, components.Outline).?, &ink));
    try expect(!world.hasComponent(1, components.Outline));
    try expect(!world.hasComponent(2, components.Outline));
    try expect(!world.hasComponent(3, components.Outline));
    // Unlit and custom-shader surfaces are the person's own look.
    try expect(!world.hasComponent(4, components.Outline));
    try expect(!world.hasComponent(5, components.Outline));
    try expectEqual(components.MaterialModel.pbr, world.getComponent(4, components.MaterialComponent).?.model);
    try expectEqual(components.MaterialModel.pbr, world.getComponent(5, components.MaterialComponent).?.model);
    try expectEqual(@as(u32, 2), report.kept);
    // Glass and the ground still take the surface.
    try expectEqual(components.MaterialModel.toon, world.getComponent(3, components.MaterialComponent).?.model);
    try expectEqual(@as(f32, 0.4), world.getComponent(3, components.MaterialComponent).?.alpha);
    try expectEqual(components.MaterialModel.toon, world.getComponent(1, components.MaterialComponent).?.model);
    // A toon style restyles every outline, the person's included.
    try expect(art_styles.sameValue(components.Outline, world.getComponent(6, components.Outline).?, &ink));
}

test "a style's surface keeps the mesh's own; the person's own Material is never taken away" {
    var world = World.init(allocator);
    defer world.deinit();
    const coin = try world.createNamedEntity("Coin");
    var renderer = components.MeshRenderer{};
    renderer.setMesh("cylinder");
    renderer.setMaterial("gold");
    try world.setComponent(coin, components.MeshRenderer, renderer);
    const statue = try world.createNamedEntity("Statue");
    try world.setComponent(statue, components.MeshRenderer, renderer);
    // A bare Material the person put there (it makes the gold plastic).
    try world.setComponent(statue, components.MaterialComponent, .{});

    var toon = art_styles.Report{};
    defer toon.deinit(allocator);
    try art_styles.applyToWorld(allocator, &world, .{ .style = .toon }, null, &toon);
    // Added: the toon dials over the gold's own metal (keep_base).
    const added = world.getComponent(coin, components.MaterialComponent).?;
    try expect(added.keep_base);
    try expectEqual(components.MaterialModel.toon, added.model);
    // Written into: the person's keeps what they chose.
    try expect(!world.getComponent(statue, components.MaterialComponent).?.keep_base);

    var none = art_styles.Report{};
    defer none.deinit(allocator);
    try art_styles.applyToWorld(allocator, &world, .none, null, &none);
    try expect(!world.hasComponent(coin, components.MaterialComponent));
    try expect(art_styles.sameValue(components.MaterialComponent, world.getComponent(statue, components.MaterialComponent).?, &components.MaterialComponent{}));
    try expectEqual(@as(u32, 1), none.surfaces_removed);
}

test "a style without lines takes away only the lines a style drew" {
    var world = try ruleWorld();
    defer world.deinit();
    var report = art_styles.Report{};
    defer report.deinit(allocator);
    try art_styles.applyToWorld(allocator, &world, .{ .style = .realistic }, null, &report);
    try expectEqual(@as(f32, 5), world.getComponent(6, components.Outline).?.width);
    try expect(!world.hasComponent(7, components.Outline));
    try expectEqual(@as(u32, 1), report.outlines_removed);
    // The PBR style adds no Material, and leaves the glass's own alpha.
    try expect(!world.hasComponent(0, components.MaterialComponent));
    try expectEqual(@as(f32, 0.4), world.getComponent(3, components.MaterialComponent).?.alpha);
}

test "a mesh wearing a material file has the file listed, never an inline Material" {
    var world = World.init(allocator);
    defer world.deinit();
    const crate = try world.createNamedEntity("Crate");
    var renderer = components.MeshRenderer{};
    renderer.setMesh("cube");
    renderer.setMaterial("assets/materials/wood.json");
    try world.setComponent(crate, components.MeshRenderer, renderer);
    const other = try world.createNamedEntity("Crate 2");
    try world.setComponent(other, components.MeshRenderer, renderer);
    var report = art_styles.Report{};
    defer report.deinit(allocator);
    try art_styles.applyToWorld(allocator, &world, .{ .style = .anime }, null, &report);
    try expect(!world.hasComponent(crate, components.MaterialComponent));
    try expectEqual(@as(usize, 1), report.files.items.len);
    try expectEqualStrings("assets/materials/wood.json", report.files.items[0]);
    // It is still a thing in the world: it takes the line.
    try expect(world.hasComponent(crate, components.Outline));
}

test "pixel art samples sprites and tile maps crisp; every other style hands them back to the sidecar" {
    var world = World.init(allocator);
    defer world.deinit();
    const hero = try world.createNamedEntity("Hero");
    var sprite = components.Sprite{ .filter = .linear };
    sprite.setTexture("assets/textures/hero.png");
    try world.setComponent(hero, components.Sprite, sprite);
    const ground = try world.createNamedEntity("Ground");
    try world.setComponent(ground, components.Tilemap, .{ .filter = .linear });

    var pixel = art_styles.Report{};
    defer pixel.deinit(allocator);
    try art_styles.applyToWorld(allocator, &world, .{ .style = .pixel }, null, &pixel);
    try expectEqual(components.SpriteFilter.nearest, world.getComponent(hero, components.Sprite).?.filter);
    try expectEqual(components.TilemapFilter.nearest, world.getComponent(ground, components.Tilemap).?.filter);
    try expectEqual(@as(u32, 2), pixel.sprites_set);

    var toon = art_styles.Report{};
    defer toon.deinit(allocator);
    try art_styles.applyToWorld(allocator, &world, .{ .style = .toon }, null, &toon);
    try expectEqual(components.SpriteFilter.auto, world.getComponent(hero, components.Sprite).?.filter);
    try expectEqual(components.TilemapFilter.auto, world.getComponent(ground, components.Tilemap).?.filter);
    // Nothing else about the sprite moved.
    try expectEqualStrings("assets/textures/hero.png", world.getComponent(hero, components.Sprite).?.getTexture());
}

test "every camera takes the style's post-processing, and none takes it away" {
    var loaded = try Loaded.init("platformer");
    defer loaded.deinit();
    const camera = loaded.world.entitiesWith(components.CameraComponent)[0];
    try expect(!loaded.world.hasComponent(camera, components.PostProcess));
    var comic = try loaded.apply(.{ .style = .comic });
    defer comic.deinit(allocator);
    const post = loaded.world.getComponent(camera, components.PostProcess).?;
    try expectEqual(@as(f32, 0.55), post.halftone);
    try expectEqual(@as(f32, 1), post.edges);
    try expectEqual(@as(u32, 1), comic.cameras_added);
    var none = try loaded.apply(.none);
    defer none.deinit(allocator);
    try expect(!loaded.world.hasComponent(camera, components.PostProcess));
}

test "every style's values are inside the ranges the inspector and the schema give" {
    for (art_styles.looks) |entry| {
        try inRange(&components.material_meta, @ptrCast(&entry.surface), &art_styles.surface_fields);
        try inRange(&components.post_process_meta, @ptrCast(&entry.post), &art_styles.post_fields);
        if (entry.ink) |ink| try inRange(&components.outline_meta, @ptrCast(&ink), &art_styles.ink_fields);
    }
}

fn inRange(meta: *const component_meta.ComponentMeta, ptr: [*]const u8, names: []const []const u8) !void {
    for (names) |name| {
        const field = meta.field(name) orelse return error.NoSuchField;
        const value: f64 = switch (field.field_type) {
            .float => std.mem.bytesToValue(f32, ptr[field.offset..][0..4]),
            .int => @floatFromInt(std.mem.bytesToValue(u8, ptr[field.offset..][0..1])),
            else => continue,
        };
        if (value < field.min or value > field.max) {
            std.debug.print("{s}.{s} = {d} is outside {d}..{d}\n", .{ meta.name, name, value, field.min, field.max });
            return error.TestUnexpectedResult;
        }
    }
}

test "the swatch scene outlines its things and not its ground under every lined style" {
    for (art_styles.looks) |entry| {
        var world = try art_styles.swatchWorld(allocator);
        defer world.deinit();
        var report = art_styles.Report{};
        defer report.deinit(allocator);
        try art_styles.applyToWorld(allocator, &world, .{ .style = entry.style.? }, null, &report);
        var lined: u32 = 0;
        for (world.entitiesWith(components.MeshRenderer)) |entity| {
            const name = world.getName(entity) orelse "";
            const has = world.hasComponent(entity, components.Outline);
            if (std.mem.eql(u8, name, "Ground")) try expect(!has);
            if (has) lined += 1;
        }
        try expectEqual(@as(u32, if (entry.ink != null) 4 else 0), lined);
    }
}

test "project.json names the style; check names a style this engine does not draw" {
    try expectEqual(art_styles.Style.anime, art_styles.fromManifestJson(allocator, "{\"name\":\"x\",\"art_style\":{\"style\":\"anime\"}}").?);
    try expect(art_styles.fromManifestJson(allocator, "{\"name\":\"x\"}") == null);
    try expect(art_styles.fromManifestJson(allocator, "{\"name\":\"x\",\"art_style\":{\"style\":\"none\"}}") == null);
    try expect(art_styles.manifestProblem(allocator, "{\"name\":\"x\",\"art_style\":{\"style\":\"toon\"}}") == null);
    try expect(art_styles.manifestProblem(allocator, "{\"name\":\"x\"}") == null);
    try expect(art_styles.manifestProblem(allocator, "{\"name\":\"x\",\"art_style\":{\"style\":\"watercolour\"}}") != null);
    try expect(art_styles.manifestProblem(allocator, "{\"name\":\"x\",\"art_style\":\"toon\"}") != null);
}

test "every name a request accepts parses, and only those" {
    for (art_styles.choice_names) |name| try expect(art_styles.Choice.parse(name) != null);
    try expect(art_styles.Choice.parse("Toon") == null);
    try expect(art_styles.Choice.parse("") == null);
    try expectEqualStrings("none", art_styles.Choice.parse("none").?.name());
}
