//! `assets/material_file.zig`: the file IS the component — same keys, same
//! validation, round-trip.
const std = @import("std");
const material_file = @import("material_file.zig");
const components = @import("../components/mod.zig");
const templates = @import("../project/templates.zig");

const allocator = std.testing.allocator;
const Material = components.MaterialComponent;

fn parseOk(json: []const u8) !Material {
    var diag = material_file.Diag{};
    return material_file.parse(allocator, json, &diag) catch |err| {
        std.debug.print("unexpected failure: {s}: {s}\n", .{ @errorName(err), diag.message() });
        return err;
    };
}

test "isMaterialFile: a .json in a material slot, and nothing else" {
    try std.testing.expect(material_file.isMaterialFile("assets/materials/wood.json"));
    try std.testing.expect(material_file.isMaterialFile("assets/anywhere.JSON"));
    try std.testing.expect(!material_file.isMaterialFile("assets/textures/wood.png"));
    try std.testing.expect(!material_file.isMaterialFile("gold"));
    try std.testing.expect(!material_file.isMaterialFile("#ff8800"));
    try std.testing.expect(!material_file.isMaterialFile(""));
}

test "an empty file is the component's own defaults" {
    const parsed = try parseOk("{}");
    try std.testing.expectEqual(Material{}, parsed);
}

test "a partial file sets only what it names" {
    const parsed = try parseOk(
        \\{"roughness": 0.2, "metallic": 1, "base_color_texture": "assets/textures/steel.png"}
    );
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), parsed.roughness, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), parsed.metallic, 0.0001);
    try std.testing.expectEqualStrings("assets/textures/steel.png", parsed.getBaseColorTexture());
    // Everything else is still the default.
    try std.testing.expectEqual(@as(f32, 1), parsed.alpha);
    try std.testing.expectEqual(components.material_mod.AlphaMode.blend, parsed.alpha_mode);
}

test "the same mistakes a scene file would catch are caught here" {
    var diag = material_file.Diag{};
    try std.testing.expectError(error.InvalidJson, material_file.parse(allocator, "not json", &diag));
    try std.testing.expectError(error.InvalidJson, material_file.parse(allocator, "[1, 2]", &diag));
    // An unknown key names itself, exactly as in a scene.
    try std.testing.expectError(error.InvalidField, material_file.parse(allocator, "{\"roughnes\": 0.5}", &diag));
    try std.testing.expect(std.mem.indexOf(u8, diag.message(), "roughnes") != null);
    // A wrong shape is refused rather than half-applied.
    try std.testing.expectError(error.InvalidField, material_file.parse(allocator, "{\"base_color\": 0.5}", &diag));
    try std.testing.expectError(error.InvalidField, material_file.parse(allocator, "{\"alpha_mode\": \"ghost\"}", &diag));
}

test "encode then parse is the same material" {
    var authored = Material{
        .metallic = 1,
        .roughness = 0.15,
        .alpha_mode = .cutout,
        .alpha_cutoff = 0.4,
        .uv_scale = .{ 3, 3, 0, 0 },
        .unlit = false,
    };
    authored.setBaseColorTexture("assets/textures/leaf.png");
    const json = try material_file.encode(allocator, authored);
    defer allocator.free(json);
    const parsed = try parseOk(json);
    try std.testing.expectEqual(authored, parsed);
}

test "every material the templates ship parses, and none of them says nothing" {
    var found: usize = 0;
    for (templates.all) |template| {
        for (template.files) |file| {
            if (!std.mem.startsWith(u8, file.path, material_file.directory)) continue;
            found += 1;
            var diag = material_file.Diag{};
            const parsed = material_file.parse(allocator, file.contents, &diag) catch |err| {
                std.debug.print("{s}: {s} ({s})\n", .{ file.path, @errorName(err), diag.message() });
                return err;
            };
            // A preset that is the default material is not a preset.
            if (std.meta.eql(parsed, Material{})) {
                std.debug.print("{s} is the default material; it teaches nothing\n", .{file.path});
                return error.PresetSaysNothing;
            }
        }
    }
    // The five the starter palette promises (docs/ASSETS.md).
    try std.testing.expect(found >= 5);
}
