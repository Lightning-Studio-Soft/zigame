//! The pictures on the graphics card: each in its layer, once, and a soft dot
//! for one that is not there.
const std = @import("std");
const headless = @import("headless.zig");
const compute = @import("compute.zig");
const effects_pictures = @import("effects_pictures.zig");
const world_renderer = @import("world_renderer.zig");
const sheets = @import("../effects/sheets.zig");
const sprites = @import("../effects/sprites.zig");

const testing = std.testing;
const allocator = testing.allocator;

test "effects: each built-in picture has a layer of its own, and keeps it" {
    const device = try headless.sharedDevice();
    const scope = compute.ErrorScope.push(device.device, device.instance);
    var pictures = effects_pictures.Pictures.init(allocator, device.device, device.queue);
    defer pictures.deinit();
    var taken: [64]bool = @splat(false);
    for (&sprites.all) |*facts| {
        if (facts.columns == 8) continue;
        const first = pictures.of(null, facts.name, "", facts.columns, facts.rows);
        errdefer std.debug.print("the picture is {s}: {x}\n", .{ facts.name, first });
        const layer = first & 0xff;
        try testing.expect(!taken[layer]);
        taken[layer] = true;
        // One that is lit from six sides has two.
        if (facts.shaped) taken[layer + 1] = true;
        try testing.expectEqual(facts.shaped, first & effects_pictures.six != 0);
        try testing.expectEqual(!facts.shaped, first & effects_pictures.fine != 0);
        try testing.expectEqual(first, pictures.of(null, facts.name, "", facts.columns, facts.rows));
        try testing.expectEqual(facts.columns - 1, first >> 24 & 15);
        try testing.expectEqual(facts.rows - 1, first >> 28);
    }
    _ = pictures.views();
    try testing.expectEqual(@as(usize, 0), scope.pop());
}

test "effects: a picture that is not there is a soft dot, asked for once" {
    const device = try headless.sharedDevice();
    var pictures = effects_pictures.Pictures.init(allocator, device.device, device.queue);
    defer pictures.deinit();
    const soft = pictures.of(null, "soft", "", 1, 1);
    try testing.expectEqual(soft, pictures.of(null, "textures/gone.png", "", 1, 1));
}

test "effects: an engine without the moving pictures reads the game's own copy, and one that is missing is a whole soft dot" {
    const device = try headless.sharedDevice();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const smoke = &sheets.all[sheets.indexOf("smoke").?];
    try tmp.dir.createDirPath(testing.io, std.fs.path.dirname(smoke.place).?);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = smoke.place, .data = smoke.file });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", allocator);
    defer allocator.free(root);
    renderer.setAssetRoot(root);

    var pictures = effects_pictures.Pictures.init(allocator, device.device, device.queue);
    defer pictures.deinit();
    pictures.carried = false;
    const from_game = pictures.of(&renderer.assets, "smoke", "", 8, 8);
    try testing.expect(from_game & effects_pictures.six != 0);
    try testing.expectEqual(@as(u32, 7), from_game >> 24 & 15);
    try testing.expectEqual(@as(u32, 7), from_game >> 28);
    // Nobody packed this one: all of the dot on each particle, not a 64th part.
    try testing.expectEqual(pictures.of(null, "soft", "", 1, 1), pictures.of(&renderer.assets, "blast", "", 8, 8));
}
