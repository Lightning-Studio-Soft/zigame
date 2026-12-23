//! **The sky and the mist when the floating origin moves with a camera that
//! flies** (docs/RENDERING.md → "Atmosphere", "Air that light shines through"):
//! they are what they were a moment before, in the same place.
const std = @import("std");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const floating_origin = @import("../procgen/floating_origin.zig");
const stage_fixture = @import("sky_stage_fixture.zig");
const Stage = stage_fixture.Stage;
const lookingFrom = stage_fixture.lookingFrom;
const apart = stage_fixture.apart;

const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// The engine's own move of the origin, and the camera with it.
fn move(stage: *Stage, cells: floating_origin.Cells) !void {
    floating_origin.applyShift(&stage.world, cells, 512);
    try stage.world.setComponent(stage.sky, components.FloatingOrigin, .{ .origin_x = cells[0], .origin_y = cells[1], .origin_z = cells[2], .shifts = 1 });
    stage.view.pos -= math.vec3(@floatFromInt(cells[0]), @floatFromInt(cells[1]), @floatFromInt(cells[2])) * @as(math.Vec, @splat(512));
}

test "sky height: an atmosphere is as high over flat land when the floating origin goes up with the camera, and over y = 0 in a game of 1.0.0" {
    for ([_]components.environment_mod.AtmosphereModel{ .simple, .full }) |model| for ([_]i32{ 2, 4, 10, 20 }) |cells| {
        errdefer std.debug.print("[sky] the {t} atmosphere, {d} cells up\n", .{ model, cells });
        const up = @as(f32, @floatFromInt(cells)) * 512;
        var stage = try Stage.init(.{ .sky = .atmosphere, .time_of_day = 12, .sun_tilt = 0, .atmosphere_model = model });
        defer stage.deinit();
        try stage.land();
        // Something the sky lights, beside the camera.
        try stage.block(.{ 0, up, -6 }, .{ 3, 3, 3 }, "#c0c0c0");
        try stage.world.setComponent(stage.sky, components.FloatingOrigin, .{});
        stage.view = lookingFrom(.{ 0, up + 2, 0 }, .{ 0, up + 2, -1000 });
        const before = try stage.picture();
        defer allocator.free(before);
        try move(&stage, .{ 0, cells, 0 });
        const after = try stage.picture();
        defer allocator.free(after);
        errdefer std.debug.print("[sky] the move changes {d:.2} of 255\n", .{apart(before, after)});
        try expect(apart(before, after) < 1);

        // `sky_follows_origin` off: what 1.0.0 drew, which asked for no origin at all.
        stage.world.sky_follows_origin = false;
        const old = try stage.picture();
        defer allocator.free(old);
        stage.world.sky_follows_origin = true;
        stage.world.removeComponent(stage.sky, components.FloatingOrigin);
        const without = try stage.picture();
        defer allocator.free(without);
        errdefer std.debug.print("[sky] as 1.0.0 it is {d:.2} from the sky before and {d:.2} from one without an origin\n", .{ apart(before, old), apart(without, old) });
        try expect(apart(without, old) < 0.1);
        if (cells >= 10) try expect(apart(before, old) > 5);
    };
}

test "sky height: mist and its lumps lie where they did over the land when the floating origin moves with the camera" {
    for ([_]f32{ 0, 0.8 }) |ragged| for ([_]floating_origin.Cells{ .{ 0, 2, 0 }, .{ 0, 0, -1 }, .{ 1, 0, -2 } }) |cells| {
        errdefer std.debug.print("[sky] mist, {d:.1} ragged, moved by {any} cells\n", .{ ragged, cells });
        var stage = try Stage.init(.{ .sky = .gradient, .air = true, .air_density = 0.02, .air_height = 1000, .air_height_falloff = 0.05, .air_noise = ragged, .air_noise_size = 12 });
        defer stage.deinit();
        try stage.block(.{ 0, 998, 0 }, .{ 400, 1, 400 }, "#6f8a55");
        try stage.block(.{ 0, 1000, -30 }, .{ 4, 12, 4 }, "#803020");
        try stage.world.setComponent(stage.sky, components.FloatingOrigin, .{});
        stage.view = lookingFrom(.{ 0, 1030, 20 }, .{ 0, 1000, -30 });
        const before = try stage.picture();
        defer allocator.free(before);
        try move(&stage, cells);
        const after = try stage.picture();
        defer allocator.free(after);
        errdefer std.debug.print("[sky] the move changes {d:.2} of 255\n", .{apart(before, after)});
        try expect(apart(before, after) < 0.2);
    };
}
