const std = @import("std");
const fields_registry = @import("fields_registry.zig");
const core = @import("../core.zig");

const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;
const io = std.testing.io;

const scene =
    \\{"zigame_scene": 1, "entities": [
    \\  {"id": 0, "name": "Walker", "components": {"Script": {"path": "scripts/walk.lua", "speed": 2}}}
    \\]}
;

test "a scene holding a script field's value loads with the fields registry and not without it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "scripts");
    try tmp.dir.writeFile(io, .{ .sub_path = "scripts/walk.lua", .data = "zigame.fields { speed = { 1, min = 0, max = 10 } }\n" });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(io, &buffer)];

    // What `zigame build` used to check with: the built-ins alone.
    {
        var bare = core.ecs.ComponentRegistry.init(allocator);
        defer bare.deinit();
        try core.components.registerBuiltins(&bare);
        var world = core.ecs.World.init(allocator);
        defer world.deinit();
        var diag = core.serialization.Diag{};
        try std.testing.expectError(error.UnknownField, core.serialization.worldFromJsonDiag(allocator, &world, &bare, scene, &diag));
        try expect(std.mem.indexOf(u8, diag.message(), "speed") != null);
    }

    var fields: fields_registry.FieldsRegistry = undefined;
    try fields.init(allocator, root);
    defer fields.deinit();
    var world = core.ecs.World.init(allocator);
    defer world.deinit();
    try core.serialization.worldFromJson(allocator, &world, &fields.registry, scene);
    const saved = try core.serialization.worldToJson(allocator, &world, &fields.registry);
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "\"speed\": 2") != null);
}
