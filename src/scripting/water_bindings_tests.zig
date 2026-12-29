//! `zigame.water` from Lua: a script is told where the drawn surface is, by the
//! scene's clock, and a watch may ask the same.
const std = @import("std");
const core = @import("../core.zig");
const support = @import("test_support.zig");

const math = core.math;
const Transform = core.components.Transform;
const Water = core.components.Water;

const Clock = struct {
    at: f64 = 0,

    fn hook(self: *Clock) @import("runtime.zig").ScriptRuntime.TimeHook {
        const Calls = struct {
            fn elapsed(ctx: *anyopaque) f64 {
                return @as(*Clock, @ptrCast(@alignCast(ctx))).at;
            }
            fn frame(_: *anyopaque) u64 {
                return 0;
            }
            fn scale(_: *anyopaque) f32 {
                return 1;
            }
            fn setScale(_: *anyopaque, _: f32) void {}
            fn quit(_: *anyopaque) void {}
        };
        return .{ .ctx = self, .elapsed = Calls.elapsed, .scene = Calls.elapsed, .frame = Calls.frame, .scale = Calls.scale, .setScale = Calls.setScale, .quit = Calls.quit };
    }
};

test "zigame.water: a script asks how high the water is, how deep a place lies in it and where it goes" {
    var harness: support.Harness = undefined;
    try harness.start(.{});
    defer harness.deinit();
    var clock: Clock = .{};
    harness.runtime.time_hook = clock.hook();
    const lake = try harness.world.createNamedEntity("Lake");
    try harness.world.setComponent(lake, Transform, .{ .position = math.vec3(0, 2, 0) });
    try harness.world.setComponent(lake, Water, .{ .size = .{ 20, 10, 0, 0 }, .wave_height = 0, .depth = 4, .tide = 2, .tide_time = 40, .current = .{ 0.5, -1, 0, 0 } });
    try harness.write("scripts/buoy.lua",
        \\function on_update(self)
        \\  local lake = zigame.world.find("Lake")
        \\  assert(zigame.water.height(3, 1) == want)
        \\  assert(zigame.water.height(3, 1, lake) == want)
        \\  assert(zigame.water.height(3, 6) == nil)
        \\  assert(zigame.water.depth({ x = 3, y = 1, z = 1 }) == want - 1)
        \\  assert(zigame.water.depth({ x = 3, y = 9, z = 1 }) == 0)
        \\  assert(zigame.water.at({ x = 3, y = 9, z = 1 }) == nil)
        \\  local here = zigame.water.at({ x = 3, y = 1, z = 1 })
        \\  assert(here.entity.id == lake.id and here.height == want and here.depth == want - 1)
        \\  assert(here.normal.y == 1 and here.current.x == 0.5 and here.current.z == -1)
        \\  assert(not pcall(zigame.water.height, 0 / 0, 1))
        \\  assert(not pcall(zigame.water.at, "lake"))
        \\  want = 3
        \\end
        \\want = 2
    );
    _ = try harness.spawnScript("Buoy", "scripts/buoy.lua");
    harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
    // A quarter of the tide's time on it is high water.
    clock.at = 10;
    harness.runtime.update(1.0 / 60.0);
    try harness.expectNoErrors();
}
