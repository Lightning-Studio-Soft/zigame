//! What a surface can be drawn with beyond the plain lit pipelines, built on
//! Direct3D 12 through FXC (`d3d12_fxc_fixture.zig`): its layers and its parts, a
//! project's own materials, in a weather and with light probes, and what the
//! reflections and the decals ask of it.
const std = @import("std");
const fxc = @import("d3d12_fxc_fixture.zig");
const world_renderer = @import("world_renderer.zig");
const forward = @import("forward_pipeline.zig");
const layered_pipeline = @import("layered_pipeline.zig");
const surface_pipeline = @import("surface_pipeline.zig");
const decal_surface = @import("decal_surface.zig");
const gpu_types = @import("gpu_types.zig");
const surface_layers = @import("../assets/surface_layers.zig");
const post_reflections = @import("post_reflections.zig");

const allocator = std.testing.allocator;

const custom_surface = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(pbr_lighting(in) + in.emissive, in.alpha); }\n";
const asking_surface =
    \\fn surface(in: Surface) -> vec4<f32> {
    \\    var bed = in;
    \\    bed.world_position -= in.view_dir;
    \\    return vec4<f32>(direct_light(bed), in.alpha);
    \\}
;

/// A project's own material as `renderer` is set now.
fn checkCustom(rig: *fxc.Rig, renderer: *world_renderer.WorldRenderer, source: []const u8, skinned: bool, comptime what: []const u8, args: anytype) !void {
    rig.checker.open(what, args);
    var build = try renderer.pipeline.buildCustomPipelines(allocator, source, skinned, false, rig.gpu.instance);
    defer build.deinit();
    rig.checker.close();
    if (build.answer.problem()) |text| {
        rig.checker.failures += 1;
        std.debug.print("FXC: {s}: {s}\n", .{ rig.checker.name(), text });
    }
}

/// All an instance needs to mirror: it is smooth.
const smooth = [_]gpu_types.InstanceData{std.mem.zeroes(gpu_types.InstanceData)};

/// A draw of a surface with `parts` for the passes that ask what lies under them. It
/// has to have its own pipeline as `renderer` is set now: without it they take the
/// plain surface's and say nothing, so their own shader would not be built.
fn drawOver(renderer: *const world_renderer.WorldRenderer, parts: surface_pipeline.PartSet) !forward.DrawCommand {
    var draw = fxc.layeredDraw(.empty);
    draw.surface = parts;
    draw.instance_count = 1;
    if (!parts.eql(.empty)) try std.testing.expect(renderer.pipeline.surfaced.knows(&renderer.pipeline, draw, true));
    return draw;
}

test "on Direct3D 12 through FXC a surface's layers and parts, a project's own materials and decals compile" {
    var rig: fxc.Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const checker = &rig.checker;
    var renderer: world_renderer.WorldRenderer = undefined;
    rig.start(&renderer);
    defer renderer.deinit();

    // Each surface layer alone and all of them together, LDR and HDR, with
    // and without the discards.
    const each_layer = comptime std.enums.values(surface_layers.Layer);
    var layer_sets: [each_layer.len + 1]surface_layers.LayerSet = undefined;
    for (each_layer, 0..) |layer, index| layer_sets[index] = .initOne(layer);
    layer_sets[each_layer.len] = .full;
    for (layer_sets) |layers| {
        for ([_]bool{ false, true }) |hdr| {
            checker.open("layered pipeline {any}, hdr {}", .{ layers.bits.mask, hdr });
            layered_pipeline.LayeredPipelines.prepare(&renderer.pipeline, &.{fxc.layeredDraw(layers)}, hdr);
            checker.close();
        }
    }

    // Depth, detail and the rest a surface can have beyond its maps, each part
    // and all of them, the same way.
    var part_sets: [surface_pipeline.part_count + 1]surface_pipeline.PartSet = @splat(.full);
    for (std.enums.values(surface_pipeline.Part), part_sets[1..]) |part, *set| set.* = .initOne(part);
    for (part_sets) |parts| {
        for ([_]bool{ false, true }) |hdr| {
            var draw = fxc.layeredDraw(.empty);
            draw.surface = parts;
            checker.open("surface pipeline {any}, hdr {}", .{ parts.bits.mask, hdr });
            surface_pipeline.SurfacePipelines.prepare(&renderer.pipeline, &.{draw}, hdr);
            checker.close();
        }
    }

    // Every layer together and every part, out in a weather; the first of them under a soft sun.
    defer renderer.pipeline.soft_sun = false;
    for ([_]forward.Weathering{ .plain, .full, .full }, [_]bool{ true, false, true }) |weathered, hdr| {
        renderer.pipeline.weathered = weathered;
        renderer.pipeline.soft_sun = weathered == .plain;
        checker.open("layered pipeline in a weather ({t}), hdr {}", .{ weathered, hdr });
        layered_pipeline.LayeredPipelines.prepare(&renderer.pipeline, &.{fxc.layeredDraw(.full)}, hdr);
        checker.close();
        var draw = fxc.layeredDraw(.empty);
        draw.surface = .full;
        checker.open("surface pipeline in a weather ({t}), hdr {}", .{ weathered, hdr });
        surface_pipeline.SurfacePipelines.prepare(&renderer.pipeline, &.{draw}, hdr);
        checker.close();
    }

    // A custom material, plain and skinned, with a weather and without.
    for ([_]forward.Weathering{ .plain, .full, .full, .none, .none }, [_]bool{ false, false, true, false, true }) |weathered, skinned| {
        renderer.pipeline.weathered = weathered;
        renderer.pipeline.soft_sun = weathered == .plain;
        try checkCustom(&rig, &renderer, custom_surface, skinned, "custom material, skinned {}, weather {t}", .{ skinned, weathered });
    }

    // And one that asks how much sun comes to another place than it draws, which has the rays once more (`sun_asks.zig`).
    for ([_]bool{ false, true }) |skinned| {
        renderer.pipeline.weathered = .none;
        renderer.pipeline.soft_sun = !skinned;
        try checkCustom(&rig, &renderer, asking_surface, skinned, "custom material that asks for another place, skinned {}", .{skinned});
    }

    // What the reflections and the decals ask of the surfaces under them: of a
    // plain one, of each part alone and of all of them.
    var under = decal_surface.DecalSurface.init(rig.gpu.device, rig.gpu.queue);
    defer under.deinit();
    var reflections = post_reflections.Reflections.init(rig.gpu.device, rig.gpu.queue);
    defer reflections.deinit();
    for (0..part_sets.len + 1) |index| {
        const parts: surface_pipeline.PartSet = if (index == 0) .empty else part_sets[index - 1];
        const draw = try drawOver(&renderer, parts);
        checker.open("what the surface with parts {any} is", .{parts.bits.mask});
        _ = reflections.surfaces.prepare(&renderer.pipeline, &.{draw}, &smooth, 1, true);
        _ = under.pass.prepare(&renderer.pipeline, &.{draw}, &smooth, 0, true);
        checker.close();
    }
    renderer.pipeline.weathered = .full;
    const wet = try drawOver(&renderer, .full);
    checker.open("what the surface with every part is in a weather", .{});
    _ = reflections.surfaces.prepare(&renderer.pipeline, &.{wet}, &smooth, 1, true);
    checker.close();
    renderer.pipeline.weathered = .none;
    checker.open("decals, lit and unlit", .{});
    renderer.decal_pipeline.makeAll(&renderer.pipeline.builder);
    checker.close();

    // All of them once more where light bounces, which ask the probes for it.
    renderer.pipeline.useProbes(true);
    for ([_]bool{ false, true }) |choice| {
        // All the layers together have every line one of them has.
        checker.open("layered pipeline with light probes, hdr {}", .{choice});
        layered_pipeline.LayeredPipelines.prepare(&renderer.pipeline, &.{fxc.layeredDraw(.full)}, choice);
        checker.close();
        var worn = fxc.layeredDraw(.empty);
        worn.surface = .full;
        checker.open("surface pipeline with light probes, hdr {}", .{choice});
        surface_pipeline.SurfacePipelines.prepare(&renderer.pipeline, &.{worn}, choice);
        checker.close();
        try checkCustom(&rig, &renderer, custom_surface, choice, "custom material with light probes, skinned {}", .{choice});
    }
    // And what the reflections ask of them there. To a decal a surface is the same with probes and without.
    for ([_]surface_pipeline.PartSet{ .empty, .full }) |parts| {
        const draw = try drawOver(&renderer, parts);
        checker.open("what a mirror with parts {any} shows with light probes", .{parts.bits.mask});
        _ = reflections.surfaces.prepare(&renderer.pipeline, &.{draw}, &smooth, 1, true);
        checker.close();
    }
    renderer.pipeline.weathered = .full;
    var worn = fxc.layeredDraw(.empty);
    worn.surface = .full;
    checker.open("surface pipeline in a weather (full) with light probes, hdr true", .{});
    surface_pipeline.SurfacePipelines.prepare(&renderer.pipeline, &.{worn}, true);
    checker.close();
    const wet_mirror = try drawOver(&renderer, .full);
    checker.open("what a mirror with every part shows in a weather with light probes", .{});
    _ = reflections.surfaces.prepare(&renderer.pipeline, &.{wet_mirror}, &smooth, 1, true);
    checker.close();
    try rig.finish("the surfaces");
}
