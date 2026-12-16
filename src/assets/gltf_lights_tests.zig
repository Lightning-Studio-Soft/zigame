//! `gltf_lights.zig`: where a file's lights are, which way they shine and how
//! strong they are on the engine's scale. The numbers are Blender 5.2's export
//! of a point of 80 W, a spot of 80 W and a sun of 3.
const std = @import("std");
const gltf_lights = @import("gltf_lights.zig");
const math = @import("../math/vec.zig");

const testing = std.testing;

fn read(arena: *std.heap.ArenaAllocator, json: []const u8) ![]const gltf_lights.Light {
    return gltf_lights.read(arena.allocator(), json);
}

fn expectVec(want: [3]f32, got: [4]f32) !void {
    for (want, got[0..3]) |part, have| try testing.expectApproxEqAbs(part, have, 1e-4);
}

test "gltf_lights: Blender's lamps and sun, on the engine's scale" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const lights = try read(&arena,
        \\{"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[3]}],
        \\"extensions":{"KHR_lights_punctual":{"lights":[
        \\{"name":"Lamp data","type":"point","intensity":4348.11304527058,"color":[1,0.8,0.5]},
        \\{"type":"spot","intensity":4348.11304527058,"range":7,"spot":{"innerConeAngle":0.333794226391917,"outerConeAngle":0.392699092626572}},
        \\{"type":"directional","intensity":2049}]}},
        \\"nodes":[{"translation":[-2,4,-2],"extensions":{"KHR_lights_punctual":{"light":0}}},
        \\{"name":"Spot","rotation":[-0.7071068,0,0,0.7071068],"translation":[2,4,-2],"extensions":{"KHR_lights_punctual":{"light":1}}},
        \\{"name":"Sun","rotation":[0,0.7071068,0,0.7071068],"extensions":{"KHR_lights_punctual":{"light":2}}},
        \\{"name":"Room","translation":[0,0,10],"children":[0,1,2]}]}
    );
    try testing.expectEqual(@as(usize, 3), lights.len);
    const none = math.identity();
    const point, const spot, const sun = .{ lights[0], lights[1], lights[2] };
    try testing.expectEqualStrings("Lamp data", point.name);
    try testing.expectEqual(gltf_lights.Kind.point, point.kind);
    try expectVec(.{ -2, 4, 8 }, point.position(none));
    try testing.expectApproxEqAbs(@as(f32, 80.0 / (4.0 * std.math.pi)), point.intensity, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0.8), point.color[1], 1e-6);
    // With no range in the file it reaches as far as it can be seen.
    try testing.expectApproxEqAbs(@sqrt(point.intensity * 100), point.range, 1e-3);

    try testing.expectEqual(@as(f32, 7), spot.range);
    try testing.expectApproxEqAbs(@as(f32, 22.5), spot.outer_cone, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 19.125), spot.inner_cone, 1e-3);
    try expectVec(.{ 0, -1, 0 }, math.rotate(spot.rotation(none), math.vec3(0, 0, -1)));

    try testing.expectApproxEqAbs(@as(f32, 3), sun.intensity, 1e-4);
    try expectVec(.{ -1, 0, 0 }, math.rotate(sun.rotation(none), math.vec3(0, 0, -1)));
    // A model its settings make ten times smaller has its lights that much nearer.
    try expectVec(.{ 0.2, 0.4, 0.8 }, spot.position(math.scaling(0.1, 0.1, 0.1)));
}

test "gltf_lights: plain numbers stay, and half a turn is one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const lights = try read(&arena,
        \\{"asset":{"version":"2.0"},"scenes":[{"nodes":[0]}],"extensions":{"KHR_lights_punctual":{"lights":[{"type":"directional","intensity":2}]}},
        \\"nodes":[{"matrix":[-1,0,0,0,0,1,0,0,0,0,-1,0,1,2,3,1],"extensions":{"KHR_lights_punctual":{"light":0}}}]}
    );
    try testing.expectEqual(@as(f32, 2), lights[0].intensity);
    try expectVec(.{ 1, 2, 3 }, lights[0].position(math.identity()));
    try expectVec(.{ 0, 0, 1 }, math.rotate(lights[0].rotation(math.identity()), math.vec3(0, 0, -1)));
}

test "gltf_lights: a file that lies about its lights has fewer, and no more" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const head = "{\"asset\":{\"version\":\"2.0\"},\"scenes\":[{\"nodes\":[0,0,-1,7,\"x\"]}],\"extensions\":{\"KHR_lights_punctual\":";
    const cases = [_]struct { []const u8, usize }{
        // A ring of nodes, met once each.
        .{ head ++ "{\"lights\":[{\"intensity\":1e99,\"color\":[9,-1],\"range\":-5}]}},\"nodes\":[{\"children\":[1],\"extensions\":{\"KHR_lights_punctual\":{\"light\":0}}},{\"children\":[0,1]}]}", 1 },
        .{ head ++ "{\"lights\":[{}]}},\"nodes\":[{\"scale\":[0,0,0],\"extensions\":{\"KHR_lights_punctual\":{\"light\":4}}}]}", 0 },
        .{ head ++ "{\"lights\":7}},\"nodes\":[{\"extensions\":{\"KHR_lights_punctual\":{\"light\":0}}}]}", 0 },
        .{ head ++ "3},\"nodes\":4}", 0 },
        .{ "KHR_lights_punctual", 0 },
        .{ "", 0 },
    };
    for (cases) |case| {
        const lights = try read(&arena, case[0]);
        try testing.expectEqual(case[1], lights.len);
        for (lights) |light| try testing.expect(std.math.isFinite(light.intensity) and light.range >= 1 and light.range <= 200);
    }
}
