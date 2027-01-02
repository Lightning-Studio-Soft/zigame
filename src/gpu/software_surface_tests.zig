//! The surface shader that Windows' software driver has: `pbr_software.diff` goes into the shader as it is now, and what comes
//! of it fits everything around it. What a device is given on it is `pipeline_share_tests.zig`'s.
const std = @import("std");
const custom_module = @import("custom_module.zig");
const software_surface = @import("software_surface.zig");
const wgsl = @import("wgsl.zig");

const testing = std.testing;
const shader = @embedFile("../shaders/pbr.wgsl");

/// What each of the two looks up a light's shadow before or after: all that the light gives a plain surface.
const after_all = "            color += radiance * shadow;\n";
const before_it = "metallic)) * shadow;\n";

test "Windows' software driver has the surface shader in its older order, in the lines and letters of today's" {
    const made = try software_surface.textOf(testing.allocator, shader) orelse return error.NothingTakenBack;
    defer testing.allocator.free(made);
    try testing.expectEqual(1, std.mem.count(u8, shader, after_all));
    try testing.expectEqual(0, std.mem.count(u8, shader, before_it));
    try testing.expectEqual(0, std.mem.count(u8, made, after_all));
    try testing.expectEqual(1, std.mem.count(u8, made, before_it));
    try testing.expectEqual(shader.len, made.len);
    try testing.expectEqual(std.mem.count(u8, shader, "\n"), std.mem.count(u8, made, "\n"));
    // Once is all: a module made of it goes by the same place again.
    try testing.expectEqual(null, try software_surface.textOf(testing.allocator, made));
    // Both declare the same, so neither takes a name from a project's own shader that the other leaves it.
    var ours: wgsl.Declarations = .{ .tokens = .{ .text = shader } };
    var theirs: wgsl.Declarations = .{ .tokens = .{ .text = made } };
    while (ours.next()) |one| {
        const other = theirs.next() orelse return error.LessDeclared;
        try testing.expectEqualStrings(one.name, other.name);
        try testing.expectEqual(one.kind, other.kind);
    }
    try testing.expectEqual(null, theirs.next());
}

test "a project's own shader has that driver's surface shader before it, also where it has a name of ours" {
    const was = software_surface.driver.load(.acquire);
    defer software_surface.driver.store(was, .release);
    // A name that the lines taken back have, too.
    const file = "fn air_smooth(x: f32) -> f32 { return x; }\nfn surface(s: Surface) -> vec4f { return vec4f(s.base_color, air_smooth(1.0)); }\n";
    for ([_]bool{ false, true }) |skinned| {
        software_surface.driver.store(.other, .release);
        const plain = try custom_module.compose(testing.allocator, file, skinned, .both);
        defer testing.allocator.free(plain);
        try testing.expectEqual(1, std.mem.count(u8, plain, after_all));
        software_surface.driver.store(.windows_software, .release);
        const own = try custom_module.compose(testing.allocator, file, skinned, .both);
        defer testing.allocator.free(own);
        try testing.expectEqual(0, std.mem.count(u8, own, after_all));
        try testing.expectEqual(1, std.mem.count(u8, own, before_it));
        try testing.expectEqual(1, std.mem.count(u8, own, "    color = zg1_air_smooth(pow("));
        const begins = "fn surface(s: Surface)";
        const line = std.mem.count(u8, plain[0..std.mem.indexOf(u8, plain, begins).?], "\n");
        try testing.expectEqual(line, std.mem.count(u8, own[0..std.mem.indexOf(u8, own, begins).?], "\n"));
    }
}

test "a renderer draws on the driver it was begun on and on no other, and on none before one is named" {
    const was = software_surface.driver.load(.acquire);
    defer software_surface.driver.store(was, .release);
    const all = std.enums.values(software_surface.Driver);
    for (all) |now| for (all) |begun| {
        software_surface.driver.store(now, .release);
        try testing.expectEqual(begun == now and now != .unnamed, software_surface.fits(begun));
    };
}
